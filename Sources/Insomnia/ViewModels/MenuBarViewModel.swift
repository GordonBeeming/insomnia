// MenuBarViewModel.swift — Insomnia GUI
//
// Drives the menu bar UI by exposing reactive properties derived from the
// CaffeinationScheduler and InsomniaConfiguration. All caffeination actions
// flow through this view model so the views remain stateless and declarative.

import Foundation
import AppKit
import SwiftUI
import InsomniaCore

/// View model that powers the menu bar dropdown and status display.
///
/// Owns or references the shared ``CaffeinationScheduler`` and
/// ``InsomniaConfiguration``, exposing computed properties and action
/// methods that SwiftUI views bind to. Uses `@Observable` for automatic
/// view invalidation when state changes.
@Observable
final class MenuBarViewModel {
    // MARK: - Dependencies

    /// The scheduler that orchestrates all caffeination modes.
    /// Shared with the ``AppDelegate`` so IPC and GUI use the same instance.
    let scheduler: CaffeinationScheduler

    /// User preferences loaded from UserDefaults.
    let configuration: InsomniaConfiguration

    /// The sleep enforcer, used to read other apps' assertions for the menu.
    let enforcer: SleepEnforcer?

    /// Other processes' assertions, refreshed when the menu opens (not polled).
    private(set) var foreignHolders: [ForeignAssertion] = []

    // MARK: - Initialization

    /// Creates a menu bar view model with the given scheduler and configuration.
    ///
    /// - Parameters:
    ///   - scheduler: The caffeination scheduler to use for all actions.
    ///   - configuration: The configuration providing user preferences.
    ///   - enforcer: The sleep enforcer whose assertion reader feeds the menu. Optional for previews.
    init(
        scheduler: CaffeinationScheduler = CaffeinationScheduler(),
        configuration: InsomniaConfiguration = InsomniaConfiguration(),
        enforcer: SleepEnforcer? = nil
    ) {
        self.scheduler = scheduler
        self.configuration = configuration
        self.enforcer = enforcer
    }

    /// Re-reads other processes' assertions. Called when the menu opens.
    @MainActor
    func refreshForeignHolders() {
        foreignHolders = enforcer?.currentForeignHolders() ?? []
    }

    /// Menu rows for the "Also keeping your Mac awake" section; empty hides the section.
    var foreignHolderCount: Int {
        ForeignHolderSummary.groupCount(for: foreignHolders)
    }

    /// Menu rows for the "Also keeping your Mac awake" submenu; empty hides it.
    var foreignHolderRows: [String] {
        ForeignHolderSummary.rows(for: foreignHolders)
    }

    // MARK: - Computed Properties

    /// The current power state from the scheduler's power manager.
    var currentState: PowerState {
        // Delegate to the power manager for the authoritative state
        scheduler.powerManager.state
    }

    /// Whether caffeination is currently active in any mode.
    var isActive: Bool {
        // Convenience wrapper around the power state
        currentState.isActive
    }

    /// Whether Barista mode is on. Reads the observable configuration, so views re-render when it flips.
    var isBaristaActive: Bool {
        configuration.baristaMode
    }

    /// Soft pastel sage used for the menu bar icon while Barista is on.
    /// Lighter than `.systemGreen` so it doesn't shout against the menu bar.
    static let baristaGreen = NSColor(srgbRed: 0.56, green: 0.82, blue: 0.62, alpha: 1)

    /// The menu bar icon as a coloured, non-template image while Barista is on; nil otherwise.
    ///
    /// `MenuBarExtra` renders `Image(systemName:)` as a template and ignores tint, so the
    /// colour has to be baked into an `NSImage`. Nil also covers a failed symbol lookup, and
    /// the caller then falls back to the plain template symbol.
    var baristaMenuBarImage: NSImage? {
        guard isBaristaActive else { return nil }
        let colours = NSImage.SymbolConfiguration(paletteColors: [Self.baristaGreen])
        guard let image = NSImage(systemSymbolName: menuBarImage, accessibilityDescription: "Insomnia, Barista mode")?
            .withSymbolConfiguration(colours) else { return nil }
        // A template image would be recoloured by the menu bar and lose the green
        image.isTemplate = false
        return image
    }

    /// Human-readable status text for the menu bar dropdown header.
    ///
    /// Shows an emoji prefix and the state description, including remaining
    /// time when applicable. Appends "(Dev)" suffix in debug builds so you
    /// can tell dev and prod apart at a glance.
    var statusText: String {
        // Dev suffix helps distinguish dev from prod when both are running
        let suffix = BuildEnvironment.menuBarSuffix
        switch currentState {
        case .decaffeinated:
            // Sleeping state with zzz emoji
            return "\u{1F4A4} Decaffeinated\(suffix)"
        case .caffeinatedIndefinitely:
            // Active state with coffee emoji
            return "\u{2615} Caffeinated\(suffix)"
        case .caffeinatedUntil:
            // Timed state — append remaining time if available
            if let remaining = currentState.remainingDescription {
                return "\u{2615} Caffeinated \u{2014} \(remaining)\(suffix)"
            }
            return "\u{2615} Caffeinated\(suffix)"
        case .caffeinatedWhileRunning(_, let appName):
            // App-watching state — show which app
            return "\u{2615} Caffeinated while \(appName) runs\(suffix)"
        }
    }

    /// The SF Symbol name for the menu bar icon based on current state and icon style.
    var menuBarImage: String {
        // Delegate to StatusItemController which respects the icon style preference
        StatusItemController.iconName(for: currentState, style: configuration.iconStyle)
    }

    // MARK: - Actions

    /// Starts indefinite caffeination using the user's preferred assertion type.
    func caffeinate() {
        // The lid owns caffeination in Barista mode; windows opened earlier can still call in
        guard !isBaristaActive else { return }
        do {
            try scheduler.powerManager.caffeinate(type: configuration.preferredAssertionType)
        } catch {
            // Log the error — the UI will reflect the unchanged state
            print("Failed to caffeinate: \(error.localizedDescription)")
        }
    }

    /// Stops all active caffeination and watches.
    func decaffeinate() {
        // The lid owns caffeination in Barista mode; windows opened earlier can still call in
        guard !isBaristaActive else { return }
        do {
            try scheduler.cancelAll()
        } catch {
            print("Failed to decaffeinate: \(error.localizedDescription)")
        }
    }

    /// Toggles between caffeinated and decaffeinated states.
    func toggle() {
        if isActive {
            decaffeinate()
        } else {
            caffeinate()
        }
    }

    /// Starts timed caffeination for the given duration option.
    ///
    /// - Parameter duration: The preset or custom duration to caffeinate for.
    func caffeinateFor(_ duration: DurationOption) {
        // The lid owns caffeination in Barista mode; windows opened earlier can still call in
        guard !isBaristaActive else { return }
        do {
            try scheduler.startTimed(duration, type: configuration.preferredAssertionType)
        } catch {
            print("Failed to caffeinate for duration: \(error.localizedDescription)")
        }
    }

    /// Starts timed caffeination until the specified date.
    ///
    /// - Parameter date: The date at which caffeination should automatically end.
    func caffeinateUntil(_ date: Date) {
        // The lid owns caffeination in Barista mode; windows opened earlier can still call in
        guard !isBaristaActive else { return }
        do {
            try scheduler.startUntil(date, type: configuration.preferredAssertionType)
        } catch {
            print("Failed to caffeinate until date: \(error.localizedDescription)")
        }
    }

    /// Starts caffeination that lasts while the specified app is running.
    ///
    /// - Parameters:
    ///   - bundleIdentifier: The bundle ID of the app to watch.
    ///   - appName: The display name of the app.
    func caffeinateWhile(bundleIdentifier: String, appName: String) {
        guard !isBaristaActive else { return }
        do {
            try scheduler.startWhileAppRunning(
                bundleIdentifier: bundleIdentifier,
                appName: appName,
                type: configuration.preferredAssertionType
            )
        } catch {
            print("Failed to caffeinate while app running: \(error.localizedDescription)")
        }
    }

    // MARK: - Schedules

    /// Adds a schedule rule unless Barista is on (rules are paused and locked then).
    ///
    /// - Parameter rule: The rule to add.
    /// - Returns: Whether the rule was added.
    @discardableResult
    func addScheduleRule(_ rule: ScheduleRule) -> Bool {
        guard !isBaristaActive else { return false }
        scheduler.addScheduleRule(rule)
        return true
    }

    /// Removes a schedule rule unless Barista is on.
    ///
    /// - Parameter id: The rule's identifier.
    func removeScheduleRule(id: UUID) {
        guard !isBaristaActive else { return }
        scheduler.removeScheduleRule(id: id)
    }
}
