// BaristaModeTests.swift — InsomniaCoreTests
//
// Tests for Barista mode: the pure decision table, the orchestrating class driven
// by fakes (never real Wi-Fi, lid or sleep), and the configuration keys it adds.

import XCTest
import AppKit
@testable import InsomniaCore

// MARK: - Fakes

/// Lid fake whose state the test sets.
private final class FakeLid: LidStateReading, @unchecked Sendable {
    var closed: Bool?
    /// Readings returned first, one per read, before falling back to `closed`.
    var script: [Bool?] = []
    init(closed: Bool?) { self.closed = closed }
    func isLidClosed() -> Bool? { script.isEmpty ? closed : script.removeFirst() }
}

/// Event source fake; `fire()` simulates a lid notification.
@MainActor
private final class FakeEvents: LidEventSourcing {
    var handler: (@MainActor @Sendable () -> Void)?
    var startCount = 0
    var stopCount = 0
    func start(handler: @escaping @MainActor @Sendable () -> Void) { startCount += 1; self.handler = handler }
    func stop() { stopCount += 1; handler = nil }
    func fire() { handler?() }
}

/// Wi-Fi fake that records every switch.
private final class FakeWiFi: WiFiControlling, @unchecked Sendable {
    var on: Bool?
    var failSet = false
    var setCalls: [Bool] = []
    init(on: Bool?) { self.on = on }
    func isPowerOn() -> Bool? { on }
    func setPower(_ on: Bool) throws {
        setCalls.append(on)
        if failSet { throw BaristaError.noWiFiInterface }
        self.on = on
    }
}

/// Display fake.
private final class FakeDisplays: ExternalDisplayReading, @unchecked Sendable {
    var external: Bool
    init(external: Bool) { self.external = external }
    func hasExternalDisplay() -> Bool { external }
}

/// Sleeper fake that counts calls.
private final class FakeSleeper: SystemSleeping, @unchecked Sendable {
    var count = 0
    var fail = false
    func sleepNow() throws {
        count += 1
        if fail { throw BaristaError.noWiFiInterface }
    }
}

// MARK: - Decision Table

final class BaristaDecisionTests: XCTestCase {
    private func decide(
        _ event: BaristaEvent, lid: Bool? = true, external: Bool = false, stay: Bool = false,
        wifi: Bool? = true, flag: Bool = false, caffeinated: Bool = false
    ) -> [BaristaAction] {
        BaristaMode.decide(
            event: event, lidClosed: lid, externalDisplay: external, stayAwakeWithDisplay: stay,
            wifiOn: wifi, weTurnedWifiOff: flag, isIndefinitelyCaffeinated: caffeinated
        )
    }

    func testCloseDecaffeinatesTurnsWifiOffAndSleeps() {
        XCTAssertEqual(decide(.lidClosed), [.decaffeinate, .wifiOff, .sleepNow])
    }

    func testCloseWithWifiAlreadyOffSkipsWifiButStillSleeps() {
        XCTAssertEqual(decide(.lidClosed, wifi: false), [.decaffeinate, .sleepNow])
    }

    func testCloseWithUnknownWifiLeavesWifiAlone() {
        XCTAssertEqual(decide(.lidClosed, wifi: nil), [.decaffeinate, .sleepNow])
    }

    func testDockedClosedLidBehavesLikeOpen() {
        XCTAssertEqual(decide(.lidClosed, external: true, stay: true), [.caffeinate])
        XCTAssertEqual(decide(.lidClosed, external: true, stay: true, wifi: false, flag: true), [.wifiOn, .caffeinate])
        XCTAssertEqual(decide(.lidClosed, external: true, stay: true, caffeinated: true), [])
    }

    func testExternalDisplayWithSettingOffStillSleeps() {
        XCTAssertEqual(decide(.lidClosed, external: true, stay: false), [.decaffeinate, .wifiOff, .sleepNow])
    }

    func testSettingOnWithoutDisplaySleeps() {
        XCTAssertEqual(decide(.lidClosed, external: false, stay: true), [.decaffeinate, .wifiOff, .sleepNow])
    }

    func testLaunchWithLidClosedSleeps() {
        XCTAssertEqual(decide(.launch), [.decaffeinate, .wifiOff, .sleepNow])
    }

    func testEnabledWithLidClosedSleeps() {
        XCTAssertEqual(decide(.enabled), [.decaffeinate, .wifiOff, .sleepNow])
    }

    func testLaunchDockedClosedCaffeinates() {
        XCTAssertEqual(decide(.launch, external: true, stay: true), [.caffeinate])
    }

    func testOpenRestoresWifiWeTurnedOffThenCaffeinates() {
        XCTAssertEqual(decide(.lidOpened, lid: false, wifi: false, flag: true), [.wifiOn, .caffeinate])
    }

    func testOpenLeavesWifiOffWhenUserTurnedItOff() {
        XCTAssertEqual(decide(.lidOpened, lid: false, wifi: false, flag: false), [.caffeinate])
    }

    func testOpenClearsFlagWhenUserTurnedWifiOnWhileClosed() {
        XCTAssertEqual(decide(.lidOpened, lid: false, wifi: true, flag: true), [.clearWifiFlag, .caffeinate])
    }

    func testOpenWithWifiOnAndNoFlagOnlyCaffeinates() {
        XCTAssertEqual(decide(.lidOpened, lid: false, wifi: true, flag: false), [.caffeinate])
    }

    func testLaunchWithLidOpenCaffeinates() {
        XCTAssertEqual(decide(.launch, lid: false), [.caffeinate])
    }

    func testEnabledWithLidOpenCaffeinates() {
        XCTAssertEqual(decide(.enabled, lid: false), [.caffeinate])
    }

    func testOpenSkipsCaffeinateWhenAlreadyIndefinite() {
        XCTAssertEqual(decide(.lidOpened, lid: false, caffeinated: true), [])
    }

    func testUnreadableLidDoesNothing() {
        for event in [BaristaEvent.lidClosed, .lidOpened, .launch, .enabled, .configurationChanged] {
            XCTAssertEqual(decide(event, lid: nil), [], "\(event)")
        }
    }

    func testClamshellMessageConstant() {
        // iokit_family_msg(sub_iokit_powermanagement, 0x100) as defined in IOMessage.h / IOPM.h.
        XCTAssertEqual(IOKitLidEventSource.clamshellStateChangeMessage, 0xE003_4100)
    }
}

// MARK: - Orchestration

@MainActor
final class BaristaModeTests: XCTestCase {
    /// Unique per test (XCTest makes one instance per test method), so parallel processes never share a plist.
    private let suite = "com.insomnia.tests.BaristaMode.\(UUID().uuidString)"
    private var config: InsomniaConfiguration!
    private var scheduler: CaffeinationScheduler!
    private var lid: FakeLid!
    private var events: FakeEvents!
    private var wifi: FakeWiFi!
    private var displays: FakeDisplays!
    private var sleeper: FakeSleeper!
    private var barista: BaristaMode!

    override func setUp() async throws {
        try await super.setUp()
        config = InsomniaConfiguration(defaults: freshSuite(suite))
        config.baristaMode = true
        scheduler = CaffeinationScheduler(powerManager: PowerAssertionManager(provider: MockPowerAssertionProvider()))
        lid = FakeLid(closed: false)
        events = FakeEvents()
        wifi = FakeWiFi(on: true)
        displays = FakeDisplays(external: false)
        sleeper = FakeSleeper()
        barista = BaristaMode(
            scheduler: scheduler, configuration: config, lid: lid, events: events,
            wifi: wifi, displays: displays, sleeper: sleeper
        )
    }

    override func tearDown() async throws {
        barista.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testLaunchWithLidOpenCaffeinates() {
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        XCTAssertEqual(events.startCount, 1)
    }

    func testCloseDecaffeinatesTurnsWifiOffFlagsAndSleeps() {
        barista.start()
        lid.closed = true
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(wifi.setCalls, [false])
        XCTAssertTrue(config.baristaTurnedWifiOff)
        XCTAssertEqual(sleeper.count, 1)
    }

    func testOpenRestoresWifiClearsFlagAndCaffeinates() {
        barista.start()
        lid.closed = true
        events.fire()
        lid.closed = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false, true])
        XCTAssertFalse(config.baristaTurnedWifiOff)
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testWifiAlreadyOffBeforeCloseIsNotRestoredOnOpen() {
        wifi.on = false
        barista.start()
        lid.closed = true
        events.fire()
        lid.closed = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [])
        XCTAssertFalse(wifi.on ?? true)
        XCTAssertEqual(sleeper.count, 1)
    }

    func testWifiTurnedOnManuallyWhileClosedClearsFlagOnOpen() {
        barista.start()
        lid.closed = true
        events.fire()
        wifi.on = true
        lid.closed = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false])
        XCTAssertFalse(config.baristaTurnedWifiOff)
    }

    func testDuplicateNotificationIsIgnored() {
        barista.start()
        lid.closed = true
        events.fire()
        events.fire()
        XCTAssertEqual(sleeper.count, 1)
        XCTAssertEqual(wifi.setCalls, [false])
    }

    func testStaleEventAgainstOpposingLidReadingIsIgnored() {
        barista.start()
        // The lid still reads open, so a closed event is stale.
        barista.handle(.lidClosed)
        XCTAssertEqual(sleeper.count, 0)
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testUnreadableLidDoesNothing() {
        lid.closed = nil
        barista.start()
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(sleeper.count, 0)
        XCTAssertEqual(wifi.setCalls, [])
    }

    func testBaristaOffDoesNothing() {
        config.baristaMode = false
        barista.start()
        lid.closed = true
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(sleeper.count, 0)
        XCTAssertEqual(wifi.setCalls, [])
    }

    func testExternalDisplayWithSettingOnDoesNothingOnClose() {
        barista.start()
        config.baristaStayAwakeWithExternalDisplay = true
        displays.external = true
        lid.closed = true
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        XCTAssertEqual(sleeper.count, 0)
        XCTAssertEqual(wifi.setCalls, [])
    }

    func testLaunchWithLidClosedDecaffeinatesTurnsWifiOffAndSleeps() {
        lid.closed = true
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(wifi.setCalls, [false])
        XCTAssertTrue(config.baristaTurnedWifiOff)
        XCTAssertEqual(sleeper.count, 1)
    }

    func testSleepSkippedWhenLidReopensBeforeSleep() {
        barista.start()
        // First read: closed (decision). Second read, right before sleeping: open again.
        lid.script = [true, false]
        barista.handle(.lidClosed)
        XCTAssertEqual(sleeper.count, 0)
        // The wake signal that follows sees the lid open and restores everything.
        lid.closed = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false, true])
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testFailedSleepIsRetriedOnNextSignal() {
        barista.start()
        sleeper.fail = true
        lid.closed = true
        events.fire()
        XCTAssertEqual(sleeper.count, 1)
        // Not recorded as handled, so the same closed lid is acted on again.
        sleeper.fail = false
        events.fire()
        XCTAssertEqual(sleeper.count, 2)
        // Now it is recorded, and a duplicate is ignored.
        events.fire()
        XCTAssertEqual(sleeper.count, 2)
    }

    func testEventAfterStopDoesNothing() {
        barista.start()
        let oldHandler = events.handler
        barista.stop()
        lid.closed = true
        oldHandler?()
        barista.handle(.lidClosed)
        XCTAssertEqual(sleeper.count, 0)
        XCTAssertEqual(wifi.setCalls, [])
    }

    func testOldSourceCallbackIgnoredAfterRestart() {
        barista.start()
        let oldHandler = events.handler
        barista.stop()
        barista.start()
        lid.closed = true
        oldHandler?()
        XCTAssertEqual(sleeper.count, 0)
        events.fire()
        XCTAssertEqual(sleeper.count, 1)
    }

    func testDisablingRestoresWifiBaristaTurnedOff() async {
        barista.start()
        lid.closed = true
        events.fire()
        XCTAssertTrue(config.baristaTurnedWifiOff)
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(wifi.setCalls, [false, true])
        XCTAssertFalse(config.baristaTurnedWifiOff)
    }

    func testDisablingClearsFlagWithoutTouchingWifiTheUserTurnedOn() async {
        config.baristaTurnedWifiOff = true
        wifi.on = true
        barista.start()
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(wifi.setCalls, [])
        XCTAssertFalse(config.baristaTurnedWifiOff)
    }

    func testDisablingKeepsFlagWhenWifiRestoreFails() async {
        config.baristaTurnedWifiOff = true
        wifi.on = false
        wifi.failSet = true
        barista.start()
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(config.baristaTurnedWifiOff)
    }

    func testDisablingKeepsFlagWhenWifiStateUnreadable() async {
        config.baristaTurnedWifiOff = true
        wifi.on = nil
        barista.start()
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(config.baristaTurnedWifiOff)
        XCTAssertEqual(wifi.setCalls, [])
    }

    func testDockedClosedLidKeepsCaffeinatedAndRestoresWifi() {
        config.baristaStayAwakeWithExternalDisplay = true
        displays.external = true
        config.baristaTurnedWifiOff = true
        wifi.on = false
        lid.closed = true
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        XCTAssertEqual(wifi.setCalls, [true])
        XCTAssertEqual(sleeper.count, 0)
    }

    /// Starts docked with the lid shut (caffeinated), the state both re-evaluation tests begin from.
    private func startDocked() {
        config.baristaStayAwakeWithExternalDisplay = true
        displays.external = true
        lid.closed = true
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testTurningSettingOffWhileDockedAppliesClosedPolicy() async {
        startDocked()
        config.baristaStayAwakeWithExternalDisplay = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(wifi.setCalls, [false])
        XCTAssertEqual(sleeper.count, 1)
    }

    func testRemovingMonitorWhileDockedAppliesClosedPolicy() {
        startDocked()
        displays.external = false
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        XCTAssertEqual(wifi.setCalls, [false])
        XCTAssertEqual(sleeper.count, 1)
    }

    func testSettingChangeWithLidOpenChangesNothing() async {
        barista.start()
        config.baristaStayAwakeWithExternalDisplay = true
        config.baristaStayAwakeWithExternalDisplay = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        XCTAssertEqual(wifi.setCalls, [])
        XCTAssertEqual(sleeper.count, 0)
    }

    func testReattachingMonitorWhileClosedAndSettingOnResumesCaffeination() {
        startDocked()
        displays.external = false
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        displays.external = true
        events.fire()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        XCTAssertEqual(wifi.setCalls, [false, true])
    }

    func testFailureInvalidatesDedupeSoEitherStateRetries() {
        barista.start()
        // Close with the sleep request failing: Wi-Fi goes off, decaffeinated, sleep throws.
        sleeper.fail = true
        lid.closed = true
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false])
        // Opening again must not be skipped as "same as last seen open".
        lid.closed = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false, true])
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testFailedWifiRestoreOnOpenIsRetriedOnNextSignal() {
        barista.start()
        lid.closed = true
        events.fire()
        wifi.failSet = true
        lid.closed = false
        events.fire()
        XCTAssertTrue(config.baristaTurnedWifiOff)
        wifi.failSet = false
        events.fire()
        XCTAssertEqual(wifi.setCalls, [false, true, true])
        XCTAssertFalse(config.baristaTurnedWifiOff)
    }

    func testFailedWifiOffOnCloseDoesNotRepeatSleep() {
        barista.start()
        wifi.failSet = true
        lid.closed = true
        events.fire()
        events.fire()
        XCTAssertEqual(sleeper.count, 1)
    }

    func testDisablingEndsBaristaSessionAndSchedulesTakeOver() async {
        scheduler.isScheduleSuspended = { [config] in config!.baristaMode }
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
    }

    func testDisablingLeavesManualSessionAlone() async throws {
        // Already indefinite when Barista starts, so Barista didn't caffeinate and doesn't own it.
        try scheduler.powerManager.caffeinate()
        barista.start()
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testDisablingLetsActiveScheduleStartCaffeination() async {
        scheduler.isScheduleSuspended = { [config] in config!.baristaMode }
        // An all-day, all-weekday rule: window from an hour ago to an hour ahead of now.
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: Date())
        let minute = calendar.component(.minute, from: Date())
        scheduler.addScheduleRule(ScheduleRule(
            weekdays: Set(Weekday.allCases),
            startTime: DateComponents(hour: (hour + 23) % 24, minute: minute),
            endTime: DateComponents(hour: (hour + 1) % 24, minute: minute)
        ))
        barista.start()
        config.baristaMode = false
        await Task.yield()
        await Task.yield()
        // Barista's session ended, then the schedule immediately took over.
        XCTAssertTrue(scheduler.powerManager.state.isActive)
    }

    func testOpenReplacesTimedSessionWithIndefinite() throws {
        try scheduler.startTimed(.fifteenMinutes)
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testOpenReplacesWhileAppSessionWithIndefinite() throws {
        try scheduler.startWhileAppRunning(bundleIdentifier: "com.example.app", appName: "Example")
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testEnablingWithLidOpenCaffeinatesViaHook() async {
        config.baristaMode = false
        barista.start()
        XCTAssertEqual(scheduler.powerManager.state, .decaffeinated)
        config.baristaMode = true
        // The hook hops onto the main actor with a Task; yield so it runs.
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(scheduler.powerManager.state, .caffeinatedIndefinitely)
    }

    func testStopStopsEventsAndDropsHooks() {
        barista.start()
        barista.stop()
        XCTAssertEqual(events.stopCount, 1)
        XCTAssertNil(config.onBaristaEnabled)
        XCTAssertNil(config.onBaristaDisabled)
        XCTAssertNil(config.onBaristaExternalDisplaySettingChanged)
    }
}

// MARK: - Wake Re-checks

@MainActor
final class LidEventSourceWakeTests: XCTestCase {
    func testWakeSignalsNowAndAfterEachDelay() async throws {
        let source = IOKitLidEventSource(wakeRecheckDelays: [0.05, 0.1])
        var count = 0
        source.start { count += 1 }
        defer { source.stop() }
        source.wakeReceived()
        XCTAssertEqual(count, 1)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(count, 3)
    }

    func testScreenParameterChangeSignalsHandlerUntilStopped() async throws {
        let source = IOKitLidEventSource(wakeRecheckDelays: [])
        var count = 0
        source.start { count += 1 }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(count, 1)
        source.stop()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(count, 1)
    }

    func testStopCancelsPendingRechecks() async throws {
        let source = IOKitLidEventSource(wakeRecheckDelays: [0.05])
        var count = 0
        source.start { count += 1 }
        source.wakeReceived()
        source.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(count, 1)
    }
}

// MARK: - Configuration

final class BaristaConfigurationTests: XCTestCase {
    /// Unique per test (XCTest makes one instance per test method), so parallel processes never share a plist.
    private let suite = "com.insomnia.tests.BaristaConfig.\(UUID().uuidString)"

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testDefaultsAreOff() {
        let config = InsomniaConfiguration(defaults: freshSuite(suite))
        XCTAssertFalse(config.baristaMode)
        XCTAssertFalse(config.baristaStayAwakeWithExternalDisplay)
        XCTAssertFalse(config.baristaTurnedWifiOff)
    }

    func testValuesPersistAcrossInstances() {
        let defaults = freshSuite(suite)
        let first = InsomniaConfiguration(defaults: defaults)
        first.baristaMode = true
        first.baristaStayAwakeWithExternalDisplay = true
        first.baristaTurnedWifiOff = true
        let second = InsomniaConfiguration(defaults: defaults)
        XCTAssertTrue(second.baristaMode)
        XCTAssertTrue(second.baristaStayAwakeWithExternalDisplay)
        XCTAssertTrue(second.baristaTurnedWifiOff)
    }

    func testExternalDisplaySettingHookFiresOnlyOnChange() {
        let config = InsomniaConfiguration(defaults: freshSuite(suite))
        var fired = 0
        config.onBaristaExternalDisplaySettingChanged = { fired += 1 }
        config.baristaStayAwakeWithExternalDisplay = true
        config.baristaStayAwakeWithExternalDisplay = true
        config.baristaStayAwakeWithExternalDisplay = false
        XCTAssertEqual(fired, 2)
    }

    func testEnableAndDisableHooksFireOnlyOnFlips() {
        let config = InsomniaConfiguration(defaults: freshSuite(suite))
        var enabled = 0
        var disabled = 0
        config.onBaristaEnabled = { enabled += 1 }
        config.onBaristaDisabled = { disabled += 1 }
        config.baristaMode = true
        config.baristaMode = true
        XCTAssertEqual(enabled, 1)
        XCTAssertEqual(disabled, 0)
        config.baristaMode = false
        config.baristaMode = false
        XCTAssertEqual(enabled, 1)
        XCTAssertEqual(disabled, 1)
    }
}
