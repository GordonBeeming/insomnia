// SettingsView.swift — Insomnia GUI
//
// Form-based settings window with sections for General, Barista and Appearance
// preferences. Binds to SettingsViewModel which wraps the
// InsomniaConfiguration and handles side effects.

import SwiftUI
import InsomniaCore

/// The settings window content, presented via the SwiftUI `Settings` scene.
///
/// Organized into three sections:
/// - **General**: Launch at login, only-Insomnia-keeps-awake enforcement, display sleep on lock
/// - **Barista**: Lid-driven caffeination and Wi-Fi, and the external-display exception
/// - **Appearance**: Icon style, visibility, and remaining time display
struct SettingsView: View {
    // MARK: - Dependencies

    /// The settings view model providing bindable preference properties.
    @Bindable var viewModel: SettingsViewModel

    // MARK: - Body

    var body: some View {
        Form {
            // General application behavior settings
            generalSection

            // Lid-driven caffeination
            baristaSection

            // Visual appearance preferences
            appearanceSection
        }
        .formStyle(.grouped)
        .frame(width: 450, height: 540)
    }

    // MARK: - General Section

    /// Settings for app startup behavior.
    private var generalSection: some View {
        Section("General") {
            // Toggle for automatic launch at system login
            Toggle("Launch at login", isOn: $viewModel.launchAtLogin)

            // Enforcement toggle with a caption describing exactly what it does
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Only Insomnia keeps my Mac awake", isOn: $viewModel.onlyInsomniaKeepsAwake)
                Text("When decaffeinated, ends other apps' caffeinate and lets the Mac sleep when idle.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Display-sleep toggle; the display assertion would otherwise keep the lock screen lit
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Let the display turn off when locked", isOn: $viewModel.letDisplaySleepWhenLocked)
                Text("While caffeinated and locked, the display can turn off. Your Mac still stays awake.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Barista Section

    /// Settings for Barista mode, where the lid decides caffeination and Wi-Fi.
    private var baristaSection: some View {
        Section("Barista") {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Barista mode", isOn: $viewModel.baristaMode)
                Text("Lid open: Wi-Fi on and caffeinated. Lid closed: Wi-Fi off and the Mac sleeps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Only meaningful while Barista is on, so it is greyed out otherwise
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Stay awake with an external display", isOn: $viewModel.baristaStayAwakeWithExternalDisplay)
                    .disabled(!viewModel.baristaMode)
                Text("With a monitor connected, a closed lid counts as open: Wi-Fi stays on and the Mac stays caffeinated.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Appearance Section

    /// Settings for menu bar appearance and information display.
    private var appearanceSection: some View {
        Section("Appearance") {
            // Toggle to hide the icon when not caffeinated
            Toggle("Hide icon when decaffeinated", isOn: $viewModel.hideIconWhenDecaffeinated)

            // Toggle to show countdown in the menu bar title
            Toggle("Show remaining time in menu bar", isOn: $viewModel.showRemainingTimeInMenuBar)
        }
    }
}
