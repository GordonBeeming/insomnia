// BaristaMode.swift — InsomniaCore
//
// Lid-driven caffeination. While Barista mode is on, closing the lid decaffeinates,
// switches Wi-Fi off (it can keep a closed Mac awake) and sleeps the Mac; opening
// the lid restores Wi-Fi (only if Barista turned it off) and caffeinates indefinitely.
//
// All decisions live in the pure `BaristaMode.decide` function. Every system
// touchpoint (lid, Wi-Fi, displays, sleep, lid notifications) is an injected
// protocol so tests never touch Wi-Fi or sleep the Mac.

import Foundation
import CoreGraphics
import CoreWLAN
import IOKit
import IOKit.pwr_mgt
#if canImport(AppKit)
import AppKit
#endif
import os

// MARK: - Injected Protocols

/// Reads whether the lid is closed.
public protocol LidStateReading: Sendable {
    /// True when the lid is closed, false when open, nil when it can't be read (no action is taken then).
    func isLidClosed() -> Bool?
}

/// Delivers "the lid may have changed" signals; the receiver re-reads the lid itself.
@MainActor
public protocol LidEventSourcing: AnyObject {
    /// Starts delivering signals to `handler` on the main actor. Calling it twice replaces the handler.
    func start(handler: @escaping @MainActor @Sendable () -> Void)
    /// Stops delivering signals and releases every system resource. Safe to call repeatedly.
    func stop()
}

/// Reads and switches Wi-Fi power.
public protocol WiFiControlling: Sendable {
    /// True when Wi-Fi is on, false when off, nil when there is no Wi-Fi interface.
    func isPowerOn() -> Bool?
    /// Switches Wi-Fi power. Throws when there is no interface or the system refuses.
    func setPower(_ on: Bool) throws
}

/// Reports whether an external display is attached.
public protocol ExternalDisplayReading: Sendable {
    /// True when any online display is not the built-in panel.
    func hasExternalDisplay() -> Bool
}

// MARK: - Decision Types

/// What just happened that Barista should react to.
public enum BaristaEvent: Equatable, Sendable {
    /// The lid went from open to closed.
    case lidClosed
    /// The lid went from closed to open.
    case lidOpened
    /// The app launched; act on whatever state the lid is in.
    case launch
    /// Barista mode was just switched on.
    case enabled
    /// An input to the closed-lid policy changed without the lid moving (the external-display setting).
    case configurationChanged
}

/// One step Barista performs, in order.
public enum BaristaAction: Equatable, Sendable {
    /// End all caffeination (and with it, other apps' `caffeinate` via the enforcer sweep).
    case decaffeinate
    /// Switch Wi-Fi off and remember that Barista did it.
    case wifiOff
    /// Switch Wi-Fi on and forget the flag.
    case wifiOn
    /// Forget the "Barista turned Wi-Fi off" flag without touching Wi-Fi (the user already turned it back on).
    case clearWifiFlag
    /// Caffeinate indefinitely.
    case caffeinate
    /// Put the Mac to sleep.
    case sleepNow
}

/// Failures specific to Barista's system calls.
public enum BaristaError: Error, LocalizedError {
    /// The Mac has no Wi-Fi interface (or CoreWLAN can't see one).
    case noWiFiInterface

    public var errorDescription: String? {
        switch self {
        case .noWiFiInterface: return "No Wi-Fi interface available"
        }
    }
}

// MARK: - Barista Mode

/// Drives caffeination and Wi-Fi from the lid.
///
/// Main-actor isolated: lid notifications, the menu and the enforcer all run on the main thread,
/// so a lid event and an enforcement pass can't interleave and the state needs no lock.
@MainActor
public final class BaristaMode {
    // MARK: - Decision

    /// Decides what to do for one event. Pure: no I/O, no clock.
    ///
    /// - Parameters:
    ///   - event: What happened.
    ///   - lidClosed: The lid as just read; nil (unreadable) means do nothing.
    ///   - externalDisplay: Whether an external display is attached.
    ///   - stayAwakeWithDisplay: The "stay awake with an external display" setting.
    ///   - wifiOn: Wi-Fi power, nil when unknown (Wi-Fi is then left alone).
    ///   - weTurnedWifiOff: The persisted "Barista switched Wi-Fi off" flag.
    ///   - isIndefinitelyCaffeinated: Whether an indefinite session is already running.
    public nonisolated static func decide(
        event: BaristaEvent, lidClosed: Bool?, externalDisplay: Bool, stayAwakeWithDisplay: Bool,
        wifiOn: Bool?, weTurnedWifiOff: Bool, isIndefinitelyCaffeinated: Bool
    ) -> [BaristaAction] {
        guard let lidClosed else { return [] }

        // A closed lid docked to an external display, with the opt-in setting, is a working clamshell
        // setup: it gets the lid-open treatment (Wi-Fi restored if ours, caffeinated) rather than sleep.
        let sleepsOnClose = lidClosed && !(stayAwakeWithDisplay && externalDisplay)

        if sleepsOnClose {
            var actions: [BaristaAction] = [.decaffeinate]
            if wifiOn == true { actions.append(.wifiOff) }
            // Every closed-lid path sleeps, launch and enable included: a restart with the lid shut must
            // end decaffeinated, Wi-Fi off and asleep. Loops are prevented by the lid-state dedupe and
            // the pre-sleep lid re-read, not by skipping the sleep.
            actions.append(.sleepNow)
            return actions
        }

        var actions: [BaristaAction] = []
        switch (wifiOn, weTurnedWifiOff) {
        case (false, true): actions.append(.wifiOn)
        // The user switched Wi-Fi on themselves while the lid was shut; ownership of it is theirs again.
        case (true, true): actions.append(.clearWifiFlag)
        // Off with no flag means the user turned it off: leave it.
        default: break
        }
        if !isIndefinitelyCaffeinated { actions.append(.caffeinate) }
        return actions
    }

    // MARK: - Dependencies

    private let scheduler: CaffeinationScheduler
    private let configuration: InsomniaConfiguration
    private let lid: LidStateReading
    private let events: LidEventSourcing
    private let wifi: WiFiControlling
    private let displays: ExternalDisplayReading
    private let sleeper: SystemSleeping
    private let logger = Logger(subsystem: BuildEnvironment.bundleIdentifier, category: "Barista")

    // MARK: - State

    /// The last effective state acted on (lid closed and not docked-and-staying-awake), so a repeated
    /// notification for the same state is ignored. Keyed on the policy outcome rather than the raw lid so a
    /// change to the setting or the attached display, with the lid shut, still counts as a change.
    private var lastLidClosed: Bool?
    /// Whether `start()` has run without a later `stop()`; events arriving otherwise do nothing.
    private var isRunning = false
    /// Bumped on every start and stop, so a callback queued by an earlier run (or an old source) can tell it is stale.
    private var generation = 0
    /// Whether the current caffeination was started by Barista. Only then does turning Barista off end it;
    /// a manual session that was already running when Barista came on is left alone. In memory only: after a
    /// restart Barista can't tell its session from a manual one, and leaving it running is the safe side.
    private var ownsSession = false

    // MARK: - Initialization

    /// Creates Barista mode. Defaults wire the real system implementations.
    public init(
        scheduler: CaffeinationScheduler,
        configuration: InsomniaConfiguration,
        lid: LidStateReading = IOKitLidStateReader(),
        events: LidEventSourcing? = nil,
        wifi: WiFiControlling = CoreWLANController(),
        displays: ExternalDisplayReading = SystemExternalDisplayReader(),
        sleeper: SystemSleeping = IOKitSystemSleeper()
    ) {
        self.scheduler = scheduler
        self.configuration = configuration
        self.lid = lid
        // The real source is main-actor isolated, so it is built here rather than as a default argument.
        self.events = events ?? IOKitLidEventSource()
        self.wifi = wifi
        self.displays = displays
        self.sleeper = sleeper
    }

    // MARK: - Lifecycle

    /// Starts listening for lid changes, hooks the configuration's on/off callbacks, and handles launch.
    ///
    /// Takes over `onBaristaEnabled` and `onBaristaDisabled`; wire nothing else to them.
    public func start() {
        generation += 1
        isRunning = true
        let current = generation
        configuration.onBaristaEnabled = { [weak self] in
            // The configuration setter isn't actor-isolated, so hop before touching main-actor state.
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.handle(.enabled)
            }
        }
        configuration.onBaristaExternalDisplaySettingChanged = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.handle(.configurationChanged)
            }
        }
        configuration.onBaristaDisabled = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.handleDisabled()
            }
        }
        events.start { [weak self] in
            guard let self, self.generation == current else { return }
            self.lidSignalReceived()
        }
        handle(.launch)
    }

    /// Stops listening and drops the configuration hooks. Safe to call repeatedly.
    public func stop() {
        isRunning = false
        generation += 1
        events.stop()
        configuration.onBaristaEnabled = nil
        configuration.onBaristaDisabled = nil
        configuration.onBaristaExternalDisplaySettingChanged = nil
        lastLidClosed = nil
    }

    // MARK: - Handling

    /// Turns a "something changed" signal into the right lid event by re-reading the lid.
    private func lidSignalReceived() {
        guard let closed = lid.isLidClosed() else {
            logger.error("Could not read the lid state")
            return
        }
        handle(closed ? .lidClosed : .lidOpened)
    }

    /// Barista was switched off: give Wi-Fi back if Barista took it, hand caffeination back to the
    /// schedules, and forget the lid state.
    private func handleDisabled() {
        lastLidClosed = nil
        restoreWifiAfterDisable()
        if ownsSession {
            ownsSession = false
            perform("end Barista session") { try scheduler.cancelAll() }
        }
        // `isScheduleSuspended` follows `configuration.baristaMode`, already false here, so rules take effect now.
        scheduler.evaluateSchedules()
    }

    /// Switches Wi-Fi back on if Barista turned it off, clearing the flag only once Wi-Fi is confirmed on.
    private func restoreWifiAfterDisable() {
        guard configuration.baristaTurnedWifiOff else { return }
        switch wifi.isPowerOn() {
        case true?:
            // The user already turned it back on.
            configuration.baristaTurnedWifiOff = false
        case false?:
            logger.notice("Barista: restoring Wi-Fi because Barista was turned off")
            if perform("Wi-Fi on", { try wifi.setPower(true) }) { configuration.baristaTurnedWifiOff = false }
        case nil:
            // Unknown: keep the flag so the next lid-open (or re-enable) can still restore it.
            logger.error("Barista: Wi-Fi state unreadable, keeping the restore flag")
        }
    }

    /// Handles one event: reads the world, decides, applies.
    ///
    /// The lid is always re-read, never trusted from the event: a `.lidClosed` while the lid reads open
    /// is a stale notification and is ignored. Transitions that repeat the last seen state are ignored too.
    public func handle(_ event: BaristaEvent) {
        guard isRunning, configuration.baristaMode else { return }
        guard let closed = lid.isLidClosed() else {
            logger.error("Could not read the lid state; taking no action")
            return
        }

        let external = displays.hasExternalDisplay()
        let stay = configuration.baristaStayAwakeWithExternalDisplay
        let effectiveClosed = closed && !(stay && external)

        switch event {
        case .lidClosed where !closed, .lidOpened where closed:
            logger.debug("Ignoring stale lid event; the lid reads \(closed ? "closed" : "open", privacy: .public)")
            return
        case .lidClosed, .lidOpened, .configurationChanged:
            guard effectiveClosed != lastLidClosed else { return }
        case .launch, .enabled:
            break
        }

        let actions = Self.decide(
            event: event, lidClosed: closed, externalDisplay: external,
            stayAwakeWithDisplay: stay,
            wifiOn: wifi.isPowerOn(), weTurnedWifiOff: configuration.baristaTurnedWifiOff,
            isIndefinitelyCaffeinated: scheduler.powerManager.state == .caffeinatedIndefinitely
        )
        // Recorded only once every step worked. After a failure the memory is dropped entirely, not left at
        // the previous state, so the next signal for either lid state re-runs its actions.
        lastLidClosed = apply(actions) ? effectiveClosed : nil
    }

    /// Performs actions in order. Each failure is logged and the rest still run, so a Wi-Fi error never blocks sleep.
    ///
    /// - Returns: false when decaffeinate, caffeinate, the sleep request or a Wi-Fi restore failed. A failed
    ///   Wi-Fi switch-off doesn't count: retrying it on every signal would just re-trigger sleep.
    private func apply(_ actions: [BaristaAction]) -> Bool {
        var succeeded = true
        for action in actions {
            logger.notice("Barista: \(String(describing: action), privacy: .public)")
            switch action {
            case .decaffeinate:
                // cancelAll rather than powerManager.decaffeinate so the app watcher and the
                // onDecaffeinated hook (the enforcer sweep) both run.
                if perform("decaffeinate", { try scheduler.cancelAll() }) {
                    ownsSession = false
                } else {
                    succeeded = false
                }
            case .wifiOff:
                if perform("Wi-Fi off", { try wifi.setPower(false) }) {
                    configuration.baristaTurnedWifiOff = true
                }
            case .wifiOn:
                if perform("Wi-Fi on", { try wifi.setPower(true) }) {
                    configuration.baristaTurnedWifiOff = false
                } else {
                    // Retried by the wake re-checks; unlike switching off, this can't loop the Mac into sleep.
                    succeeded = false
                }
            case .clearWifiFlag:
                configuration.baristaTurnedWifiOff = false
            case .caffeinate:
                let ok = perform("caffeinate") {
                    // A while-app watch would later decaffeinate on its own; end it before replacing the session.
                    if case .caffeinatedWhileRunning = scheduler.powerManager.state { try scheduler.cancelAll() }
                    try scheduler.powerManager.caffeinate()
                }
                if ok { ownsSession = true } else { succeeded = false }
            case .sleepNow:
                // The lid may have been reopened since the decision (Wi-Fi and decaffeinate take time);
                // sleeping then would put a Mac the user is looking at straight back to sleep.
                guard lid.isLidClosed() == true else {
                    logger.notice("Barista: lid no longer reads closed, skipping sleep")
                    continue
                }
                if !perform("sleep", { try sleeper.sleepNow() }) { succeeded = false }
            }
        }
        return succeeded
    }

    /// Runs a throwing step, logging a failure. Returns whether it succeeded.
    @discardableResult
    private func perform(_ name: String, _ step: () throws -> Void) -> Bool {
        do {
            try step()
            return true
        } catch {
            logger.error("Barista \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - Real Implementations

/// Reads `AppleClamshellState` from the power-management root domain.
public final class IOKitLidStateReader: LidStateReading, @unchecked Sendable {
    /// Registry path of the root power domain.
    static let rootDomainPath = "IOPower:/IOPowerConnection/IOPMrootDomain"

    /// Creates the reader.
    public init() {}

    /// True when the clamshell is closed; nil on a Mac without a lid or when the property is missing.
    public func isLidClosed() -> Bool? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, Self.rootDomainPath)
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        // Create-rule property: takeRetainedValue balances the retain.
        guard let value = IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return value as? Bool
    }
}

/// Carries the handler into the C callback. Retained by the source for as long as the notifier lives.
private final class LidCallbackBox: @unchecked Sendable {
    let handler: @MainActor @Sendable () -> Void
    init(handler: @escaping @MainActor @Sendable () -> Void) { self.handler = handler }
}

/// Real lid signals: the root domain's clamshell message plus `NSWorkspace.didWakeNotification`.
///
/// A wake caused by opening the lid can arrive before, or without, the clamshell message, so both
/// paths just tell `BaristaMode` to re-read the lid.
@MainActor
public final class IOKitLidEventSource: LidEventSourcing {
    /// `kIOPMMessageClamshellStateChange` = `iokit_family_msg(sub_iokit_powermanagement, 0x100)`:
    /// sys_iokit (0x38 << 26) | sub_iokit_powermanagement (13 << 14) | 0x100. The macro isn't imported into Swift.
    nonisolated static let clamshellStateChangeMessage: UInt32 = 0xE000_0000 | (13 << 14) | 0x100

    private var port: IONotificationPortRef?
    private var notifier: io_object_t = IO_OBJECT_NULL
    private var rootDomain: io_registry_entry_t = IO_OBJECT_NULL
    private var box: Unmanaged<LidCallbackBox>?
    private var wakeObserver: NSObjectProtocol?
    /// Fires when displays are plugged, unplugged or rearranged, which can flip the docked-clamshell policy.
    private var screenObserver: NSObjectProtocol?
    /// The handler given to `start`, kept for the delayed wake re-checks.
    private var currentHandler: (@MainActor @Sendable () -> Void)?
    /// Pending delayed re-checks after a wake; cancelled by the next wake and by `stop()`.
    private var wakeRechecks: [Task<Void, Never>] = []
    /// Seconds after a wake at which the lid is read again.
    private let wakeRecheckDelays: [TimeInterval]
    private let logger = Logger(subsystem: BuildEnvironment.bundleIdentifier, category: "BaristaLidEvents")

    /// Creates an idle source. Callers must `stop()` it before dropping it; deinit can't (it isn't main-actor isolated).
    ///
    /// - Parameter wakeRecheckDelays: When to re-read the lid after a wake, besides immediately. The lid
    ///   reading can settle after the wake notification, so a single read may still see the old state.
    public init(wakeRecheckDelays: [TimeInterval] = [2, 10]) {
        self.wakeRecheckDelays = wakeRecheckDelays
    }

    /// Signals the handler now and again after each recheck delay.
    func wakeReceived() {
        guard let handler = currentHandler else { return }
        cancelWakeRechecks()
        handler()
        wakeRechecks = wakeRecheckDelays.map { delay in
            Task { @MainActor in
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                handler()
            }
        }
    }

    private func cancelWakeRechecks() {
        wakeRechecks.forEach { $0.cancel() }
        wakeRechecks = []
    }

    /// Registers the clamshell interest notification and the wake observer.
    public func start(handler: @escaping @MainActor @Sendable () -> Void) {
        stop()
        currentHandler = handler

        let callbackBox = Unmanaged.passRetained(LidCallbackBox(handler: handler))
        box = callbackBox

        let callback: IOServiceInterestCallback = { refcon, _, messageType, _ in
            guard messageType == IOKitLidEventSource.clamshellStateChangeMessage, let refcon else { return }
            let handler = Unmanaged<LidCallbackBox>.fromOpaque(refcon).takeUnretainedValue().handler
            // The port's run loop source is on the main run loop, but the C callback type has no isolation.
            Task { @MainActor in handler() }
        }

        rootDomain = IORegistryEntryFromPath(kIOMainPortDefault, IOKitLidStateReader.rootDomainPath)
        if rootDomain != IO_OBJECT_NULL, let newPort = IONotificationPortCreate(kIOMainPortDefault) {
            let result = IOServiceAddInterestNotification(
                newPort, rootDomain, kIOGeneralInterest, callback, callbackBox.toOpaque(), &notifier
            )
            if result == KERN_SUCCESS {
                port = newPort
                if let source = IONotificationPortGetRunLoopSource(newPort)?.takeUnretainedValue() {
                    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                }
            } else {
                logger.error("Could not register for clamshell messages: \(result, privacy: .public)")
                IONotificationPortDestroy(newPort)
            }
        } else {
            logger.error("Could not open the root power domain for lid notifications")
        }

        #if canImport(AppKit)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.wakeReceived() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.currentHandler?() }
        }
        #endif
    }

    /// Releases the notifier, port, registry entry, handler box and wake observer.
    public func stop() {
        cancelWakeRechecks()
        currentHandler = nil
        #if canImport(AppKit)
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        #endif
        if notifier != IO_OBJECT_NULL {
            IOObjectRelease(notifier)
            notifier = IO_OBJECT_NULL
        }
        if let port {
            if let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            IONotificationPortDestroy(port)
            self.port = nil
        }
        if rootDomain != IO_OBJECT_NULL {
            IOObjectRelease(rootDomain)
            rootDomain = IO_OBJECT_NULL
        }
        // Only after the notifier is gone can the callback no longer see the box.
        box?.release()
        box = nil
    }
}

/// Real Wi-Fi control through CoreWLAN.
public final class CoreWLANController: WiFiControlling, @unchecked Sendable {
    /// Creates the controller.
    public init() {}

    /// The default Wi-Fi interface's power, nil when the Mac has none.
    public func isPowerOn() -> Bool? {
        CWWiFiClient.shared().interface()?.powerOn()
    }

    /// Switches the default Wi-Fi interface on or off.
    public func setPower(_ on: Bool) throws {
        guard let interface = CWWiFiClient.shared().interface() else { throw BaristaError.noWiFiInterface }
        try interface.setPower(on)
    }
}

/// Real external-display detection through CoreGraphics.
public final class SystemExternalDisplayReader: ExternalDisplayReading, @unchecked Sendable {
    /// Creates the reader.
    public init() {}

    /// True when any online display is not built in. An unreadable list counts as none, the sleeping direction.
    public func hasExternalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }
}
