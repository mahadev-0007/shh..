import ChatCore
import Foundation

enum Env {
    static func string(_ key: String, _ fallback: String) -> String {
        let v = ProcessInfo.processInfo.environment[key] ?? ""
        return v.isEmpty ? fallback : v
    }
    /// Most servers have no terminfo entry for xterm-ghostty and friends.
    static var remoteTerm: String { string("SSHM_TERM", "xterm-256color") }
}

enum Tools {
    static let ssh = which("ssh") ?? "/usr/bin/ssh"
    static let sshpass = which("sshpass")
    static let sftp = which("sftp") ?? "/usr/bin/sftp"
    static let scp = which("scp") ?? "/usr/bin/scp"

    static func which(_ name: String) -> String? {
        let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .components(separatedBy: ":")
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for d in dirs where !d.isEmpty {
            let p = (d as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}

enum Shell {
    /// Single-quote for sh. Applied recursively, so a quoted script can be
    /// safely embedded inside another quoted script.
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A path may not survive quoting if it starts with ~ — the shell expands the
    /// tilde before quoting would apply, so splice $HOME in explicitly.
    static func quotePath(_ path: String) -> String {
        if path == "~" { return "\"$HOME\"" }
        if path.hasPrefix("~/") {
            return "\"$HOME\"/" + quote(String(path.dropFirst(2)))
        }
        return quote(path)
    }

    /// Anything with a NUL or newline can't round-trip through an argv element
    /// safely, and a newline in a command is almost certainly a paste accident.
    static func isSafe(_ s: String) -> Bool {
        !s.contains("\0") && !s.contains("\n") && !s.contains("\r")
    }

    /// A human-readable version of what a project will run. The real script is
    /// fully quoted and carries a PATH-check hint, which is right to send but
    /// unreadable on screen.
    static func preview(target: String, path: String?, agent: AgentDef?,
                        durable: Bool = false, windows: Bool = false) -> String {
        if windows {
            var lines: [String] = []
            if let p = path, !p.isEmpty { lines.append("cd \(PowerShell.nativePath(p))") }
            let command = (agent?.command ?? "").trimmingCharacters(in: .whitespaces)
            if !command.isEmpty { lines.append(command) }
            let run = lines.isEmpty ? "" : "\n  powershell: " + lines.joined(separator: "; ")
            return "ssh -t \(target)" + run
        }
        var inner: [String] = []
        if let p = path, !p.isEmpty { inner.append("cd \(p)") }
        let command = (agent?.command ?? "").trimmingCharacters(in: .whitespaces)
        if !command.isEmpty { inner.append(command) }
        if agent?.keepShell ?? true { inner.append("exec $SHELL -l") }
        let wrapper = agent?.shell ?? AgentDef.defaultShell
        let run = "\(wrapper) '\(inner.joined(separator: "; "))'"
        if durable {
            return "ssh -t \(target)\n  tmux new-session -A -s <project> -- \(run)"
        }
        return "ssh -t \(target)\n  \(run)"
    }

    /// Wrap a command so it runs inside a named tmux session.
    ///
    /// `new-session -A` means *attach if it exists, otherwise create*. That one
    /// flag is the whole feature: when the link drops, the agent keeps running
    /// on the server, and the next connect lands back in it with scrollback
    /// intact instead of starting a fresh one.
    ///
    /// The login-shell wrapper stays *inside* tmux deliberately — a tmux pane
    /// runs a non-login shell by default, which would undo the PATH fix that
    /// makes nvm-managed `claude` and `cmd` findable.
    static func tmuxWrap(_ inner: String, name: String, cwd: String?) -> String {
        var parts = ["\"$t\"", "-u", "new-session", "-A", "-s", quote(name)]
        if let cwd, !cwd.isEmpty { parts += ["-c", quotePath(cwd)] }
        parts.append("--")

        // Scrolling. With tmux's mouse off, the pane is an alternate screen the
        // terminal can't scroll, so the wheel goes in as ↑/↓ — which Claude
        // Code reads as prompt history. Mouse on hands the wheel to tmux, which
        // scrolls its own scrollback like a native terminal (and still passes it
        // through to apps that track the mouse themselves). Set per session,
        // chained after new-session, so it applies on create *and* re-attach,
        // works before a tmux server exists, and leaves ~/.tmux.conf alone.
        // `\;` reaches tmux as a bare `;`, its command separator.
        let after = "\\; set-option -q mouse on"

        // Find tmux, and run the session plainly when there isn't one. The
        // capability probe usually knows already, but the first project
        // opened on a server races it — and `exec tmux` with no tmux killed
        // the session with exit 127. Homebrew's tmux also isn't on the PATH
        // of the non-login shell ssh runs this in, so look where it lives.
        //
        // tmux filters escape sequences it doesn't understand, which is why
        // OSC 9 / OSC 777 notifications never reach us from inside a session.
        // allow-passthrough lets a tool opt back in by wrapping them; most
        // don't, but it costs nothing and the terminal bell gets through
        // regardless (bell-action defaults to `any`).
        let script = "t=$(command -v tmux 2>/dev/null); "
            + "for c in \(tmuxPaths); do [ -z \"$t\" ] && [ -x \"$c\" ] && t=$c; done; "
            + "if [ -n \"$t\" ]; then "
            + "\"$t\" set-option -g allow-passthrough on >/dev/null 2>&1; "
            + "exec " + parts.joined(separator: " ") + " " + inner + " " + after + "; fi; "
            + "exec " + inner
        // sh explicitly: the login shell on the far side may not be POSIX
        return "exec sh -c " + quote(script)
    }

    /// Where tmux lives when it isn't on a bare PATH (Homebrew, MacPorts, local).
    static let tmuxPaths = "/opt/homebrew/bin/tmux /usr/local/bin/tmux /opt/local/bin/tmux"

    /// The same job on a Windows server, in PowerShell: go to the folder, say
    /// so if the agent isn't installed, run it, and leave a prompt behind when
    /// the agent is set to keep the shell. There is no tmux there, so nothing
    /// to wrap, and PATH comes from the registry, so no login shell either.
    static func windowsScript(path: String?, agent: AgentDef?) -> String? {
        var lines: [String] = []
        let keep = agent?.keepShell ?? true
        if let p = path, !p.isEmpty {
            guard isSafe(p) else { return nil }
            // a failed cd must not run the agent somewhere else: stop there,
            // at a prompt when the agent keeps its shell, so the reason stays
            // on screen
            lines.append("try { Set-Location -LiteralPath \(PowerShell.pathExpr(p)) -ErrorAction Stop } "
                       + "catch { Write-Host $_.Exception.Message -ForegroundColor Red; "
                       + (keep ? "return" : "exit 1") + " }")
        }
        let command = (agent?.command ?? "").trimmingCharacters(in: .whitespaces)
        if !command.isEmpty {
            guard isSafe(command) else { return nil }
            if let exe = command.split(separator: " ").first.map(String.init),
               !exe.hasPrefix("$"), !exe.hasPrefix("&"), !exe.contains("=") {
                let hint = "\(exe) isn't on the PATH of this server. Install it there, "
                    + "or give its full path in Settings > Agents."
                lines.append("if (-not (Get-Command \(PowerShell.quote(exe)) -ErrorAction SilentlyContinue)) "
                           + "{ Write-Host \(PowerShell.quote(hint)) -ForegroundColor Yellow }")
            }
            lines.append(command)
            if !keep { lines.append("exit $LASTEXITCODE") }
        }
        guard !lines.isEmpty else { return nil }
        // -NoExit is "drop to a prompt afterwards"; the profile loads, as it
        // would in a window opened on the machine itself
        return PowerShell.command(lines.joined(separator: "\n"), flags: keep ? ["-NoExit"] : [])
    }

    /// The single remote-command argv element handed to `ssh -t`.
    ///
    /// ssh joins everything after the target with spaces and feeds the result to
    /// the remote login shell, so one pre-quoted element is the only way to keep
    /// a script intact. The command runs under a *login* shell because `claude`,
    /// `codex` and friends are usually nvm/asdf-managed and are not on the
    /// default non-interactive PATH.
    static func remoteScript(path: String?, agent: AgentDef?,
                             durableName: String? = nil, windows: Bool = false) -> String? {
        if windows { return windowsScript(path: path, agent: agent) }
        var inner: [String] = []

        if let p = path, !p.isEmpty {
            guard isSafe(p) else { return nil }
            // a failed cd must not silently run the agent in $HOME
            inner.append("cd -- \(quotePath(p)) || exit 1")
        }

        let command = (agent?.command ?? "").trimmingCharacters(in: .whitespaces)
        if !command.isEmpty {
            guard isSafe(command) else { return nil }
            // If the binary isn't on this shell's PATH, say why before the shell
            // says "command not found" — that message alone sends people hunting
            // in the wrong place.
            if let exe = command.split(separator: " ").first.map(String.init),
               !exe.hasPrefix("$"), !exe.contains("=") {
                let hint = "\(exe) isn't on the PATH of this shell. "
                    + "Settings > Agents > Shell controls how it's launched "
                    + "(try adding -i, or give the full path)."
                inner.append("command -v \(quote(exe)) >/dev/null 2>&1 || "
                           + "printf '\\033[33m%s\\033[0m\\n' \(quote(hint))")
            }
            // exec so the agent owns the pty directly and signals reach it
            inner.append((agent?.keepShell ?? true) ? command : "exec \(command)")
        }

        if agent?.keepShell ?? true {
            // drop to a prompt in the project directory when the agent exits,
            // instead of the tab dying
            inner.append("exec \(Env.string("SSHM_REMOTE_SHELL", "${SHELL:-/bin/sh}")) -l")
        }

        guard !inner.isEmpty else { return nil }
        // shh's arecord stand-in goes first, so Claude Code's voice mode
        // records through this Mac's microphone (see VoiceBridge)
        if AppModel.shared.settings.voiceInput {
            inner.insert("PATH=\"\(VoiceBridge.remoteBin):$PATH\"; export PATH", at: 0)
        }
        let script = inner.joined(separator: "\n")
        let wrapper = agent?.shell ?? AgentDef.defaultShell
        guard isSafe(wrapper) else { return nil }
        let run = "\(wrapper) \(quote(script))"

        if let name = durableName, isSafe(name) {
            // tmux already puts us in `path`, so the inner cd is harmless but
            // redundant; keeping it means a missing tmux still lands correctly.
            return tmuxWrap(run, name: name, cwd: path)
        }
        return "exec \(run)"
    }
}
