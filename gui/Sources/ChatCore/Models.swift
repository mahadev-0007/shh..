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

    /// The models in that answer, without the older ones the picker keeps
    /// under "more". Empty when the output has no list.
    public static func parseList(_ output: String) -> [Choice] {
        for line in output.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  o["type"] as? String == "control_response",
                  let r = o["response"] as? [String: Any] else { continue }
            let body = r["response"] as? [String: Any] ?? r
            guard let models = body["models"] as? [[String: Any]] else { continue }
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
        return []
    }
}
