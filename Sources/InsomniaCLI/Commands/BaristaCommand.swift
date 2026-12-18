// BaristaCommand.swift — InsomniaCLI
//
// Implements the `insomnia barista [on|off]` subcommand. With no argument it
// prints whether Barista mode (lid-driven caffeination and Wi-Fi) is on; with
// `on` or `off` it changes the setting. Requires the GUI because Barista state
// lives in the app's configuration and the lid observer runs inside the app.

import ArgumentParser
import Foundation
import InsomniaCore

/// Shows or changes Barista mode.
///
/// While Barista is on, the lid decides caffeination, so the app refuses manual
/// caffeinate, decaffeinate and schedule changes until it is turned off.
struct BaristaCommand: ParsableCommand {
    /// Command configuration for help text and command name.
    static let configuration = CommandConfiguration(
        commandName: "barista",
        abstract: "Show or set Barista mode (lid open: caffeinated, lid closed: Wi-Fi off and asleep)"
    )

    // MARK: - Arguments

    /// The desired state: `on` or `off`. Omit to print the current state.
    @Argument(help: "Turn Barista mode `on` or `off`. Omit to show the current state.")
    var state: String?

    /// When set, outputs the state as JSON for scripts.
    @Flag(name: .long, help: "Output the state as JSON")
    var json: Bool = false

    // MARK: - Validation

    /// Rejects anything but `on` or `off` before talking to the app.
    mutating func validate() throws {
        guard let state else { return }
        guard Self.parse(state) != nil else {
            throw ValidationError("Expected `on` or `off`, got `\(state)`.")
        }
    }

    // MARK: - Execution

    /// Sends the query or set command to the GUI and prints the result.
    ///
    /// Both failure paths (app not running, server error) print their message
    /// and exit non-zero so scripts can tell them from a successful query.
    mutating func run() throws {
        let client = IPCClient()

        guard client.isGUIRunning else {
            // Barista needs the app's lid observer, so there is nothing to show or set standalone
            let message = "Insomnia.app is not running. Barista mode needs the app."
            if json {
                // No barista keys: the state is unknown, not "off"
                printJSON(["guiRunning": false, "error": message])
            } else {
                CLIOutput.printError(message)
            }
            throw ExitCode.failure
        }

        let command: IPCCommand
        if let state, let enabled = Self.parse(state) {
            command = .setBarista(enabled: enabled)
        } else {
            command = .baristaStatus
        }

        let response = try client.send(command)
        switch response {
        case .barista(let enabled, let stayAwake) where json:
            printJSON([
                "barista": enabled,
                "stayAwakeWithExternalDisplay": stayAwake,
                "guiRunning": true,
            ])
        case .error(let message):
            if json {
                printJSON(["guiRunning": true, "error": message])
            } else {
                CLIOutput.printError(message)
            }
            throw ExitCode.failure
        default:
            CLIOutput.printResponse(response)
        }
    }

    // MARK: - Helpers

    /// Maps `on`/`off` (any case) to a Bool; nil for anything else.
    static func parse(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "on": return true
        case "off": return false
        default: return nil
        }
    }

    /// Prints a dictionary as pretty-printed JSON with stable key order.
    private func printJSON(_ dict: [String: Any]) {
        do {
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            if let text = String(data: data, encoding: .utf8) { print(text) }
        } catch {
            CLIOutput.printError("Could not format JSON: \(error.localizedDescription)")
        }
    }
}
