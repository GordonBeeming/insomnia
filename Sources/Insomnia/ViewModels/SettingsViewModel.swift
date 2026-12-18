// SettingsViewModel.swift — Insomnia GUI
//
// Bridges the InsomniaConfiguration to SwiftUI settings views by exposing
// bindable properties and handling side effects like launch-at-login
// registration via SMAppService.

import Foundation
import SwiftUI
import InsomniaCore
#if canImport(ServiceManagement)
import ServiceManagement
#endif

/// View model for the Settings window, binding user preferences to the UI.
///
/// Wraps ``InsomniaConfiguration`` and adds side-effect handling for settings
/// that require ServiceManagement calls (launch at login).
/// Uses `@Observable` for SwiftUI integration.
@Observable
final class SettingsViewModel {
    // MARK: - Dependencies

    /// The configuration model that persists preferences to UserDefaults.
    let configuration: InsomniaConfiguration

    // MARK: - Initialization

    /// Creates a settings view model backed by the given configuration.
    ///
    /// - Parameter configuration: The configuration to bind to. Defaults to a new instance.
    init(configuration: InsomniaConfiguration = InsomniaConfiguration()) {
        self.configuration = configuration
    }

    // MARK: - General Settings

    /// Whether the app should launch at system login.
    ///
    /// Setting this registers or unregisters the app with SMAppService.
    var launchAtLogin: Bool {
        get { configuration.launchAtLogin }
        set {
            configuration.launchAtLogin = newValue
            // Register or unregister with the system login items service
            updateLaunchAtLogin(newValue)
        }
    }

    /// Whether Insomnia ends other apps' caffeinate and sleeps the Mac when idle, while decaffeinated.
    var onlyInsomniaKeepsAwake: Bool {
        get { configuration.onlyInsomniaKeepsAwake }
        set { configuration.onlyInsomniaKeepsAwake = newValue }
    }

    /// Whether a locked, caffeinated Mac lets macOS turn the display off.
    var letDisplaySleepWhenLocked: Bool {
        get { configuration.letDisplaySleepWhenLocked }
        set { configuration.letDisplaySleepWhenLocked = newValue }
    }

    // MARK: - Barista Settings

    /// Whether the lid decides caffeination and Wi-Fi.
    var baristaMode: Bool {
        get { configuration.baristaMode }
        set { configuration.baristaMode = newValue }
    }

    /// Whether a lid close with an external display attached is ignored.
    var baristaStayAwakeWithExternalDisplay: Bool {
        get { configuration.baristaStayAwakeWithExternalDisplay }
        set { configuration.baristaStayAwakeWithExternalDisplay = newValue }
    }

    // MARK: - Appearance Settings

    /// The visual style of the menu bar icon.
    var iconStyle: IconStyle {
        get { configuration.iconStyle }
        set { configuration.iconStyle = newValue }
    }

    /// Whether to hide the menu bar icon when decaffeinated.
    var hideIconWhenDecaffeinated: Bool {
        get { configuration.hideIconWhenDecaffeinated }
        set { configuration.hideIconWhenDecaffeinated = newValue }
    }

    /// Whether to show remaining time in the menu bar title.
    var showRemainingTimeInMenuBar: Bool {
        get { configuration.showRemainingTimeInMenuBar }
        set { configuration.showRemainingTimeInMenuBar = newValue }
    }

    // MARK: - Private Helpers

    /// Registers or unregisters the app for launch at login via SMAppService.
    ///
    /// - Parameter enabled: Whether to enable launch at login.
    private func updateLaunchAtLogin(_ enabled: Bool) {
        #if canImport(ServiceManagement)
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    // Register with the system to launch at login
                    try SMAppService.mainApp.register()
                } else {
                    // Unregister from launch at login
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                print("Failed to update launch at login: \(error.localizedDescription)")
            }
        }
        #endif
    }
}
