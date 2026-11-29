// LockedDisplayPolicy.swift — InsomniaCore
//
// While Insomnia is caffeinated it normally holds a display-sleep assertion, and
// macOS never turns the display off under one. So a locked, caffeinated Mac sits
// on a bright lock screen. This policy swaps the assertion to system-sleep-only
// while the Mac is locked, so macOS can run its own display sleep, and swaps back
// on unlock. The Mac can't idle-sleep at any point.
//
// Other processes' display assertions would still keep the display on, so while
// locked the policy also (1) ends the user's own `caffeinate -d` processes and
// (2) for display holders it can't end (browsers, video calls), puts the display
// to sleep itself once the Mac has been away longer than the user's screen saver
// delay, once per lock. That delay is only the "away long enough" threshold; no
// screen saver is shown on a lock screen.
//
// Every decision is a pure static function; the class only feeds them the lock
// state and applies the answers through injected protocols, so tests never end a
// process or sleep a display.

import Foundation
import os

// MARK: - Injected Protocols

/// Reads the user's screen saver idle delay, which the policy uses as its "away long enough" threshold.
public protocol ScreenSaverDelayReading {
    /// Seconds of idle before the screen saver would start: 0 means "never", nil means unknown or invalid.
    func delaySeconds() -> TimeInterval?
}

/// Puts the display to sleep.
public protocol DisplaySleeping {
    /// Asks macOS to sleep the display now.
    func sleepDisplay() throws
}

/// Errors from the real display sleeper.
public enum DisplaySleepError: Error, LocalizedError {
    /// `pmset` could not be started.
    case launchFailed(String)
    /// `pmset` did not exit within the timeout and was terminated.
    case timedOut
    /// `pmset` exited non-zero.
    case failed(status: Int32, stderr: String)

    /// Description including the exit status and stderr for logs.
    public var errorDescription: String? {
        switch self {
        case .launchFailed(let reason): return "Could not run pmset: \(reason)"
        case .timedOut: return "pmset displaysleepnow timed out"
        case .failed(let status, let stderr): return "pmset displaysleepnow exited \(status): \(stderr)"
        }
    }
}

/// Real display sleep through `pmset displaysleepnow`.
///
/// Apple silicon has no `IODisplayWrangler` and no public API to sleep the display; `pmset` is the
/// supported route (it talks to the private display manager itself) and needs no root.
public struct PmsetDisplaySleeper: DisplaySleeping {
    /// How long to wait for pmset before killing it.
    static let timeout: TimeInterval = 5

    /// Creates the sleeper.
    public init() {}

    /// Runs `pmset displaysleepnow` and waits for it, throwing on a non-zero exit or a timeout.
    public func sleepDisplay() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        let stderr = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw DisplaySleepError.launchFailed(error.localizedDescription)
        }
        if exited.wait(timeout: .now() + Self.timeout) == .timedOut {
            process.terminate()
            throw DisplaySleepError.timedOut
        }
        guard process.terminationStatus == 0 else {
            // Output is a line or two, far below the pipe buffer, so reading after exit can't deadlock.
            let text = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw DisplaySleepError.failed(status: process.terminationStatus, stderr: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// Reads the delay from the current user's `com.apple.screensaver` preferences.
public struct SystemScreenSaverDelayReader: ScreenSaverDelayReading {
    /// Creates the reader.
    public init() {}

    /// Seconds of idle before the screen saver would start; nil when the value is missing or invalid.
    public func delaySeconds() -> TimeInterval? {
        // idleTime is per-host, so ask for the current host explicitly; a plain UserDefaults read can miss it.
        let value = CFPreferencesCopyValue(
            "idleTime" as CFString, "com.apple.screensaver" as CFString,
            kCFPreferencesCurrentUser, kCFPreferencesCurrentHost
        )
        guard let number = value as? NSNumber else { return nil }
        let seconds = number.doubleValue
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }
}

/// Chooses the assertion type to hold based on whether the Mac is locked.
///
/// Main-actor isolated: lock notifications and the hook callbacks all hop to the main thread,
/// so the mutable state needs no lock.
@MainActor
public final class LockedDisplayPolicy {
    // MARK: - Constants

    /// Posted by loginwindow when the screen locks.
    nonisolated static let lockedNotification = Notification.Name("com.apple.screenIsLocked")
    /// Posted by loginwindow when the screen unlocks.
    nonisolated static let unlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    // MARK: - Decision

    /// The assertion type that should be held, or nil when nothing should be (decaffeinated). Pure: no I/O.
    ///
    /// - Parameters:
    ///   - isLocked: The Mac is locked.
    ///   - isCaffeinated: Insomnia currently holds an assertion.
    ///   - settingEnabled: The "Let the display turn off when locked" setting.
    ///   - preferred: The type to hold whenever the policy isn't relaxing the display assertion.
    public nonisolated static func desiredType(
        isLocked: Bool, isCaffeinated: Bool, settingEnabled: Bool, preferred: PowerAssertionType
    ) -> PowerAssertionType? {
        guard isCaffeinated else { return nil }
        // System-sleep-only still blocks idle sleep; it just stops blocking display sleep.
        return isRelaxing(isLocked: isLocked, isCaffeinated: isCaffeinated, settingEnabled: settingEnabled)
            ? .preventUserIdleSystemSleep : preferred
    }

    /// Whether the policy is letting the display sleep: locked, caffeinated, setting on.
    public nonisolated static func isRelaxing(isLocked: Bool, isCaffeinated: Bool, settingEnabled: Bool) -> Bool {
        isLocked && isCaffeinated && settingEnabled
    }

    /// Phase 1: which `caffeinate` processes to end. Pure: no I/O, no clock.
    ///
    /// Only a caffeinate that itself holds a display-blocking assertion (`-d`) is a target. A `-i`-only
    /// caffeinate doesn't keep the display on, and Insomnia being caffeinated means staying awake is wanted.
    public nonisolated static func caffeinateToTerminate(
        relaxing: Bool, holders: [ForeignAssertion], caffeinate: [ProcessIdentity]
    ) -> [ProcessIdentity] {
        guard relaxing else { return [] }
        let displayHolderPids = Set(holders.filter(\.blocksDisplaySleep).map(\.pid))
        return caffeinate.filter { displayHolderPids.contains($0.pid) }
    }

    /// Phase 2: whether to put the display to sleep ourselves. Pure: no I/O, no clock.
    ///
    /// - Parameters:
    ///   - relaxing: See ``isRelaxing(isLocked:isCaffeinated:settingEnabled:)``.
    ///   - delaySeconds: The user's screen-saver delay; nil is unknown, 0 is "never" (both mean leave the display alone).
    ///   - secondsSinceLock: Time since this lock began.
    ///   - displayHolders: Foreign display-blocking assertions still present after phase 1.
    ///   - alreadyDone: The display was already put to sleep during this lock.
    public nonisolated static func shouldSleepDisplay(
        relaxing: Bool, delaySeconds: TimeInterval?, secondsSinceLock: TimeInterval,
        displayHolders: [ForeignAssertion], alreadyDone: Bool
    ) -> Bool {
        guard relaxing, !alreadyDone, !displayHolders.isEmpty else { return false }
        guard let delay = delaySeconds, delay > 0 else { return false }
        return secondsSinceLock >= delay
    }

    // MARK: - Dependencies

    private let powerManager: PowerAssertionManager
    private let configuration: InsomniaConfiguration
    private let notificationCenter: NotificationCenter
    private let processes: ProcessControlling
    private let reader: ForeignAssertionReading
    private let delayReader: ScreenSaverDelayReading
    private let displaySleeper: DisplaySleeping
    private let monotonicNow: () -> TimeInterval
    private let logger = Logger(subsystem: BuildEnvironment.bundleIdentifier, category: "LockedDisplayPolicy")

    // MARK: - State

    /// Whether the Mac is locked, as last announced by loginwindow.
    private var isLocked = false
    /// Observer tokens for the lock and unlock notifications.
    private var observers: [NSObjectProtocol] = []
    /// Monotonic time the current lock began, nil while unlocked.
    private var lockedAt: TimeInterval?
    /// Whether the display was already put to sleep during this lock (once per lock).
    private var displaySlept = false
    /// Repeating sweep while the policy is relaxing.
    private var tickTimer: Timer?
    /// One-shot at the screen-saver delay so the display sleeps on time, not up to a tick late.
    private var delayTimer: Timer?

    /// Seconds between sweeps while locked.
    public nonisolated static let tickInterval: TimeInterval = 30

    // MARK: - Initialization

    /// Creates the policy.
    ///
    /// - Parameter notificationCenter: Where lock notifications arrive; tests pass a private center.
    public init(
        powerManager: PowerAssertionManager,
        configuration: InsomniaConfiguration,
        notificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
        processes: ProcessControlling = SystemProcessController(),
        reader: ForeignAssertionReading = IOKitForeignAssertionReader(),
        delayReader: ScreenSaverDelayReading = SystemScreenSaverDelayReader(),
        displaySleeper: DisplaySleeping = PmsetDisplaySleeper(),
        monotonicNow: @escaping () -> TimeInterval = { MonotonicClock.seconds() }
    ) {
        self.powerManager = powerManager
        self.configuration = configuration
        self.notificationCenter = notificationCenter
        self.processes = processes
        self.reader = reader
        self.delayReader = delayReader
        self.displaySleeper = displaySleeper
        self.monotonicNow = monotonicNow
    }

    // MARK: - Lifecycle

    /// Starts observing lock and unlock, and re-applies when caffeination starts or the setting changes.
    public func start() {
        guard observers.isEmpty else { return }
        // The distributed center delivers on the queue we ask for; the main queue is the main actor.
        observers = [
            notificationCenter.addObserver(forName: Self.lockedNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setLocked(true) }
            },
            notificationCenter.addObserver(forName: Self.unlockedNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setLocked(false) }
            },
        ]
        // Both hooks can fire from the IPC thread or a setter; hop to where the state lives.
        powerManager.onCaffeinated = { [weak self] in
            Task { @MainActor in self?.apply() }
        }
        configuration.onLetDisplaySleepWhenLockedChanged = { [weak self] in
            Task { @MainActor in self?.apply() }
        }
    }

    /// Stops observing. Safe to call repeatedly. Does not restore the assertion: quitting releases it anyway.
    public func stop() {
        observers.forEach { notificationCenter.removeObserver($0) }
        observers = []
        powerManager.onCaffeinated = nil
        configuration.onLetDisplaySleepWhenLockedChanged = nil
        stopSweeping()
    }

    // MARK: - Events

    /// Records the lock state and applies it.
    func setLocked(_ locked: Bool) {
        isLocked = locked
        // Every lock starts a fresh clock and a fresh once-per-lock display sleep; unlock cancels everything.
        lockedAt = locked ? monotonicNow() : nil
        displaySlept = false
        apply()
    }

    /// Swaps the held assertion to whatever the policy wants now. A no-op when it already matches.
    func apply() {
        syncSweeping()
        guard let desired = Self.desiredType(
            isLocked: isLocked, isCaffeinated: powerManager.state.isActive,
            settingEnabled: configuration.letDisplaySleepWhenLocked, preferred: configuration.preferredAssertionType
        ), let current = powerManager.currentAssertionType, current != desired else { return }
        do {
            try powerManager.switchAssertionType(to: desired)
            logger.notice("Switched assertion \(current.rawValue, privacy: .public) -> \(desired.rawValue, privacy: .public) (locked: \(self.isLocked, privacy: .public))")
        } catch {
            logger.error("Could not switch assertion \(current.rawValue, privacy: .public) -> \(desired.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Other Apps' Display Assertions

    /// Whether the policy is currently letting the display sleep.
    private var isRelaxing: Bool {
        Self.isRelaxing(
            isLocked: isLocked, isCaffeinated: powerManager.state.isActive,
            settingEnabled: configuration.letDisplaySleepWhenLocked
        )
    }

    /// Whether the sweep timers are running (exposed for tests).
    var isSweeping: Bool { tickTimer != nil }

    /// Starts or stops the sweep so it runs exactly while the policy is relaxing.
    private func syncSweeping() {
        if isRelaxing {
            guard tickTimer == nil else { return }
            tickTimer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
                // Timer's block is nonisolated; hop to the main actor where the policy lives.
                Task { @MainActor in self?.tick() }
            }
            scheduleDelayTimer()
            tick()
        } else {
            stopSweeping()
        }
    }

    /// Cancels both timers.
    private func stopSweeping() {
        tickTimer?.invalidate()
        tickTimer = nil
        delayTimer?.invalidate()
        delayTimer = nil
    }

    /// Schedules the one-shot that lands on the screen-saver delay, when the delay is known and not "never".
    private func scheduleDelayTimer() {
        guard let delay = delayReader.delaySeconds(), delay > 0, let lockedAt else { return }
        let remaining = max(delay - (monotonicNow() - lockedAt), 0.5)
        delayTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// One sweep: end the user's `caffeinate -d`, then sleep the display if another app still holds it awake past the delay.
    func tick() {
        guard isRelaxing, let lockedAt else { return }
        let holders: [ForeignAssertion]
        do {
            holders = try reader.readAssertions()
        } catch {
            logger.error("Skipping lock sweep, could not read assertions: \(error.localizedDescription, privacy: .public)")
            return
        }

        // Phase 1: end display-holding caffeinate.
        let targets = Self.caffeinateToTerminate(
            relaxing: true, holders: holders, caffeinate: processes.caffeinateProcesses()
        )
        var terminatedPids = Set<Int32>()
        for target in targets {
            do {
                if try processes.terminate(target) {
                    terminatedPids.insert(target.pid)
                    logger.notice("Ended display-holding caffeinate pid \(target.pid) while locked")
                } else {
                    logger.debug("caffeinate pid \(target.pid) not signalled (already exited or changed)")
                }
            } catch {
                logger.error("Failed to terminate pid \(target.pid): \(error.localizedDescription, privacy: .public)")
            }
        }

        // Phase 2: what's left can't be ended; once the screen-saver delay has passed, sleep the display ourselves.
        let remaining = holders.filter { $0.blocksDisplaySleep && !terminatedPids.contains($0.pid) }
        guard Self.shouldSleepDisplay(
            relaxing: isRelaxing, delaySeconds: delayReader.delaySeconds(),
            secondsSinceLock: monotonicNow() - lockedAt, displayHolders: remaining, alreadyDone: displaySlept
        ) else { return }
        let names = remaining.map { "\($0.owningAppName):\($0.processName)" }.joined(separator: ", ")
        do {
            try displaySleeper.sleepDisplay()
            // Only mark done on success so a failed request is retried on the next tick.
            displaySlept = true
            logger.notice("Put the display to sleep while locked; display holders: \(names, privacy: .public)")
        } catch {
            logger.error("Could not sleep the display: \(error.localizedDescription, privacy: .public)")
        }
    }
}
