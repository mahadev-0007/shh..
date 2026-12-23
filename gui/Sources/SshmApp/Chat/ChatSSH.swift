import ChatCore
import Foundation

/// SSH for chat mode. Every channel is one `ssh` process riding the server's
/// control socket, the same one terminal tabs use, so a chat, its shell
/// commands and a terminal share a single authenticated connection.
enum ChatSSH {
    private static func arguments(for server: Server, command: String) -> [String] {
        let shared = AppModel.shared.settings.shareConnectionPerServer
        return ["-T", "-p", server.port]
            + RemoteExec.options(for: server, controlPath: RemoteExec.controlPath(for: server),
                                 master: shared)
            // if this channel ends up owning the connection, notice a dead link
            + ["-o", "ServerAliveInterval=\(Env.string("SSHM_ALIVE_INTERVAL", "10"))",
               "-o", "ServerAliveCountMax=\(Env.string("SSHM_ALIVE_COUNT", "3"))",
               "-o", "LogLevel=ERROR",
               server.target, command]
    }

    /// A long-lived exec channel with stdin, stdout and stderr streaming.
    static func channel(server: Server, command: String) -> ProcessChannel {
        if ChatDev.localShell {
            if ChatDev.offline {
                return ProcessChannel(executable: "/bin/sh", arguments: ["-c",
                    "echo 'ssh: connect to host test port 22: Operation timed out' >&2; exit 255"])
            }
            return ProcessChannel(executable: "/bin/sh", arguments: ["-c", command])
        }
        let args = arguments(for: server, command: command)
        if let pass = server.password, let sshpass = Tools.sshpass {
            var env = ProcessInfo.processInfo.environment
            env["SSHPASS"] = pass
            return ProcessChannel(executable: sshpass, arguments: ["-e", Tools.ssh] + args,
                                  environment: env)
        }
        return ProcessChannel(executable: Tools.ssh, arguments: args)
    }

    /// A short utility command: runs to completion, calls back with stdout.
    static func run(server: Server, command: String, input: Data? = nil,
                    completion: @escaping (Result<String, Error>) -> Void) {
        if ChatDev.localShell {
            let script = ChatDev.offline
                ? "echo 'ssh: connect to host test port 22: Operation timed out' >&2; exit 255"
                : command
            RemoteExec.run("/bin/sh", args: ["-c", script], password: nil, input: input,
                           completion: completion)
            return
        }
        RemoteExec.run(Tools.ssh, args: arguments(for: server, command: command),
                       password: server.password, input: input, completion: completion)
    }
}

/// What a server needs before a chat can start.
struct ClaudeHost: Equatable {
    var claudePath: String?
    var version: String?
    var tmuxPath: String?
    var home: String?

    var hasClaude: Bool { !(claudePath ?? "").isEmpty }
    var hasTmux: Bool { !(tmuxPath ?? "").isEmpty }
}

/// A Claude Code session found on the server.
struct RemoteSession: Equatable {
    var sessionID: String
    var cwd: String
    var title: String
    var modified: Date
}

/// Questions asked of a server over a utility channel.
enum RemoteClaude {
    private static var hosts: [String: ClaudeHost] = [:]
    private static func key(_ s: Server) -> String { "\(s.target):\(s.port)" }

    static func cached(_ server: Server) -> ClaudeHost? { hosts[key(server)] }

    /// Is Claude Code on the PATH of a login shell, and is tmux there?
    static func check(_ server: Server,
                      completion: @escaping (Result<ClaudeHost, Error>) -> Void) {
        os(server) { windows in check(server, windows: windows, completion: completion) }
    }

    /// What the server runs decides which script it is sent. Known at once
    /// after the first time; the development stand-in is always a local sh.
    static func os(_ server: Server, _ then: @escaping (_ windows: Bool) -> Void) {
        if ChatDev.localShell { then(false); return }
        ServerCapabilities.resolveOS(server) { then($0 == .windows) }
    }

    static func isWindows(_ server: Server) -> Bool {
        !ChatDev.localShell && ServerCapabilities.isWindows(server)
    }

    private static func check(_ server: Server, windows: Bool,
                              completion: @escaping (Result<ClaudeHost, Error>) -> Void) {
        let script = "\(ClaudeCommand.pathFallback); "
            + "c=$(command -v claude 2>/dev/null); printf 'claude=%s\\n' \"$c\"; "
            + "[ -n \"$c\" ] && printf 'version=%s\\n' \"$(claude --version 2>/dev/null | head -n 1)\"; "
            + "printf 'tmux=%s\\n' \"$(command -v tmux 2>/dev/null)\"; "
            + "printf 'home=%s\\n' \"$HOME\""
        let command = windows
            ? PowerShell.utility(
                PowerShell.pathFallback
                + "$c=(Get-Command claude -ErrorAction SilentlyContinue|Select-Object -First 1).Source;"
                + "\"claude=$c\";"
                + "if($c){'version='+(& claude --version 2>$null|Select-Object -First 1)};"
                + "'tmux=';\"home=$HOME\"")
            : ClaudeCommand.loginWrap(script)
        ChatSSH.run(server: server, command: command) { result in
            completion(result.map { out in
                var host = ClaudeHost()
                for line in PowerShell.clean(out).split(separator: "\n") {
                    guard let eq = line.firstIndex(of: "=") else { continue }
                    let value = String(line[line.index(after: eq)...])
                    switch line[..<eq] {
                    case "claude": host.claudePath = value
                    case "version": host.version = value
                    case "tmux": host.tmuxPath = value
                    case "home": host.home = value
                    default: break
                    }
                }
                hosts[key(server)] = host
                return host
            })
        }
    }

    /// Sessions Claude Code has stored on the server, newest first.
    ///
    /// Claude Code keeps one `.jsonl` per session under `~/.claude/projects/`,
    /// in a folder named after the project path with the separators replaced.
    /// That name can't be turned back into a path reliably, so the folder and
    /// the session id are read from inside each file instead.
    static func sessions(_ server: Server,
                         completion: @escaping (Result<[RemoteSession], Error>) -> Void) {
        os(server) { windows in
            guard windows else { posixSessions(server, completion: completion); return }
            ChatSSH.run(server: server, command: windowsSessions) { result in
                completion(result.map { parseSessions(PowerShell.clean($0)) })
            }
        }
    }

    /// The same five columns as the sh version, read with .NET regexes: the
    /// file, its time, and the matches for the folder, the title and the
    /// first message.
    private static let windowsSessions: String = {
        let str = #"([^"\\]|\\.)"#
        return PowerShell.utility(
            "$p=Join-Path $HOME '.claude\\projects';if(-not(Test-Path -LiteralPath $p)){exit 0};"
            + "$e=[datetime]'1970-01-01';"
            + "Get-ChildItem -Path (Join-Path $p '*\\*.jsonl')|Sort-Object LastWriteTimeUtc -Descending|"
            + "Select-Object -First 150|%{$t=[IO.File]::ReadAllText($_.FullName);"
            + "$c=[regex]::Match($t,'\"cwd\":\"\(str)*\"').Value;"
            + "$a=[regex]::Match($t,'\"aiTitle\":\"\(str)*\"','RightToLeft').Value;"
            + "$m=[regex]::Match($t,'\"role\":\"user\",\"content\":(\\[\\{\"type\":\"text\",\"text\":)?\"\(str){0,100}').Value;"
            + "\"{0}`t{1}`t{2}`t{3}`t{4}\" -f ($_.Directory.Name+'/'+$_.Name),"
            + "[long]($_.LastWriteTimeUtc-$e).TotalSeconds,$c,$a,$m}")
    }()

    private static func posixSessions(_ server: Server,
                                      completion: @escaping (Result<[RemoteSession], Error>) -> Void) {
        let str = #"([^"\\]|\\.)"#
        let script = "cd \"$HOME/.claude/projects\" 2>/dev/null || exit 0; "
            + "ls -t */*.jsonl 2>/dev/null | head -n 150 | while IFS= read -r f; do "
            + "m=$(stat -c %Y \"$f\" 2>/dev/null || stat -f %m \"$f\" 2>/dev/null); "
            + "c=$(grep -m1 -oE '\"cwd\":\"\(str)*\"' \"$f\" | head -n 1); "
            + "t=$(grep -oE '\"aiTitle\":\"\(str)*\"' \"$f\" | tail -n 1); "
            + "u=$(grep -m1 -oE '\"role\":\"user\",\"content\":(\\[\\{\"type\":\"text\",\"text\":)?\"\(str){0,100}' \"$f\" | head -n 1); "
            + "printf '%s\\t%s\\t%s\\t%s\\t%s\\n' \"$f\" \"$m\" \"$c\" \"$t\" \"$u\"; "
            + "done"
        ChatSSH.run(server: server, command: "sh -c " + Shell.quote(script)) { result in
            completion(result.map(parseSessions))
        }
    }

    /// Kill chat tmux sessions on the server and delete their folders under
    /// `~/.sshclaude`. With `only`, just those chats; otherwise every one
    /// except `keeping`. Calls back with how many were removed.
    static func cleanUp(_ server: Server, only: [String]? = nil, keeping: [String] = [],
                        completion: @escaping (Result<Int, Error>) -> Void) {
        let ids: (String) -> String = { $0.lowercased().filter { $0.isHexDigit || $0 == "-" } }
        if isWindows(server) {
            let quoted: ([String]) -> String = {
                "@(" + $0.map(ids).filter { !$0.isEmpty }.map(PowerShell.quote)
                    .joined(separator: ",") + ")"
            }
            // the runner of each chat goes first, or its open files keep the
            // folder from being removed; `uploads` is not a chat
            let body = "$r=Join-Path $HOME '.sshclaude';$n=0;$keep=\(quoted(keeping));"
                + (only.map { "$all=\(quoted($0));" }
                    ?? "$all=@(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue|"
                     + "ForEach-Object Name|Where-Object{$_ -ne 'uploads'});")
                + "foreach($id in $all){$d=Join-Path $r $id;"
                + "if($keep -contains $id -or -not(Test-Path -LiteralPath $d -PathType Container)){continue};"
                + "$p=0;try{$p=[int](Get-Content -LiteralPath (Join-Path $d 'pid') -ErrorAction Stop)}catch{};"
                + "if($p -gt 0){$q=Get-CimInstance Win32_Process -Filter \"ProcessId=$p\";"
                + "if($q -and $q.CommandLine -like ('*.sshclaude\\'+$id+'\\run.ps1*'))"
                + "{taskkill /PID $p /T /F 2>&1|Out-Null;Start-Sleep -Milliseconds 300}};"
                + "Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue;$n++};$n"
            ChatSSH.run(server: server, command: PowerShell.utility(body)) { result in
                completion(result.map { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 })
            }
            return
        }
        let keep = keeping.map(ids).joined(separator: " ")
        let list = only.map { $0.map(ids).joined(separator: " ") }
        let script = "\(ClaudeCommand.pathFallback); cd \"$HOME/.sshclaude\" 2>/dev/null || { echo 0; exit 0; }; n=0; "
            + "for id in \(list ?? "*"); do [ -d \"$id\" ] || continue; "
            + "case \" \(keep) \" in *\" $id \"*) continue;; esac; "
            + "tmux kill-session -t \"=sc-$id\" 2>/dev/null; rm -rf -- \"./$id\"; n=$((n+1)); done; echo $n"
        ChatSSH.run(server: server, command: ClaudeCommand.loginWrap(script)) { result in
            completion(result.map { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 })
        }
    }

    static func parseSessions(_ out: String) -> [RemoteSession] {
        out.split(separator: "\n").compactMap { line -> RemoteSession? in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { return nil }
            let id = ((f[0] as NSString).lastPathComponent as NSString).deletingPathExtension
            guard let cwd = jsonString(after: "\"cwd\":", in: f[2]), !cwd.isEmpty else { return nil }
            var title = f.count > 3 ? jsonString(after: "\"aiTitle\":", in: f[3]) ?? "" : ""
            if title.isEmpty, f.count > 4 { title = firstPrompt(f[4]) }
            return RemoteSession(sessionID: id, cwd: cwd,
                                 title: title.isEmpty ? "Untitled session" : chatTitle(from: title),
                                 modified: Date(timeIntervalSince1970: Double(f[1]) ?? 0))
        }
    }

    /// Decode the JSON string that follows `prefix` in a grep match.
    private static func jsonString(after prefix: String, in s: String) -> String? {
        guard let r = s.range(of: prefix) else { return nil }
        let literal = String(s[r.upperBound...])
        guard let d = "[\(literal)]".data(using: .utf8),
              let a = try? JSONSerialization.jsonObject(with: d) as? [String] else { return nil }
        return a.first
    }

    /// The start of the first user message. It was cut at a fixed length, so
    /// the JSON string may end mid-escape; close it and retry a little shorter.
    private static func firstPrompt(_ match: String) -> String {
        guard let r = match.range(of: "\"content\":") else { return "" }
        var literal = String(match[r.upperBound...])
        if let t = literal.range(of: "\"text\":") { literal = String(literal[t.upperBound...]) }
        for drop in 0..<7 {
            let attempt = String(literal.dropLast(drop)) + "\""
            if let d = "[\(attempt)]".data(using: .utf8),
               let a = try? JSONSerialization.jsonObject(with: d) as? [String],
               let s = a.first {
                // system-injected wrappers are not what the user typed
                return s.hasPrefix("<") ? "" : s
            }
        }
        return ""
    }
}
