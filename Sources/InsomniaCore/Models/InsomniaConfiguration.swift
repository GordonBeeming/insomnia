// InsomniaConfiguration.swift — InsomniaCore
//
// Persistent configuration for the Insomnia application, backed by UserDefaults.
// Stores user preferences for icon style, menu bar behavior, sleep prevention
// mode, launch-at-login, and schedule rules. Uses @Observable for SwiftUI binding.

import Foundation

// MARK: - Icon Style

/// The visual style of the menu bar icon.
///
/// Controls which icon is displayed in the macOS menu bar
/// when the application is running.
public enum IconStyle: String, Codable, CaseIterable, Sendable {
    /// The default coffee cup icon style.
    case `default` = "default"
    /// A minimal, simplified icon style.
    case minimal = "minimal"
    /// A Dapple mushroom-themed icon style.
    case dapple = "dapple"

    /// Human-readable label for display in settings UI.
    public var displayName: String {
        switch self {
        case .default: return "Default"
        case .minimal: return "Minimal"
        case .dapple: return "Dapple"
        }
    }
}

// MARK: - UserDefaults Keys

/// Keys used for storing configuration values in UserDefaults.
///
/// Uses BuildEnvironment.defaultsPrefix to namespace keys, so dev and prod
/// builds store settings independently and don't interfere with each other.
private enum ConfigKeys {
    /// Whether to hide the menu bar icon when decaffeinated.
    static var hideIconWhenDecaffeinated: String { "\(BuildEnvironment.defaultsPrefix)hideIconWhenDecaffeinated" }
    /// The selected icon style for the menu bar.
    static var iconStyle: String { "\(BuildEnvironment.defaultsPrefix)iconStyle" }
    /// Whether to show remaining time in the menu bar title.
    static var showRemainingTimeInMenuBar: String { "\(BuildEnvironment.defaultsPrefix)showRemainingTimeInMenuBar" }
    /// Whether to launch the app at system login.
    static var launchAtLogin: String { "\(BuildEnvironment.defaultsPrefix)launchAtLogin" }
    /// Whether Insomnia enforces that nothing else keeps the Mac awake while decaffeinated.
    static var onlyInsomniaKeepsAwake: String { "\(BuildEnvironment.defaultsPrefix)onlyInsomniaKeepsAwake" }
    /// Whether a locked, caffeinated Mac drops its display assertion so macOS can turn the display off.
    static var letDisplaySleepWhenLocked: String { "\(BuildEnvironment.defaultsPrefix)letDisplaySleepWhenLocked" }
    /// Whether Barista mode (lid-driven caffeination and Wi-Fi) is on.
    static var baristaMode: String { "\(BuildEnvironment.defaultsPrefix)baristaMode" }
    /// Whether Barista leaves everything alone on lid close while an external display is attached.
    static var baristaStayAwakeWithExternalDisplay: String { "\(BuildEnvironment.defaultsPrefix)baristaStayAwakeWithExternalDisplay" }
    /// Internal state: Barista (not the user) switched Wi-Fi off, so Barista owes it back.
    static var baristaTurnedWifiOff: String { "\(BuildEnvironment.defaultsPrefix)baristaTurnedWifiOff" }
    /// JSON-encoded array of schedule rules.
    static var scheduleRules: String { "\(BuildEnvironment.defaultsPrefix)scheduleRules" }
}

// MARK: - Configuration

/// Observable configuration model backed by UserDefaults.
///
/// Reads and writes all preferences to UserDefaults, providing reactive
/// properties for SwiftUI views. Schedule rules are stored as JSON data.
@Observable
public final class InsomniaConfiguration {
    // MARK: - Properties

    /// The UserDefaults instance used for storage.
    private let defaults: UserDefaults

    /// Whether to hide the menu bar icon when the app is decaffeinated.
    /// When `true`, the icon only appears while caffeination is active.
    public var hideIconWhenDecaffeinated: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(hideIconWhenDecaffeinated, forKey: ConfigKeys.hideIconWhenDecaffeinated)
        }
    }

    /// The visual style of the menu bar icon.
    public var iconStyle: IconStyle {
        didSet {
            // Persist the raw value string to UserDefaults
            defaults.set(iconStyle.rawValue, forKey: ConfigKeys.iconStyle)
        }
    }

    /// Whether to show the remaining caffeination time in the menu bar title.
    public var showRemainingTimeInMenuBar: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(showRemainingTimeInMenuBar, forKey: ConfigKeys.showRemainingTimeInMenuBar)
        }
    }

    /// Whether the application should launch automatically at system login.
    public var launchAtLogin: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(launchAtLogin, forKey: ConfigKeys.launchAtLogin)
        }
    }

    /// Whether, while decaffeinated, Insomnia ends other apps' `caffeinate` and lets the Mac sleep
    /// when idle. On by default: the key is absent until the user changes it.
    public var onlyInsomniaKeepsAwake: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(onlyInsomniaKeepsAwake, forKey: ConfigKeys.onlyInsomniaKeepsAwake)
            // Turning enforcement on should act now, not at the next 30 s tick
            if onlyInsomniaKeepsAwake && !oldValue { onEnforcementEnabled?() }
        }
    }

    /// Called when `onlyInsomniaKeepsAwake` flips from off to on; the app wires it to an immediate enforcement pass.
    @ObservationIgnored public var onEnforcementEnabled: (() -> Void)?

    /// Whether, while caffeinated and locked, Insomnia holds a system-sleep-only assertion so macOS can turn the
    /// display off.
    /// On by default: the key is absent until the user changes it.
    public var letDisplaySleepWhenLocked: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(letDisplaySleepWhenLocked, forKey: ConfigKeys.letDisplaySleepWhenLocked)
            // Flipping while locked must change the held assertion right away, in either direction
            if letDisplaySleepWhenLocked != oldValue { onLetDisplaySleepWhenLockedChanged?() }
        }
    }

    /// Called whenever `letDisplaySleepWhenLocked` changes; the lock-screen policy re-applies itself.
    @ObservationIgnored public var onLetDisplaySleepWhenLockedChanged: (() -> Void)?

    /// Whether Barista mode is on: the lid decides caffeination and Wi-Fi. Off by default.
    public var baristaMode: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(baristaMode, forKey: ConfigKeys.baristaMode)
            // Each direction has its own hook so enabling can act now and disabling can reset state
            if baristaMode && !oldValue { onBaristaEnabled?() }
            if !baristaMode && oldValue { onBaristaDisabled?() }
        }
    }

    /// Called when `baristaMode` flips from off to on.
    @ObservationIgnored public var onBaristaEnabled: (() -> Void)?

    /// Called when `baristaMode` flips from on to off.
    @ObservationIgnored public var onBaristaDisabled: (() -> Void)?

    /// Whether a lid close with an external display attached leaves the Mac awake. Off by default.
    public var baristaStayAwakeWithExternalDisplay: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(baristaStayAwakeWithExternalDisplay, forKey: ConfigKeys.baristaStayAwakeWithExternalDisplay)
            // With the lid shut the policy outcome depends on this, so Barista must re-evaluate now
            if baristaStayAwakeWithExternalDisplay != oldValue { onBaristaExternalDisplaySettingChanged?() }
        }
    }

    /// Called whenever `baristaStayAwakeWithExternalDisplay` changes.
    @ObservationIgnored public var onBaristaExternalDisplaySettingChanged: (() -> Void)?

    /// Internal state, not shown in the UI: Barista switched Wi-Fi off and must switch it back on.
    /// Persisted so it survives the Mac sleeping and the app restarting while asleep.
    public var baristaTurnedWifiOff: Bool {
        didSet {
            // Persist the updated value to UserDefaults
            defaults.set(baristaTurnedWifiOff, forKey: ConfigKeys.baristaTurnedWifiOff)
        }
    }

    /// The configured schedule rules for automatic caffeination.
    public var scheduleRules: [ScheduleRule] {
        didSet {
            // Encode the rules as JSON and persist to UserDefaults
            saveScheduleRules()
        }
    }

    // MARK: - Initialization

    /// Creates a configuration instance, loading values from UserDefaults.
    ///
    /// - Parameter defaults: The UserDefaults instance to use. Defaults to `.standard`.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Load each property from UserDefaults with sensible defaults
        self.hideIconWhenDecaffeinated = defaults.bool(forKey: ConfigKeys.hideIconWhenDecaffeinated)
        // Load icon style from raw string, defaulting to .default
        if let styleString = defaults.string(forKey: ConfigKeys.iconStyle),
           let style = IconStyle(rawValue: styleString) {
            self.iconStyle = style
        } else {
            self.iconStyle = .default
        }
        self.showRemainingTimeInMenuBar = defaults.bool(forKey: ConfigKeys.showRemainingTimeInMenuBar)
        self.launchAtLogin = defaults.bool(forKey: ConfigKeys.launchAtLogin)
        // Absent key means the user never chose, so default to enforcing
        self.onlyInsomniaKeepsAwake = defaults.object(forKey: ConfigKeys.onlyInsomniaKeepsAwake) as? Bool ?? true
        // Absent key means the user never chose, so default to letting the display sleep
        self.letDisplaySleepWhenLocked = defaults.object(forKey: ConfigKeys.letDisplaySleepWhenLocked) as? Bool ?? true
        // Absent keys mean off: Barista is opt-in and owes no Wi-Fi restore until it turns Wi-Fi off itself
        self.baristaMode = defaults.bool(forKey: ConfigKeys.baristaMode)
        self.baristaStayAwakeWithExternalDisplay = defaults.bool(forKey: ConfigKeys.baristaStayAwakeWithExternalDisplay)
        self.baristaTurnedWifiOff = defaults.bool(forKey: ConfigKeys.baristaTurnedWifiOff)
        // Load schedule rules from JSON data
        self.scheduleRules = InsomniaConfiguration.loadScheduleRules(from: defaults)
    }

    // MARK: - Schedule Rule Persistence

    /// Loads schedule rules from UserDefaults.
    ///
    /// Decodes the JSON data stored at the schedule rules key. Returns an
    /// empty array if no data exists or if decoding fails.
    ///
    /// - Parameter defaults: The UserDefaults to load from.
    /// - Returns: The decoded array of schedule rules.
    private static func loadScheduleRules(from defaults: UserDefaults) -> [ScheduleRule] {
        // Read the JSON data from UserDefaults
        guard let data = defaults.data(forKey: ConfigKeys.scheduleRules) else {
            // No saved rules — return empty array
            return []
        }
        // Attempt to decode the JSON into ScheduleRule array
        let decoder = JSONDecoder()
        do {
            return try decoder.decode([ScheduleRule].self, from: data)
        } catch {
            // Decoding failed — log and return empty array
            print("Failed to decode schedule rules: \(error)")
            return []
        }
    }

    /// Saves the current schedule rules to UserDefaults as JSON data.
    private func saveScheduleRules() {
        let encoder = JSONEncoder()
        do {
            // Encode the rules as JSON
            let data = try encoder.encode(scheduleRules)
            // Store the JSON data in UserDefaults
            defaults.set(data, forKey: ConfigKeys.scheduleRules)
        } catch {
            // Encoding failed — log the error
            print("Failed to encode schedule rules: \(error)")
        }
    }

    // MARK: - Convenience

    /// The assertion type used for all caffeination modes.
    ///
    /// Always prevents display sleep (which implicitly prevents system sleep).
    public var preferredAssertionType: PowerAssertionType {
        return .preventUserIdleDisplaySleep
    }
}
