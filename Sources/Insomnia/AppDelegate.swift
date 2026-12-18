// AppDelegate.swift — Insomnia GUI
//
// NSApplicationDelegate managing the application lifecycle. Owns the shared
// CaffeinationScheduler and IPCServer. Starts the IPC server on launch
// and cleans up all resources on termination.

import AppKit
import InsomniaCore

/// Application delegate that manages the Insomnia app lifecycle.
///
/// Responsibilities:
/// - Creates and owns the shared ``CaffeinationScheduler`` used by both
///   the GUI and the IPC server
/// - Starts the ``IPCServer`` on launch so the CLI can communicate
/// - Runs the ``SleepEnforcer`` that ends other apps' caffeinate while decaffeinated
/// - Runs the ``LockedDisplayPolicy`` that lets a locked, caffeinated Mac turn its display off
/// - Starts the ``UpdateChecker`` for periodic GitHub release checks
/// - Releases all power assertions and stops the IPC server on termination
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: - Shared State

    /// The caffeination scheduler shared across the entire application.
    /// Created once on delegate init and referenced by InsomniaApp via the adaptor.
    let scheduler = CaffeinationScheduler()

    /// The user configuration shared across the application.
    let configuration = InsomniaConfiguration()

    /// Enforces "only Insomnia keeps my Mac awake" while decaffeinated.
    lazy var sleepEnforcer = SleepEnforcer(powerManager: scheduler.powerManager, configuration: configuration)

    /// Swaps to a system-sleep-only assertion while locked so macOS can sleep the display.
    lazy var lockedDisplayPolicy = LockedDisplayPolicy(powerManager: scheduler.powerManager, configuration: configuration)

    /// Lid-driven caffeination and Wi-Fi. Owns the Barista enable/disable hooks on the configuration.
    lazy var baristaMode = BaristaMode(scheduler: scheduler, configuration: configuration)

    /// The update checker that periodically queries GitHub for new releases.
    let updateChecker = UpdateChecker()

    // MARK: - Owned Controllers

    /// The IPC server that receives commands from the CLI.
    /// Initialized lazily when the app finishes launching.
    private var ipcServer: IPCServer?

    // MARK: - NSApplicationDelegate

    /// Called when the application finishes launching.
    ///
    /// Starts the IPC server so the CLI can send commands to this GUI instance.
    /// The server binds to the default Unix domain socket path.
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create and start the IPC server backed by our scheduler
        let server = IPCServer(scheduler: scheduler, barista: makeBaristaControl())
        do {
            try server.start()
            ipcServer = server
        } catch {
            // Log the error — the app still works without IPC
            print("Failed to start IPC server: \(error.localizedDescription)")
        }

        // Set the app icon from Resources/AppIcon.icns if available
        // This replaces the generic "exec" terminal icon when running via `swift run`
        loadAppIcon()

        // Ensure the app runs as a menu bar-only app (no dock icon)
        NSApp.setActivationPolicy(.accessory)

        // Sweep right after every way of decaffeinating, then every 30 s
        scheduler.powerManager.onDecaffeinated = { [weak self] in
            // decaffeinate() can come from the IPC thread; the enforcer lives on the main actor
            Task { @MainActor in
                self?.sleepEnforcer.enforceNow()
                // Ends the lock-screen sweep timers when caffeination ends while locked
                self?.lockedDisplayPolicy.refresh()
            }
        }
        configuration.onEnforcementEnabled = { [weak self] in
            Task { @MainActor in self?.sleepEnforcer.enforceNow() }
        }
        // Schedules must not start or end caffeination while the lid owns it
        scheduler.isScheduleSuspended = { [configuration] in configuration.baristaMode }
        sleepEnforcer.start()
        lockedDisplayPolicy.start()
        // After the enforcer so a launch with the lid closed sleeps through the same sweep path
        baristaMode.start()

        // Start periodic update checks (hourly, with an initial check on launch)
        updateChecker.startPeriodicChecks()
    }

    /// Called when the application is about to terminate.
    ///
    /// Releases all active power assertions and stops the IPC server
    /// to ensure clean shutdown and socket cleanup.
    func applicationWillTerminate(_ notification: Notification) {
        // Stop enforcing first so quitting doesn't kill other apps' caffeinate
        scheduler.powerManager.onDecaffeinated = nil
        configuration.onEnforcementEnabled = nil
        sleepEnforcer.stop()
        lockedDisplayPolicy.stop()
        // Stop the lid observer before cancelAll so quitting isn't treated as a lid event
        baristaMode.stop()

        // Release all power assertions and stop watches
        do {
            try scheduler.cancelAll()
        } catch {
            print("Failed to cancel caffeination on quit: \(error.localizedDescription)")
        }

        // Stop periodic update checks
        updateChecker.stopPeriodicChecks()

        // Stop the IPC server and remove the socket file
        ipcServer?.stop()
        ipcServer = nil
    }

    // MARK: - Private Helpers

    /// Builds the hook the IPC server uses to read and set Barista mode.
    ///
    /// The configuration lives on the main actor. The server's dispatch sources run on the
    /// main queue, so the normal path runs inline (a `sync` hop from the main thread would
    /// deadlock). From any other thread, `DispatchQueue.main.sync` is safe because nothing
    /// on the main thread ever waits on that thread.
    private func makeBaristaControl() -> BaristaControl {
        BaristaControl(
            read: { [configuration] in
                Self.onMain {
                    (configuration.baristaMode, configuration.baristaStayAwakeWithExternalDisplay)
                }
            },
            setEnabled: { [configuration] enabled in
                Self.onMain { configuration.baristaMode = enabled }
            }
        )
    }

    /// Runs `work` on the main actor, inline when already on the main thread.
    private nonisolated static func onMain<T: Sendable>(_ work: @MainActor @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(work)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }

    /// Loads AppIcon.icns and sets it as the application icon.
    private func loadAppIcon() {
        // Try loading from the app bundle first (release builds)
        if let bundleIcon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = bundleIcon
            return
        }
        // Try from current working directory (most reliable for `swift run`)
        let cwdPath = FileManager.default.currentDirectoryPath + "/Resources/AppIcon.icns"
        if let icon = NSImage(contentsOfFile: cwdPath) {
            NSApp.applicationIconImage = icon
            return
        }
        // Fall back to searching upward from the executable's real path
        let execPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var searchDir = execPath.deletingLastPathComponent()
        for _ in 0..<6 {
            let iconPath = searchDir.appendingPathComponent("Resources/AppIcon.icns").path
            if let icon = NSImage(contentsOfFile: iconPath) {
                NSApp.applicationIconImage = icon
                return
            }
            searchDir = searchDir.deletingLastPathComponent()
        }
    }
}
