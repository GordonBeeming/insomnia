// IPCBaristaTests.swift — InsomniaIntegrationTests
//
// Tests how IPCServer.handle() treats Barista mode: every command that would
// change caffeination is refused while Barista is on, read-only commands keep
// working, the Barista commands read and set the injected state, and a server
// built without the hook reports that Barista needs the app.

import XCTest
@testable import InsomniaCore

/// Tests for the Barista lock and Barista commands in the IPC server.
final class IPCBaristaTests: XCTestCase {
    /// Mock provider so no real IOKit assertion is created.
    var powerManager: PowerAssertionManager!
    /// Scheduler the server dispatches to.
    var scheduler: CaffeinationScheduler!
    /// Stand-in for the app's Barista state, mutated by the hook.
    var baristaOn = false
    /// External-display setting reported by the hook.
    var stayAwake = false
    /// Number of times the hook was asked to change the state.
    var setCalls = 0
    /// Server wired to the hook above.
    var server: IPCServer!

    override func setUp() {
        super.setUp()
        powerManager = PowerAssertionManager(provider: IPCMockProvider())
        scheduler = CaffeinationScheduler(powerManager: powerManager)
        baristaOn = false
        stayAwake = false
        setCalls = 0
        let control = BaristaControl(
            read: { [unowned self] in (self.baristaOn, self.stayAwake) },
            setEnabled: { [unowned self] enabled in
                self.setCalls += 1
                self.baristaOn = enabled
            }
        )
        server = IPCServer(scheduler: scheduler, socketPath: "/tmp/unused.sock", barista: control)
    }

    override func tearDown() {
        server = nil
        scheduler = nil
        powerManager = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// Every command the lock must refuse, with a fixed rule so remove has a target.
    private func blockedCommands() -> [IPCCommand] {
        var start = DateComponents()
        start.hour = 9
        start.minute = 0
        var end = DateComponents()
        end.hour = 17
        end.minute = 0
        let rule = ScheduleRule(weekdays: [.monday], startTime: start, endTime: end)
        return [
            .caffeinate,
            .decaffeinate,
            .toggle,
            .caffeinateFor(seconds: 60),
            .caffeinateUntil(date: Date().addingTimeInterval(3600)),
            .caffeinateWhile(bundleIdentifier: "com.apple.finder"),
            .addSchedule(rule),
            .removeSchedule(id: rule.id),
        ]
    }

    // MARK: - Lock

    /// Each caffeination-changing command errors with the Barista message and changes nothing.
    func testBlockedCommandsRefusedWhileBaristaOn() {
        baristaOn = true
        for command in blockedCommands() {
            XCTAssertEqual(
                server.handle(command),
                .error(message: IPCServer.baristaLockedMessage),
                "\(command) should be refused"
            )
        }
        XCTAssertFalse(powerManager.state.isActive)
        XCTAssertTrue(scheduler.scheduleRules.isEmpty)
    }

    /// The exact wording the CLI shows is part of the contract.
    func testLockedMessageText() {
        XCTAssertEqual(
            IPCServer.baristaLockedMessage,
            "Barista mode is on, so the lid controls caffeination. Run `insomnia barista off` first."
        )
    }

    /// With Barista off, none of the same commands is refused for that reason.
    func testBlockedCommandsAllowedWhileBaristaOff() {
        baristaOn = false
        for command in blockedCommands() {
            let response = server.handle(command)
            if case .error(let message) = response {
                XCTAssertNotEqual(message, IPCServer.baristaLockedMessage, "\(command) was locked while Barista was off")
            }
        }
    }

    /// A plain caffeinate really goes through once Barista is off.
    func testCaffeinateWorksWhenBaristaOff() {
        XCTAssertEqual(server.handle(.caffeinate), .success(message: "Caffeinated indefinitely"))
        XCTAssertTrue(powerManager.state.isActive)
    }

    /// status and listSchedules stay available while Barista is on.
    func testReadOnlyCommandsWorkWhileBaristaOn() {
        baristaOn = true
        if case .status = server.handle(.status) {} else { XCTFail("status should work") }
        if case .scheduleList = server.handle(.listSchedules) {} else { XCTFail("listSchedules should work") }
    }

    // MARK: - Barista Commands

    /// baristaStatus reports both flags.
    func testBaristaStatusReportsState() {
        baristaOn = true
        stayAwake = true
        XCTAssertEqual(server.handle(.baristaStatus), .barista(enabled: true, stayAwakeWithExternalDisplay: true))
    }

    /// setBarista changes the state and works regardless of the lock.
    func testSetBaristaOnAndOff() {
        XCTAssertEqual(
            server.handle(.setBarista(enabled: true)),
            .barista(enabled: true, stayAwakeWithExternalDisplay: false)
        )
        XCTAssertTrue(baristaOn)
        // Turning it off must work while it is on, or the lock could never be lifted
        XCTAssertEqual(
            server.handle(.setBarista(enabled: false)),
            .barista(enabled: false, stayAwakeWithExternalDisplay: false)
        )
        XCTAssertFalse(baristaOn)
        XCTAssertEqual(setCalls, 2)
    }

    /// Setting the value it already has succeeds without touching the state.
    func testSetBaristaSameValueIsNoOp() {
        baristaOn = true
        XCTAssertEqual(
            server.handle(.setBarista(enabled: true)),
            .barista(enabled: true, stayAwakeWithExternalDisplay: false)
        )
        XCTAssertEqual(setCalls, 0)
    }

    // MARK: - Missing Hook

    /// Without the hook, Barista commands error and nothing is locked.
    func testMissingHookReportsNeedsApp() {
        let bare = IPCServer(scheduler: scheduler, socketPath: "/tmp/unused.sock")
        let expected = IPCResponse.error(message: "Barista mode needs Insomnia.app")
        XCTAssertEqual(bare.handle(.baristaStatus), expected)
        XCTAssertEqual(bare.handle(.setBarista(enabled: true)), expected)
        // No hook means no Barista, so manual commands still work
        XCTAssertEqual(bare.handle(.caffeinate), .success(message: "Caffeinated indefinitely"))
    }
}
