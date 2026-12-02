import Foundation

/// The models offered in the picker. The names are Claude Code's own aliases,
/// which it resolves to whatever the newest model of that family is.
public enum ChatModel {
    public static let choices: [(id: String?, label: String, detail: String)] = [
        (nil, "Default model", "Whatever Claude Code is set to use on the server."),
        ("opus", "Opus", "Most capable; slower and uses more of your limit."),
        ("sonnet", "Sonnet", "Fast and capable; a good everyday choice."),
        ("haiku", "Haiku", "Fastest and lightest, for simple tasks."),
    ]

    public static func label(_ id: String?) -> String {
        choices.first { $0.id == id }?.label ?? (id ?? "Default model")
    }
}
