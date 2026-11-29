// LockedDisplayPolicyTests.swift — InsomniaCoreTests
//
// Covers the pure decision table, the policy's lock/unlock/setting/caffeinate
// flows against a mock assertion provider, the manager's switchAssertionType
// and onCaffeinated hook, and the setting's default/persistence.

import XCTest
@testable import InsomniaCore

private let display = PowerAssertionType.preventUserIdleDisplaySleep
private let system = PowerAssertionType.preventUserIdleSystemSleep

/// Fixed delay reading.
final class MockDelayReader: ScreenSaverDelayReading {
    var delay: TimeInterval? = 300
    func delaySeconds() -> TimeInterval? { delay }
}

/// Counts display-sleep requests; never touches IOKit.
final class MockDisplaySleeper: DisplaySleeping {
    var count = 0
    var error: Error?
    func sleepDisplay() throws {
        if let error { throw error }
        count += 1
    }
}

private func ident(_ pid: Int32) -> ProcessIdentity {
    ProcessIdentity(pid: pid, startSeconds: 1, startMicroseconds: 2)
}

private func held(_ pid: Int32, _ process: String, _ type: String, app: String? = nil) -> ForeignAssertion {
    ForeignAssertion(pid: pid, processName: process, owningAppName: app ?? process, type: type, name: "test")
}

private let displayType = "PreventUserIdleDisplaySleep"
private let systemType = "PreventUserIdleSystemSleep"

/// Fixed suite names: one stable plist per test class (see SleepEnforcerTests for why).
let lockedPolicySuiteName = "com.insomnia.tests.LockedDisplayPolicy"
let lockedPolicySettingSuiteName = "com.insomnia.tests.LetDisplaySleepSetting"

// MARK: - Decision Table

final class LockedDisplayPolicyDecisionTests: XCTestCase {
    private func desired(locked: Bool, caffeinated: Bool = true, setting: Bool = true) -> PowerAssertionType? {
        LockedDisplayPolicy.desiredType(isLocked: locked, isCaffeinated: caffeinated, settingEnabled: setting, preferred: display)
    }

    func testLockedCaffeinatedSettingOnUsesSystemOnly() { XCTAssertEqual(desired(locked: true), system) }
    func testUnlockedUsesPreferred() { XCTAssertEqual(desired(locked: false), display) }
    func testLockedSettingOffUsesPreferred() { XCTAssertEqual(desired(locked: true, setting: false), display) }
    func testDecaffeinatedWantsNothing() {
        XCTAssertNil(desired(locked: true, caffeinated: false))
        XCTAssertNil(desired(locked: false, caffeinated: false))
    }
}

// MARK: - Sweep Decisions

final class LockedDisplaySweepDecisionTests: XCTestCase {
    func testDisplayHoldingCaffeinateIsTerminated() {
        let targets = LockedDisplayPolicy.caffeinateToTerminate(
            relaxing: true, holders: [held(11, "caffeinate", displayType)], caffeinate: [ident(11)]
        )
        XCTAssertEqual(targets, [ident(11)])
    }

    func testLegacyDisplayTypeCounts() {
        let targets = LockedDisplayPolicy.caffeinateToTerminate(
            relaxing: true, holders: [held(11, "caffeinate", "NoDisplaySleepAssertion")], caffeinate: [ident(11)]
        )
        XCTAssertEqual(targets, [ident(11)])
    }

    func testIdleOnlyCaffeinateIsNotTerminated() {
        let targets = LockedDisplayPolicy.caffeinateToTerminate(
            relaxing: true, holders: [held(11, "caffeinate", systemType)], caffeinate: [ident(11)]
        )
        XCTAssertEqual(targets, [])
    }

    func testAppDisplayHolderIsNotATerminationTarget() {
        let targets = LockedDisplayPolicy.caffeinateToTerminate(
            relaxing: true, holders: [held(50, "Safari", displayType)], caffeinate: [ident(11)]
        )
        XCTAssertEqual(targets, [])
    }

    func testNothingTerminatedWhenNotRelaxing() {
        let targets = LockedDisplayPolicy.caffeinateToTerminate(
            relaxing: false, holders: [held(11, "caffeinate", displayType)], caffeinate: [ident(11)]
        )
        XCTAssertEqual(targets, [])
    }

    private func sleeps(
        relaxing: Bool = true, delay: TimeInterval? = 300, since: TimeInterval = 301,
        holders: [ForeignAssertion] = [held(50, "Safari", displayType)], done: Bool = false
    ) -> Bool {
        LockedDisplayPolicy.shouldSleepDisplay(
            relaxing: relaxing, delaySeconds: delay, secondsSinceLock: since, displayHolders: holders, alreadyDone: done
        )
    }

    func testAppHolderSleepsDisplayAfterDelay() { XCTAssertTrue(sleeps()) }
    func testBeforeDelayDoesNotSleep() { XCTAssertFalse(sleeps(since: 299)) }
    func testNoHoldersMeansNoAction() { XCTAssertFalse(sleeps(holders: [])) }
    func testNotRelaxingMeansNoAction() { XCTAssertFalse(sleeps(relaxing: false)) }
    func testZeroDelayMeansNever() { XCTAssertFalse(sleeps(delay: 0)) }
    func testMissingDelayMeansNever() { XCTAssertFalse(sleeps(delay: nil)) }
    func testOncePerLock() { XCTAssertFalse(sleeps(done: true)) }
}

// MARK: - Policy Flow

@MainActor
final class LockedDisplayPolicyFlowTests: XCTestCase {
    private var provider: MockPowerAssertionProvider!
    private var power: PowerAssertionManager!
    private var config: InsomniaConfiguration!
    private var policy: LockedDisplayPolicy!
    private var processes: MockProcessController!
    private var reader: MockReader!
    private var delayReader: MockDelayReader!
    private var sleeper: MockDisplaySleeper!
    private var clock: MockClock!

    override func setUp() {
        super.setUp()
        config = InsomniaConfiguration(defaults: freshSuite(lockedPolicySuiteName))
        provider = MockPowerAssertionProvider()
        power = PowerAssertionManager(provider: provider)
        processes = MockProcessController()
        reader = MockReader()
        delayReader = MockDelayReader()
        sleeper = MockDisplaySleeper()
        clock = MockClock()
        let clock = clock!
        policy = LockedDisplayPolicy(
            powerManager: power, configuration: config, notificationCenter: NotificationCenter(),
            processes: processes, reader: reader, delayReader: delayReader, displaySleeper: sleeper,
            monotonicNow: { clock.seconds }
        )
        policy.start()
    }

    override func tearDown() {
        policy.stop()
        UserDefaults.standard.removePersistentDomain(forName: lockedPolicySuiteName)
        super.tearDown()
    }

    /// Lets the main-actor tasks queued by the hooks run.
    private func settle() async {
        for _ in 0..<3 { await Task.yield() }
    }

    func testLockThenUnlockRoundTrip() throws {
        try power.caffeinate()
        policy.setLocked(true)
        XCTAssertEqual(power.currentAssertionType, system)
        XCTAssertTrue(power.state.isActive)
        policy.setLocked(false)
        XCTAssertEqual(power.currentAssertionType, display)
        XCTAssertEqual(provider.activeAssertions.count, 1)
    }

    func testSettingOffWhileLockedSwitchesBack() async throws {
        try power.caffeinate()
        policy.setLocked(true)
        config.letDisplaySleepWhenLocked = false
        await settle()
        XCTAssertEqual(power.currentAssertionType, display)
        config.letDisplaySleepWhenLocked = true
        await settle()
        XCTAssertEqual(power.currentAssertionType, system)
    }

    func testCaffeinatingWhileLockedGetsSystemOnly() async throws {
        policy.setLocked(true)
        try power.caffeinate()
        await settle()
        XCTAssertEqual(power.currentAssertionType, system)
    }

    func testCaffeinatingTimedWhileLockedKeepsItsTimedState() async throws {
        policy.setLocked(true)
        let end = Date().addingTimeInterval(600)
        try power.caffeinate(until: end)
        await settle()
        XCTAssertEqual(power.currentAssertionType, system)
        XCTAssertEqual(power.state, .caffeinatedUntil(end))
    }

    func testDecaffeinatingWhileLockedNeedsNothing() throws {
        try power.caffeinate()
        policy.setLocked(true)
        try power.decaffeinate()
        XCTAssertEqual(power.state, .decaffeinated)
        XCTAssertNil(power.currentAssertionType)
        XCTAssertTrue(provider.activeAssertions.isEmpty)
        policy.setLocked(false)
        XCTAssertNil(power.currentAssertionType)
    }

    func testLockWhileDecaffeinatedDoesNothing() {
        policy.setLocked(true)
        XCTAssertEqual(provider.createCallCount, 0)
    }

    // MARK: Sweep flow

    func testLockTerminatesDisplayCaffeinateImmediately() throws {
        processes.pids = [ident(11), ident(12)]
        reader.assertions = [held(11, "caffeinate", displayType), held(12, "caffeinate", systemType)]
        try power.caffeinate()
        policy.setLocked(true)
        XCTAssertEqual(processes.terminated, [11])
    }

    func testAppHolderSleepsDisplayOnceAfterDelay() throws {
        reader.assertions = [held(50, "Safari", displayType)]
        try power.caffeinate()
        policy.setLocked(true)
        clock.seconds += 100
        policy.tick()
        XCTAssertEqual(sleeper.count, 0)
        clock.seconds += 201
        policy.tick()
        policy.tick()
        XCTAssertEqual(sleeper.count, 1)
        // A new lock earns a new display sleep.
        policy.setLocked(false)
        policy.setLocked(true)
        clock.seconds += 301
        policy.tick()
        XCTAssertEqual(sleeper.count, 2)
    }

    func testFailedDisplaySleepIsRetried() throws {
        reader.assertions = [held(50, "Safari", displayType)]
        try power.caffeinate()
        policy.setLocked(true)
        clock.seconds += 301
        sleeper.error = DisplaySleepError.timedOut
        policy.tick()
        sleeper.error = nil
        policy.tick()
        XCTAssertEqual(sleeper.count, 1)
    }

    func testZeroDelayNeverSleepsDisplay() throws {
        delayReader.delay = 0
        reader.assertions = [held(50, "Safari", displayType)]
        try power.caffeinate()
        policy.setLocked(true)
        clock.seconds += 10_000
        policy.tick()
        XCTAssertEqual(sleeper.count, 0)
    }

    func testUnlockCancelsSweep() throws {
        reader.assertions = [held(50, "Safari", displayType)]
        try power.caffeinate()
        policy.setLocked(true)
        XCTAssertTrue(policy.isSweeping)
        policy.setLocked(false)
        XCTAssertFalse(policy.isSweeping)
        clock.seconds += 10_000
        policy.tick()
        XCTAssertEqual(sleeper.count, 0)
    }

    func testSettingOffWhileLockedStopsSweep() async throws {
        try power.caffeinate()
        policy.setLocked(true)
        config.letDisplaySleepWhenLocked = false
        await settle()
        XCTAssertFalse(policy.isSweeping)
    }

    func testDecaffeinatedLockDoesNotSweep() {
        reader.assertions = [held(11, "caffeinate", displayType)]
        processes.pids = [ident(11)]
        policy.setLocked(true)
        XCTAssertFalse(policy.isSweeping)
        XCTAssertTrue(processes.terminated.isEmpty)
    }

    func testSettingOffNeverSwitchesOnLock() throws {
        config.letDisplaySleepWhenLocked = false
        try power.caffeinate()
        policy.setLocked(true)
        XCTAssertEqual(power.currentAssertionType, display)
        XCTAssertEqual(provider.createCallCount, 1)
    }
}

// MARK: - Manager

final class SwitchAssertionTypeTests: XCTestCase {
    private var provider: MockPowerAssertionProvider!
    private var power: PowerAssertionManager!

    override func setUp() {
        super.setUp()
        provider = MockPowerAssertionProvider()
        power = PowerAssertionManager(provider: provider)
    }

    func testSwitchCreatesNewBeforeReleasingOld() throws {
        try power.caffeinate()
        let old = try XCTUnwrap(provider.activeAssertions.first)
        try power.switchAssertionType(to: system)
        XCTAssertEqual(provider.lastAssertionType, system.iokitAssertionType)
        XCTAssertEqual(power.currentAssertionType, system)
        XCTAssertEqual(provider.activeAssertions.count, 1)
        XCTAssertFalse(provider.activeAssertions.contains(old))
        XCTAssertEqual(provider.createCallCount, 2)
        XCTAssertEqual(provider.releaseCallCount, 1)
    }

    func testNoOpWhenDecaffeinated() throws {
        try power.switchAssertionType(to: system)
        XCTAssertEqual(provider.createCallCount, 0)
        XCTAssertEqual(power.state, .decaffeinated)
    }

    func testNoOpWhenAlreadyThatType() throws {
        try power.caffeinate()
        try power.switchAssertionType(to: display)
        XCTAssertEqual(provider.createCallCount, 1)
        XCTAssertEqual(provider.releaseCallCount, 0)
    }

    func testStateAndExpiryTimerSurvive() throws {
        let end = Date().addingTimeInterval(0.4)
        try power.caffeinate(until: end)
        try power.switchAssertionType(to: system)
        XCTAssertEqual(power.state, .caffeinatedUntil(end))
        // The expiry timer must still fire and release the swapped-in assertion.
        let expired = expectation(description: "expired")
        Task { @MainActor in
            while self.power.state.isActive { try? await Task.sleep(nanoseconds: 50_000_000) }
            expired.fulfill()
        }
        wait(for: [expired], timeout: 3)
        XCTAssertTrue(provider.activeAssertions.isEmpty)
    }

    func testDoesNotFireOnDecaffeinated() throws {
        var decaffeinated = 0
        power.onDecaffeinated = { decaffeinated += 1 }
        try power.caffeinate()
        try power.switchAssertionType(to: system)
        XCTAssertEqual(decaffeinated, 0)
    }

    func testCreateFailureKeepsOldAssertion() throws {
        try power.caffeinate()
        provider.shouldFailCreate = true
        XCTAssertThrowsError(try power.switchAssertionType(to: system))
        XCTAssertEqual(power.currentAssertionType, display)
        XCTAssertEqual(provider.activeAssertions.count, 1)
    }

    func testOnCaffeinatedFiresOnEveryCaffeinatePath() throws {
        var fired = 0
        power.onCaffeinated = { fired += 1 }
        try power.caffeinate()
        try power.caffeinate(for: 60)
        try power.caffeinate(until: Date().addingTimeInterval(60))
        try power.caffeinateWhileRunning(bundleIdentifier: "x.y", appName: "XY")
        XCTAssertEqual(fired, 4)
        try power.switchAssertionType(to: system)
        XCTAssertEqual(fired, 4)
        try power.decaffeinate()
    }

    func testOnCaffeinatedSkippedWhenDateAlreadyPast() throws {
        var fired = 0
        power.onCaffeinated = { fired += 1 }
        try power.caffeinate(until: Date().addingTimeInterval(-5))
        XCTAssertEqual(fired, 0)
        XCTAssertFalse(power.state.isActive)
    }
}

// MARK: - Setting

final class LetDisplaySleepSettingTests: XCTestCase {
    func testDefaultsToTrueWhenKeyMissing() {
        let defaults = freshSuite(lockedPolicySettingSuiteName)
        defer { UserDefaults.standard.removePersistentDomain(forName: lockedPolicySettingSuiteName) }
        XCTAssertTrue(InsomniaConfiguration(defaults: defaults).letDisplaySleepWhenLocked)
    }

    func testPersistsFalse() {
        let defaults = freshSuite(lockedPolicySettingSuiteName)
        defer { UserDefaults.standard.removePersistentDomain(forName: lockedPolicySettingSuiteName) }
        InsomniaConfiguration(defaults: defaults).letDisplaySleepWhenLocked = false
        XCTAssertFalse(InsomniaConfiguration(defaults: defaults).letDisplaySleepWhenLocked)
    }
}
