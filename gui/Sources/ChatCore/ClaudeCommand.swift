import Foundation

/// POSIX shell quoting. Kept here as well as in the app so this module stands
/// on its own.
public enum ShellQuote {
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A leading ~ has to stay outside the quotes or it is never expanded.
    public static func path(_ p: String) -> String {
        if p == "~" { return "\"$HOME\"" }
        if p.hasPrefix("~/") { return "\"$HOME\"/" + quote(String(p.dropFirst(2))) }
        return quote(p)
    }

    /// A newline or NUL can't be sent as part of a command line safely.
    public static func isSafe(_ s: String) -> Bool {
        !s.contains("\0") && !s.contains("\n") && !s.contains("\r")
    }
}

/// What Claude may do without asking. Anything a preset doesn't cover comes to
/// the app as an Allow / Deny request, except under Read-only, which refuses.
public enum PermissionPreset: String, Codable, CaseIterable {
    case acceptEdits, auto, ask, plan, readOnly, fullTrust

    public var label: String {
        switch self {
        case .acceptEdits: return "Ask-free edits"
        case .auto: return "Auto"
        case .ask: return "Ask every time"
        case .plan: return "Plan first"
        case .readOnly: return "Read-only"
        case .fullTrust: return "Full trust"
        }
    }

    public var detail: String {
        switch self {
        case .acceptEdits: return "Edits files and runs safe commands unasked; asks before anything else."
        case .auto: return "Claude Code's auto mode: it judges each action itself, runs what is safe without asking and holds back what looks risky."
        case .ask: return "Asks before every edit and every command."
        case .plan: return "Researches and writes a plan for you to approve before changing anything."
        case .readOnly: return "Reads and searches only. Edits and commands are refused."
        case .fullTrust: return "Runs anything without asking. Only for your own machines."
        }
    }

    /// Bash commands that are safe to run unasked under "Ask-free edits".
    public static let safeBash = [
        "Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)",
        "Bash(git branch:*)", "Bash(ls:*)", "Bash(pwd)", "Bash(cat:*)", "Bash(head:*)",
        "Bash(tail:*)", "Bash(wc:*)", "Bash(grep:*)", "Bash(rg:*)", "Bash(find:*)",
        "Bash(npm test:*)", "Bash(npm run test:*)", "Bash(npm run lint:*)",
        "Bash(pytest:*)", "Bash(cargo test:*)", "Bash(cargo check:*)", "Bash(go test:*)",
    ]

    /// Files attached to a message are copied here; reading them needs no asking.
    public static let readUploads = "Read(~/.sshclaude/uploads/**)"

    /// Claude Code's own name for the mode, for switching it while it runs.
    /// Read-only runs as "default"; the app refuses what it asks for.
    public var claudeMode: String {
        switch self {
        case .acceptEdits: return "acceptEdits"
        case .auto: return "auto"
        case .ask, .readOnly: return "default"
        case .plan: return "plan"
        case .fullTrust: return "bypassPermissions"
        }
    }

    /// The next wider preset, for "Re-run with more permissions".
    public var wider: PermissionPreset? {
        switch self {
        case .readOnly, .ask, .plan: return .acceptEdits
        case .acceptEdits: return .auto
        case .auto: return .fullTrust
        case .fullTrust: return nil
        }
    }
}

public struct ClaudeLaunch: Equatable {
    public var projectDir: String
    public var resume: String?
    public var preset: PermissionPreset
    /// Extra `--allowedTools` entries on top of the preset's own.
    public var extraAllowedTools: [String]
    /// A model alias or full name; nil leaves it to the server's settings.
    public var model: String?
    /// The server runs Windows: the script is PowerShell, not sh.
    public var windows: Bool

    public init(projectDir: String, resume: String? = nil,
                preset: PermissionPreset = .acceptEdits, extraAllowedTools: [String] = [],
                model: String? = nil, windows: Bool = false) {
        self.model = model
        self.windows = windows
        self.projectDir = projectDir
        self.resume = resume
        self.preset = preset
        self.extraAllowedTools = extraAllowedTools
    }
}

public enum ClaudeCommand {
    /// Where Claude Code installs itself when it isn't on the login PATH. Added
    /// after the user's own PATH, so theirs still wins.
    public static let pathFallback =
        "PATH=\"$PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin\"; "
        + "export PATH"

    /// The `claude -p …` invocation with its flags, ready to follow `exec`.
    public static func claudeArgs(_ l: ClaudeLaunch) -> String {
        var parts = ["claude", "-p",
                     "--input-format", "stream-json",
                     "--output-format", "stream-json",
                     "--verbose", "--include-partial-messages",
                     // Ask over the stream instead of refusing: anything the
                     // preset doesn't cover comes to the app as a request, and
                     // so do Claude's own questions (AskUserQuestion).
                     "--permission-prompt-tool", "stdio"]
        let quote: (String) -> String = l.windows ? PowerShell.quote : ShellQuote.quote
        if let r = l.resume, !r.isEmpty { parts += ["--resume", quote(r)] }
        if let m = l.model, !m.isEmpty { parts += ["--model", quote(m)] }

        var allowed = l.extraAllowedTools
        switch l.preset {
        case .acceptEdits:
            parts += ["--permission-mode", "acceptEdits"]
            allowed = PermissionPreset.safeBash + [PermissionPreset.readUploads] + allowed
        case .auto:
            parts += ["--permission-mode", "auto"]
            allowed = [PermissionPreset.readUploads] + allowed
        case .ask:
            break
        case .plan:
            parts += ["--permission-mode", "plan"]
        case .readOnly:
            allowed = ["Read", "Grep", "Glob"] + allowed
        case .fullTrust:
            parts += ["--permission-mode", "bypassPermissions"]
        }
        // --allowedTools takes every argument after it, so it goes last
        if !allowed.isEmpty {
            parts.append("--allowedTools")
            parts += allowed.map(quote)
        }
        return parts.joined(separator: " ")
    }

    /// The POSIX script that starts Claude Code in the project folder.
    public static func script(_ l: ClaudeLaunch) -> String {
        "\(pathFallback); cd -- \(ShellQuote.path(l.projectDir)) || exit 97; "
            + "command -v claude >/dev/null 2>&1 || exit 98; "
            + "exec \(claudeArgs(l))"
    }

    /// The PowerShell script that does the same on a Windows server. The exit
    /// codes don't survive the trip (see `PowerShell.utility`), so each is
    /// also written to stderr as `shh-exit:<code>`.
    public static func windowsScript(_ l: ClaudeLaunch) -> String {
        PowerShell.prelude + PowerShell.pathFallback
            + "try{Set-Location -LiteralPath \(PowerShell.pathExpr(l.projectDir)) -ErrorAction Stop}"
            + "catch{[Console]::Error.WriteLine('\(exitMarker)\(exitNoSuchDir)');exit \(exitNoSuchDir)};"
            + "if(-not(Get-Command claude -ErrorAction SilentlyContinue))"
            + "{[Console]::Error.WriteLine('\(exitMarker)\(exitNoClaude)');exit \(exitNoClaude)};"
            + "& \(claudeArgs(l));exit $LASTEXITCODE"
    }

    public static let exitMarker = "shh-exit:"

    /// The remote command line that starts Claude Code for a chat.
    public static func launchCommand(_ l: ClaudeLaunch) -> String {
        l.windows ? PowerShell.command(windowsScript(l)) : loginWrap(script(l))
    }

    /// Wrap a POSIX script so it runs with the PATH of the user's login shell.
    ///
    /// ssh hands the command to the login shell in non-login mode, where nvm,
    /// asdf and `~/.local/bin` are usually missing. `$SHELL -lc` reads the
    /// profile; the script itself then runs under plain `sh`, so it means the
    /// same thing whether the login shell is bash, zsh or fish.
    public static func loginWrap(_ script: String) -> String {
        "\"$SHELL\" -lc " + ShellQuote.quote("exec sh -c " + ShellQuote.quote(script))
    }

    /// Run a shell command typed by the user in the project folder.
    ///
    /// The first line of output is `\u{1}shh-pid:<pid>`: closing a channel
    /// that has no pty does not reliably stop what is running on the far side,
    /// so Stop also kills that process group.
    public static func shellCommand(_ command: String, projectDir: String,
                                    windows: Bool = false) -> String {
        if windows {
            // typed by the user, so it is PowerShell there; a line of its own
            // keeps a trailing comment from swallowing the exit
            return PowerShell.command(
                PowerShell.prelude + PowerShell.pathFallback
                + "try{Set-Location -LiteralPath \(PowerShell.pathExpr(projectDir)) -ErrorAction Stop}"
                + "catch{[Console]::Error.WriteLine(\"That folder doesn't exist on the server.\");"
                + "exit \(exitNoSuchDir)};"
                + "[Console]::Out.Write([string][char]1+'shh-pid:'+$PID+\"`n\");"
                + "\(command)\nexit $LASTEXITCODE")
        }
        return loginWrap("\(pathFallback); cd -- \(ShellQuote.path(projectDir)) || exit 97; "
                + "printf '\\001shh-pid:%s\\n' \"$$\"; \(command)")
    }

    public static let pidMarker = "\u{1}shh-pid:"

    /// Stop a command started by `shellCommand`, children included.
    public static func killCommand(pid: String, windows: Bool = false) -> String {
        // taskkill is a program, so cmd.exe and PowerShell both take this as is
        if windows { return "taskkill /PID \(pid.filter(\.isNumber)) /T /F" }
        let p = ShellQuote.quote(pid)
        return "kill -TERM -- -\(p) 2>/dev/null || kill -TERM \(p) 2>/dev/null; true"
    }

    public static let exitNoSuchDir: Int32 = 97
    public static let exitNoClaude: Int32 = 98

    // MARK: - stdin lines

    /// One user message as a single line of JSON, without the newline.
    public static func userLine(_ text: String) -> String {
        encode(["type": "user",
                "message": ["role": "user",
                            "content": [["type": "text", "text": text]]]])
    }

    /// Ask the running turn to stop without ending the session.
    public static func interruptLine(requestID: String) -> String {
        encode(["type": "control_request", "request_id": requestID,
                "request": ["subtype": "interrupt"]])
    }

    /// Switch the permission mode of the running Claude Code, no restart.
    /// Full trust can't be switched to this way unless it was started in it.
    public static func setModeLine(requestID: String, preset: PermissionPreset) -> String {
        encode(["type": "control_request", "request_id": requestID,
                "request": ["subtype": "set_permission_mode", "mode": preset.claudeMode]])
    }

    /// Switch the model of the running Claude Code; nil is its default.
    public static func setModelLine(requestID: String, model: String?) -> String {
        var request: [String: Any] = ["subtype": "set_model"]
        if let model, !model.isEmpty { request["model"] = model }
        return encode(["type": "control_request", "request_id": requestID, "request": request])
    }

    /// The answer to a permission request or a set of questions.
    /// - Parameters:
    ///   - answers: for AskUserQuestion, each question's text and its answer
    ///   - rule: a permission rule to keep for the rest of the session
    public static func promptResponse(requestID: String, allow: Bool, input: JSONValue,
                                      answers: [(question: String, answer: String)]? = nil,
                                      rule: JSONValue? = nil, message: String? = nil) -> String {
        var response: [String: Any]
        if allow {
            var updated = input.any as? [String: Any] ?? [:]
            if let answers {
                updated["answers"] = Dictionary(answers.map { ($0.question, $0.answer) },
                                                uniquingKeysWith: { a, _ in a })
            }
            response = ["behavior": "allow", "updatedInput": updated]
            if var r = rule?.any as? [String: Any] {
                // for this session only; nothing is written on the server
                r["destination"] = "session"
                response["updatedPermissions"] = [r]
            }
        } else {
            response = ["behavior": "deny", "message": message ?? "The user declined."]
        }
        return encode(["type": "control_response",
                       "response": ["subtype": "success", "request_id": requestID,
                                    "response": response]])
    }

    /// The reply to a request this client has no way to serve, so that Claude
    /// Code gets an answer instead of waiting for one forever.
    public static func unsupportedResponse(requestID: String) -> String {
        encode(["type": "control_response",
                "response": ["subtype": "error", "request_id": requestID,
                             "error": "This client does not support that request."]])
    }

    /// What a sent prompt response said, for replaying a saved log.
    public static func promptAnswer(ofLine line: String)
        -> (requestID: String, status: PromptCard.Status, answer: String)? {
        guard let d = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              o["type"] as? String == "control_response",
              let outer = o["response"] as? [String: Any],
              let id = outer["request_id"] as? String,
              let r = outer["response"] as? [String: Any] else { return nil }
        guard r["behavior"] as? String == "allow" else { return (id, .denied, "") }
        if let answers = (r["updatedInput"] as? [String: Any])?["answers"] as? [String: String] {
            return (id, .answered, answerSummary(answers.sorted { $0.key < $1.key }
                .map { (question: $0.key, answer: $0.value) }))
        }
        return (id, .allowed, "")
    }

    public static func answerSummary(_ answers: [(question: String, answer: String)]) -> String {
        answers.map(\.answer).joined(separator: " · ")
    }

    /// The text of a user line, for replaying a saved log.
    public static func text(ofUserLine line: String) -> String? {
        guard let d = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              o["type"] as? String == "user",
              let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return nil }
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func encode(_ object: [String: Any]) -> String {
        // JSONSerialization never emits a raw newline, so this is always one line
        let data = (try? JSONSerialization.data(withJSONObject: object,
                                                options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
