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

import CoreGraphics
import Foundation
import os

// MARK: - Injected Protocols

/// Reads the user's screen saver idle delay, which the policy uses as its "away long enough" threshold.
public protocol ScreenSaverDelayReading {
    /// Seconds of idle before the screen saver would start: 0 means "never", nil means unknown or invalid.
    func delaySeconds() -> TimeInterval?
}

/// Reads whether the screen is locked right now, so the policy doesn't depend on never missing a notification.
public protocol ScreenLockStateReading {
    /// True when locked, false when unlocked, nil when the session state can't be read.
    func isScreenLocked() -> Bool?
}

/// Reads the lock flag from the console session dictionary.
public struct SystemScreenLockStateReader: ScreenLockStateReading {
    /// Creates the reader.
    public init() {}

    /// `CGSSessionScreenIsLocked` is present (true) only while locked, so a readable dictionary without it means unlocked.
    public func isScreenLocked() -> Bool? {
        guard let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return dictionary["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// Puts the display to sleep without blocking the caller.
@MainActor
public protocol DisplaySleeping {
    /// Asks macOS to sleep the display now. The completion runs on the main actor once the attempt has
    /// finished for good (a child process has exited), never while one is still running.
    func requestSleep(completion: @escaping @MainActor (Result<Void, Error>) -> Void)
}

/// Errors from the real display sleeper.
public enum DisplaySleepError: Error, LocalizedError {
    /// `pmset` could not be started.
    case launchFailed(String)
    /// `pmset` did not exit within the timeout and was terminated.
    case timedOut
    /// A previous `pmset` is still running; only one is allowed in flight.
    case busy
    /// `pmset` exited non-zero, or exited zero but reported an error on stderr.
    case failed(status: Int32, stderr: String)

    /// Description including the exit status and stderr for logs.
    public var errorDescription: String? {
        switch self {
        case .launchFailed(let reason): return "Could not run pmset: \(reason)"
        case .timedOut: return "pmset displaysleepnow timed out"
        case .busy: return "pmset displaysleepnow is still running"
        case .failed(let status, let stderr): return "pmset displaysleepnow exited \(status): \(stderr)"
        }
    }
}

/// Thread-safe scratch space shared between the pipe reader, the exit handler and the timeout.
final class PmsetRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var stderrData = Data()
    private var timedOutFlag = false
    /// Most stderr kept; the rest is drained and dropped so the child never blocks on a full pipe.
    static let stderrCap = 4096

    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        appendLocked(data)
    }

    /// Reads and appends under one lock hold. The pipe reader and the exit handler both go through this,
    /// so bytes the reader has taken from the pipe can't still be in flight when the exit handler finishes.
    func consume(_ read: () -> Data?) {
        lock.lock(); defer { lock.unlock() }
        if let data = read() { appendLocked(data) }
    }

    private func appendLocked(_ data: Data) {
        let room = Self.stderrCap - stderrData.count
        if room > 0 { stderrData.append(data.prefix(room)) }
    }

    /// Everything kept so far, trimmed.
    var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var timedOut: Bool {
        get { lock.lock(); defer { lock.unlock() }; return timedOutFlag }
        set { lock.lock(); defer { lock.unlock() }; timedOutFlag = newValue }
    }
}

/// Real display sleep through `pmset displaysleepnow`.
///
/// Apple silicon has no `IODisplayWrangler` and no public API to sleep the display; `pmset` is the
/// supported route (it talks to the private display manager itself) and needs no root.
/// The child runs off the main actor: its exit is reported back through a termination handler.
@MainActor
public final class PmsetDisplaySleeper: DisplaySleeping {
    /// How long to wait for pmset before asking it to stop.
    static let timeout: TimeInterval = 5
    /// How long a stopped pmset gets to exit before it is killed.
    static let killGrace: TimeInterval = 1

    /// Whether a child is still alive; cleared only once its exit is confirmed.
    private var inFlight = false
    /// Identifies the current run so a late callback from an older one is ignored.
    private var runToken = UUID()
    private var timeoutTask: Task<Void, Never>?
    /// The caller's callback, kept here so the background exit handler never has to capture it.
    private var pendingCompletion: (@MainActor (Result<Void, Error>) -> Void)?

    /// Creates the sleeper. Nonisolated so it can be a default argument of the policy's initializer.
    nonisolated public init() {}

    /// Starts `pmset displaysleepnow` and reports the outcome once the child has exited.
    public func requestSleep(completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        guard !inFlight else {
            completion(.failure(DisplaySleepError.busy))
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        let pipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = pipe
        let runState = PmsetRunState()
        let reading = pipe.fileHandleForReading
        reading.readabilityHandler = { handle in
            runState.consume {
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return nil }
                return data
            }
        }
        let token = UUID()
        process.terminationHandler = { [weak self] finished in
            // Runs on a background queue: collect what is left in the pipe here, not on the main actor.
            reading.readabilityHandler = nil
            runState.consume { try? reading.readToEnd() }
            let status = finished.terminationStatus
            Task { @MainActor in
                self?.finish(token: token, status: status, runState: runState)
            }
        }
        do {
            try process.run()
        } catch {
            reading.readabilityHandler = nil
            completion(.failure(DisplaySleepError.launchFailed(error.localizedDescription)))
            return
        }
        inFlight = true
        runToken = token
        pendingCompletion = completion
        let pid = process.processIdentifier
        timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            runState.timedOut = true
            kill(pid, SIGTERM)
            try? await Task.sleep(nanoseconds: UInt64(Self.killGrace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // Still not exited: the in-flight flag stays set until the termination handler fires.
            kill(pid, SIGKILL)
        }
    }

    /// Maps a confirmed exit to a result and frees the in-flight slot.
    private func finish(
        token: UUID, status: Int32, runState: PmsetRunState
    ) {
        guard token == runToken, let completion = pendingCompletion else { return }
        pendingCompletion = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        inFlight = false
        completion(Self.outcome(status: status, stderr: runState.stderrText, timedOut: runState.timedOut))
    }

    /// pmset can print a display-sleep failure on stderr and still exit zero, so any stderr is a failure.
    nonisolated static func outcome(status: Int32, stderr: String, timedOut: Bool) -> Result<Void, Error> {
        if timedOut { return .failure(DisplaySleepError.timedOut) }
        if status != 0 || !stderr.isEmpty { return .failure(DisplaySleepError.failed(status: status, stderr: stderr)) }
        return .success(())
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
    ///   - preferred: The type the session asked for; restored whenever the policy isn't relaxing it.
    public nonisolated static func desiredType(
        isLocked: Bool, isCaffeinated: Bool, settingEnabled: Bool, preferred: PowerAssertionType
    ) -> PowerAssertionType? {
        guard isCaffeinated else { return nil }
        // System-sleep-only still blocks idle sleep; it just stops blocking display sleep. A session that
        // never held the display awake has nothing to relax and keeps its own type.
        let relaxing = isRelaxing(isLocked: isLocked, isCaffeinated: isCaffeinated, settingEnabled: settingEnabled)
        return relaxing && preferred == .preventUserIdleDisplaySleep ? .preventUserIdleSystemSleep : preferred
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
    private let lockReader: ScreenLockStateReading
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
    /// Whether a display-sleep request is awaiting its result.
    private var sleepInFlight = false
    /// Bumped on every lock and unlock; a display-sleep result from an older generation is stale.
    private var lockGeneration = 0
    /// Bumped by `stop()`; work queued before it must not touch the policy afterwards.
    private var runGeneration = 0
    /// Whether `start()` has run without a later `stop()`.
    private var isStarted = false
    /// Repeating sweep while the policy is relaxing.
    private var tickTimer: Timer?
    /// Repeating check that runs whenever caffeinated with the setting on, locked or not: it re-reads the lock
    /// state and retries a swap that failed. The sweep timers can't do this, as they only run while locked.
    private var reconcileTimer: Timer?
    /// One-shot at the screen-saver delay so the display sleeps on time, not up to a tick late.
    private var delayTimer: Timer?

    /// Seconds between sweeps while locked.
    public nonisolated static let tickInterval: TimeInterval = 30
    /// Seconds between lock-state and assertion-type reconciles.
    public nonisolated static let reconcileInterval: TimeInterval = 30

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
        lockReader: ScreenLockStateReading = SystemScreenLockStateReader(),
        monotonicNow: @escaping () -> TimeInterval = { MonotonicClock.seconds() }
    ) {
        self.powerManager = powerManager
        self.configuration = configuration
        self.notificationCenter = notificationCenter
        self.processes = processes
        self.reader = reader
        self.delayReader = delayReader
        self.displaySleeper = displaySleeper
        self.lockReader = lockReader
        self.monotonicNow = monotonicNow
    }

    // MARK: - Lifecycle

    /// Starts observing lock and unlock, reads the current lock state, and re-applies when
    /// caffeination starts or the setting changes. Decaffeination reaches the policy through ``refresh()``,
    /// which the app calls from the same `onDecaffeinated` hook the SleepEnforcer uses.
    public func start() {
        guard observers.isEmpty else { return }
        isStarted = true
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
        powerManager.onCaffeinated = { [weak self] in self?.queueRefresh() }
        configuration.onLetDisplaySleepWhenLockedChanged = { [weak self] in self?.queueRefresh() }
        // Notifications only report changes, so a launch while locked has to read the state itself.
        if let locked = lockReader.isScreenLocked(), locked != isLocked {
            setLocked(locked)
        }
        syncReconcileTimer()
    }

    /// Stops observing and invalidates queued work. Safe to call repeatedly. Does not restore the assertion:
    /// quitting releases it anyway.
    public func stop() {
        observers.forEach { notificationCenter.removeObserver($0) }
        observers = []
        isStarted = false
        runGeneration += 1
        powerManager.onCaffeinated = nil
        configuration.onLetDisplaySleepWhenLockedChanged = nil
        stopSweeping()
        stopReconciling()
    }

    /// Re-applies the policy to the current caffeination state. The app calls this when caffeination ends,
    /// so the sweep timers don't outlive the session.
    public func refresh() {
        guard isStarted else { return }
        reconcileLockState()
        apply()
    }

    /// Hops to the main actor and refreshes, unless `stop()` ran in between.
    nonisolated private func queueRefresh() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let generation = self.runGeneration
            await Task.yield()
            guard self.runGeneration == generation else { return }
            self.refresh()
        }
    }

    // MARK: - Events

    /// Records the lock state and applies it.
    func setLocked(_ locked: Bool) {
        isLocked = locked
        // Every lock starts a fresh clock and a fresh once-per-lock display sleep; unlock cancels everything.
        lockedAt = locked ? monotonicNow() : nil
        displaySlept = false
        lockGeneration += 1
        apply()
    }

    /// Adopts the lock state the system reports now, if it differs from what was announced. Catches a dropped
    /// notification; a nil read (state unknown) changes nothing.
    private func reconcileLockState() {
        guard let locked = lockReader.isScreenLocked(), locked != isLocked else { return }
        logger.notice("Lock state out of sync with notifications, now \(locked ? "locked" : "unlocked", privacy: .public)")
        setLocked(locked)
    }

    /// Swaps the held assertion to whatever the policy wants now. A no-op when it already matches.
    func apply() {
        syncSweeping()
        syncReconcileTimer()
        guard let requested = powerManager.requestedAssertionType, let desired = Self.desiredType(
            isLocked: isLocked, isCaffeinated: powerManager.state.isActive,
            settingEnabled: configuration.letDisplaySleepWhenLocked, preferred: requested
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
                Task { @MainActor in self?.timerFired() }
            }
            scheduleDelayTimer()
            tick()
        } else {
            stopSweeping()
        }
    }

    /// Whether the reconcile timer is running (exposed for tests).
    var isReconciling: Bool { reconcileTimer != nil }

    /// Runs the reconcile timer exactly while caffeinated with the setting on, whatever the last-seen lock state.
    private func syncReconcileTimer() {
        let wanted = isStarted && powerManager.state.isActive && configuration.letDisplaySleepWhenLocked
        guard wanted else {
            stopReconciling()
            return
        }
        guard reconcileTimer == nil else { return }
        let generation = runGeneration
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: Self.reconcileInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.runGeneration == generation, self.reconcileTimer != nil else { return }
                self.reconcileTick()
            }
        }
    }

    private func stopReconciling() {
        reconcileTimer?.invalidate()
        reconcileTimer = nil
    }

    /// One reconcile: adopt the system's lock state, then retry any swap that hasn't landed. Process
    /// termination and display sleep stay in the sweep, which only runs while relaxing.
    func reconcileTick() {
        powerManager.retryPendingReleases()
        reconcileLockState()
        apply()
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
            Task { @MainActor in self?.timerFired() }
        }
    }

    /// A timer callback that was already queued when the sweep stopped must not run or re-arm anything.
    private func timerFired() {
        guard isStarted, tickTimer != nil else { return }
        tick()
    }

    /// One sweep: end the user's `caffeinate -d`, then sleep the display if another app still holds it awake past the delay.
    func tick() {
        // Cheap housekeeping first: retry releases that failed earlier.
        powerManager.retryPendingReleases()
        // A dropped notification is corrected here, before any process or display action.
        let before = lockGeneration
        reconcileLockState()
        guard lockGeneration == before else { return }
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
        guard !sleepInFlight else { return }
        let elapsed = monotonicNow() - lockedAt
        let candidates = holders.filter { $0.blocksDisplaySleep && !terminatedPids.contains($0.pid) }
        guard Self.shouldSleepDisplay(
            relaxing: isRelaxing, delaySeconds: delayReader.delaySeconds(),
            secondsSinceLock: elapsed, displayHolders: candidates, alreadyDone: displaySlept
        ) else { return }
        // The first read predates the sweep; a holder may have exited since. Decide on a fresh one, and
        // defer (without spending this lock's one attempt) when it can't be read.
        let fresh: [ForeignAssertion]
        do {
            fresh = try reader.readAssertions()
        } catch {
            logger.error("Deferring display sleep, could not re-read assertions: \(error.localizedDescription, privacy: .public)")
            return
        }
        let remaining = fresh.filter { $0.blocksDisplaySleep && !terminatedPids.contains($0.pid) }
        guard !remaining.isEmpty else { return }
        let names = remaining.map { "\($0.owningAppName):\($0.processName)" }.joined(separator: ", ")
        let generation = lockGeneration
        sleepInFlight = true
        displaySleeper.requestSleep { [weak self] result in
            guard let self else { return }
            self.sleepInFlight = false
            // A result that belongs to an earlier lock says nothing about this one.
            guard self.isStarted, generation == self.lockGeneration else {
                self.logger.debug("Ignoring display sleep result from an earlier lock")
                return
            }
            switch result {
            case .success:
                // Only mark done on success so a failed request is retried on the next tick.
                self.displaySlept = true
                self.logger.notice("Put the display to sleep while locked; display holders: \(names, privacy: .public)")
            case .failure(let error):
                self.logger.error("Could not sleep the display: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
