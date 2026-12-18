import Foundation

/// The models offered in the picker. Claude Code lists its own (see
/// `ChatModel.listScript`); these aliases stand in until that list arrives.
public enum ChatModel {
    public typealias Choice = (id: String?, label: String, detail: String)

    public static let choices: [Choice] = [
        (nil, "Default model", "Whatever Claude Code is set to use on the server."),
        ("fable", "Fable", "For the toughest, longest-running tasks."),
        ("opus", "Opus", "Most capable; slower and uses more of your limit."),
        ("sonnet", "Sonnet", "Fast and capable; a good everyday choice."),
        ("haiku", "Haiku", "Fastest and lightest, for simple tasks."),
    ]

    public static func label(_ id: String?, in list: [Choice] = choices) -> String {
        (list.first { $0.id == id } ?? choices.first { $0.id == id })?.label ?? (id ?? "Default model")
    }

    /// Asks Claude Code on the server for its model list: the stream-json
    /// `initialize` request answers with what its own /model picker shows.
    /// No message is sent, so nothing is billed.
    public static let listScript =
        "\(ClaudeCommand.pathFallback); cd /tmp 2>/dev/null; "
        + "printf '%s\\n' '{\"type\":\"control_request\",\"request_id\":\"models\","
        + "\"request\":{\"subtype\":\"initialize\"}}' | "
        + "claude -p --input-format stream-json --output-format stream-json --verbose 2>/dev/null"

    /// The same question, asked of a Windows server.
    public static let windowsListScript =
        PowerShell.prelude + PowerShell.pathFallback + "Set-Location $env:TEMP;"
        + "'{\"type\":\"control_request\",\"request_id\":\"models\","
        + "\"request\":{\"subtype\":\"initialize\"}}' | "
        + "& claude -p --input-format stream-json --output-format stream-json --verbose 2>$null;"
        + "exit 0"

    /// The body of the `initialize` answer in that output.
    private static func initializeBody(_ output: String) -> [String: Any]? {
        for line in output.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  o["type"] as? String == "control_response",
                  let r = o["response"] as? [String: Any] else { continue }
            return r["response"] as? [String: Any] ?? r
        }
        return nil
    }

    /// A slash command Claude Code takes in this mode: its own and the user's
    /// skills and plugins, as its `/` menu lists them.
    public struct Command: Equatable {
        public var name: String
        public var detail: String
        public var argument: String
        public var builtin: Bool
    }

    public static func parseCommands(_ output: String) -> [Command] {
        guard let list = initializeBody(output)?["commands"] as? [[String: Any]] else { return [] }
        return list.compactMap { c in
            guard let name = c["name"] as? String, !name.hasPrefix("_") else { return nil }
            return Command(name: name, detail: c["description"] as? String ?? "",
                           argument: c["argumentHint"] as? String ?? "",
                           builtin: c["builtin"] as? Bool ?? false)
        }
    }

    /// The models in that answer, without the older ones the picker keeps
    /// under "more". Empty when the output has no list.
    public static func parseList(_ output: String) -> [Choice] {
        do {
            guard let models = initializeBody(output)?["models"] as? [[String: Any]] else { return [] }
            return models.compactMap { m in
                guard let value = m["value"] as? String, m["overflow"] as? Bool != true
                else { return nil }
                let detail = m["description"] as? String ?? ""
                // "Default (recommended)" is too long for the chip; the
                // description says which model that is
                return value == "default"
                    ? (nil, "Default model", detail)
                    : (value, m["displayName"] as? String ?? value, detail)
            }
        }
    }
}
