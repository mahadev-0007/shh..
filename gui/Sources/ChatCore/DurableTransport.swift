import Foundation

#if os(macOS) || os(Linux)

/// Claude Code kept alive by tmux, with the conversation moved through files.
///
/// A pty would corrupt the JSON stream, so nothing ever attaches to the tmux
/// session. It exists only so the process survives a dropped connection:
///
///     ~/.sshclaude/<chat>/in.jsonl    messages, appended by `cat >>`
///     ~/.sshclaude/<chat>/out.jsonl   Claude's stream-json output
///     ~/.sshclaude/<chat>/err.log     its stderr
///
/// Reading is `tail -n +<N> -f out.jsonl`, where N is the next line this app
/// has not seen. Reconnecting therefore picks up exactly where it left off,
/// including everything written while the app was offline or closed.
///
/// On a Windows server a detached PowerShell runner takes the place of tmux
/// (`WindowsDurable`). On a server with neither it quietly behaves like
/// `DirectTransport`.
public final class DurableTransport: ChatTransport {
    public var onLine: ((String) -> Void)?
    public var onStderr: ((String) -> Void)?
    public var onClosed: ((Int32) -> Void)?
    /// The count of lines read from out.jsonl changed; save it.
    public var onProgress: ((Int) -> Void)?
    /// `open` found no running Claude Code and started a new one.
    public var onStartedFresh: (() -> Void)?

    public typealias Utility = (_ command: String, _ input: Data?,
                                _ done: @escaping (Result<String, Error>) -> Void) -> Void

    private let chatID: String
    private let launch: () -> ClaudeLaunch
    private let makeChannel: (String) -> ProcessChannel
    private let utility: Utility

    public private(set) var linesRead: Int
    private var reader: ProcessChannel?
    private var buffer = LineBuffer()
    private var settingUp = false
    private var queued: [String] = []
    private var generation = 0
    /// A kill-session is on its way; an open waits for it.
    private var killing = false
    private var openAfterKill: (() -> Void)?

    /// Set once a server turns out to have no tmux.
    private var direct: DirectTransport?

    public init(chatID: String, linesRead: Int, launch: @escaping () -> ClaudeLaunch,
                makeChannel: @escaping (String) -> ProcessChannel,
                utility: @escaping Utility) {
        self.chatID = chatID.lowercased()
        self.linesRead = linesRead
        self.launch = launch
        self.makeChannel = makeChannel
        self.utility = utility
    }

    public var isOpen: Bool { direct?.isOpen ?? (settingUp || reader?.isRunning == true) }
    /// Only once Claude Code is known to be running there: a server that was
    /// never reached has nothing that could have survived.
    public var survivesDisconnect: Bool { direct == nil && everAttached }
    private var everAttached = false

    private var session: String { "sc-\(chatID)" }
    /// The server runs Windows, where a PowerShell runner stands in for tmux.
    private var windows: Bool { launch().windows }
    private var dir: String { "\"$HOME\"/.sshclaude/\(chatID)" }

    // MARK: - scripts

    /// What runs inside tmux: feed in.jsonl to Claude, collect its output, and
    /// when it exits leave a marker and end the tmux session.
    static func innerScript(chatID: String, launch: ClaudeLaunch) -> String {
        let d = "\"$HOME\"/.sshclaude/\(chatID)"
        return "\(ClaudeCommand.pathFallback); cd -- \(ShellQuote.path(launch.projectDir)) || exit 97; "
            + "k=$(cat \(d)/start 2>/dev/null || echo 1); "
            + "tail -n \"+$k\" -f \(d)/in.jsonl | { "
            + "\(ClaudeCommand.claudeArgs(launch)) >> \(d)/out.jsonl 2> \(d)/err.log; "
            + "printf '{\"type\":\"shh_exit\",\"code\":%s}\\n' \"$?\" >> \(d)/out.jsonl; "
            + "tmux kill-session -t '=sc-\(chatID)' 2>/dev/null; }"
    }

    /// Make the folder, then attach to the tmux session or start it. Prints
    /// `lines=<n>` and `state=<attached|started|none|notmux|nodir|noclaude|error>`.
    static func setupScript(chatID: String, launch: ClaudeLaunch, attachOnly: Bool) -> String {
        let d = "\"$HOME\"/.sshclaude/\(chatID)"
        let inner = ClaudeCommand.loginWrap(innerScript(chatID: chatID, launch: launch))
        var s = "\(ClaudeCommand.pathFallback); "
            + "mkdir -p \(d) && touch \(d)/in.jsonl \(d)/out.jsonl || { echo state=error; exit 0; }; "
            + "printf 'lines=%s\\n' \"$(wc -l < \(d)/out.jsonl | tr -d ' ')\"; "
            + "command -v tmux >/dev/null 2>&1 || { echo state=notmux; exit 0; }; "
            + "if tmux has-session -t '=sc-\(chatID)' 2>/dev/null; then echo state=attached; exit 0; fi; "
        if attachOnly { return s + "echo state=none" }
        s += "cd -- \(ShellQuote.path(launch.projectDir)) 2>/dev/null || { echo state=nodir; exit 0; }; "
            + "command -v claude >/dev/null 2>&1 || { echo state=noclaude; exit 0; }; "
            // the line to start reading input from, fixed before anything can
            // be appended, so a message sent right away is never missed
            + "echo $(( $(wc -l < \(d)/in.jsonl) + 1 )) > \(d)/start; "
            + "tmux new-session -d -s 'sc-\(chatID)' \(ShellQuote.quote(inner)) "
            + "&& echo state=started || echo state=error"
        return s
    }

    private func setup(resume: String?, attachOnly: Bool,
                       _ done: @escaping (_ state: String, _ lines: Int) -> Void) {
        var l = launch()
        l.resume = resume
        let command: String, input: Data?
        if l.windows {
            command = WindowsDurable.stdinCommand
            input = WindowsDurable.stdinPayload(
                WindowsDurable.setupScript(chatID: chatID, launch: l, attachOnly: attachOnly))
        } else {
            command = ClaudeCommand.loginWrap(
                Self.setupScript(chatID: chatID, launch: l, attachOnly: attachOnly))
            input = nil
        }
        utility(command, input) { result in
            switch result {
            case .failure(let e):
                done("unreachable:\(e.localizedDescription)", 0)
            case .success(let out):
                var state = "error", lines = 0
                for line in PowerShell.clean(out).split(separator: "\n") {
                    if line.hasPrefix("state=") { state = String(line.dropFirst(6)) }
                    if line.hasPrefix("lines=") { lines = Int(line.dropFirst(6)) ?? 0 }
                }
                done(state, lines)
            }
        }
    }

    // MARK: - ChatTransport

    public func open(resume: String?) {
        if let direct { direct.open(resume: resume); return }
        // a restart ends the old Claude Code first; starting before that is
        // done would attach to it again, with its old flags
        if killing {
            settingUp = true
            openAfterKill = { [weak self] in self?.open(resume: resume) }
            return
        }
        stopReader()
        settingUp = true
        generation += 1
        let mine = generation
        setup(resume: resume, attachOnly: false) { [weak self] state, lines in
            guard let self, self.generation == mine else { return }
            self.settingUp = false
            switch state {
            case "attached", "started":
                self.startReader(remoteLines: lines)
                self.flush()
                if state == "started" { self.onStartedFresh?() }
            case "notmux":
                self.fallBack(resume: resume)
            case "nodir":
                self.onClosed?(ClaudeCommand.exitNoSuchDir)
            case "noclaude":
                self.onClosed?(ClaudeCommand.exitNoClaude)
            default:
                if state.hasPrefix("unreachable:") {
                    self.onStderr?(String(state.dropFirst(12)))
                    self.onClosed?(255)
                } else {
                    self.onStderr?("Could not start Claude Code in tmux on the server.")
                    self.onClosed?(1)
                }
            }
        }
    }

    public func attachIfRunning(_ done: @escaping (Bool) -> Void) {
        guard direct == nil, !isOpen else { done(isOpen); return }
        // This is only a look. It must not count as "open": a message sent
        // while it is under way has to start Claude Code, not sit in the queue
        // behind a probe that will answer "nothing running". If that happens,
        // open() moves the generation on and this result is dropped.
        generation += 1
        let mine = generation
        setup(resume: nil, attachOnly: true) { [weak self] state, lines in
            guard let self, self.generation == mine else { return }
            if state == "attached" {
                self.startReader(remoteLines: lines)
                done(true)
            } else if state.hasPrefix("unreachable:") {
                // Not "nothing running": we could not look. A chat that has
                // read output before reports a dropped connection instead, so
                // it reconnects and collects what it missed.
                self.onStderr?(String(state.dropFirst(12)))
                if self.linesRead > 0 {
                    self.everAttached = true
                    self.onClosed?(255)
                } else {
                    done(false)
                }
            } else if lines > self.linesRead {
                // Claude Code has gone, but it wrote more than we have read
                self.catchUp(generation: mine) { done(false) }
            } else {
                done(false)
            }
        }
    }

    public func send(_ line: String) {
        if let direct { direct.send(line); return }
        queued.append(line)
        if !settingUp { flush() }
    }

    public func close(endRemote: Bool) {
        if let direct { direct.close(endRemote: endRemote); return }
        generation += 1
        settingUp = false
        queued = []
        openAfterKill = nil
        stopReader()
        if endRemote {
            killing = true
            let kill = windows
                ? WindowsDurable.killCommand(chatID: chatID)
                : ClaudeCommand.loginWrap(
                    "\(ClaudeCommand.pathFallback); tmux kill-session -t '=\(session)' 2>/dev/null; true")
            utility(kill, nil) { [weak self] _ in
                guard let self else { return }
                self.killing = false
                let next = self.openAfterKill
                self.openAfterKill = nil
                next?()
            }
        }
    }

    // MARK: - plumbing

    /// Append queued lines to in.jsonl, in order, in one round trip.
    private func flush() {
        guard !queued.isEmpty else { return }
        let lines = queued
        queued = []
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let append = windows ? WindowsDurable.appendCommand(chatID: chatID)
                             : "cat >> \(dir)/in.jsonl"
        utility(append, data) { [weak self] result in
            guard let self, case .failure(let e) = result else { return }
            // keep them for the reconnect, and report the drop
            self.queued = lines + self.queued
            self.onStderr?(e.localizedDescription)
            self.stopReader()
            self.onClosed?(255)
        }
    }

    private func startReader(remoteLines: Int) {
        everAttached = true
        // fewer lines there than we have read means the folder was cleaned up
        // and recreated; start from what exists now
        if remoteLines < linesRead {
            linesRead = remoteLines
            onProgress?(linesRead)
        }
        buffer = LineBuffer()
        let c = makeChannel(windows
            ? WindowsDurable.readCommand(chatID: chatID, fromLine: linesRead + 1, follow: true)
            : "tail -n +\(linesRead + 1) -f \(dir)/out.jsonl")
        c.onStdout = { [weak self, weak c] data in
            guard let self, self.reader === c else { return }
            for line in self.buffer.append(data) { self.consume(line) }
        }
        c.onStderr = { [weak self, weak c] data in
            guard let self, self.reader === c else { return }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(separator: "\n") { self.onStderr?(String(line)) }
        }
        c.onExit = { [weak self, weak c] code in
            guard let self, self.reader === c else { return }
            self.reader = nil
            // The reader is `tail -f`: it never ends by itself, so whatever its
            // exit status, this is the connection going away. Claude Code
            // ending is reported by the marker line instead.
            _ = code
            self.onClosed?(255)
        }
        reader = c
        do { try c.start(); c.closeInput() } catch {
            reader = nil
            onStderr?("Could not start ssh: \(error.localizedDescription)")
            onClosed?(127)
        }
    }

    /// Read what is left in out.jsonl once, without following it. For when
    /// Claude Code is no longer running but wrote more than was read.
    private func catchUp(generation mine: Int, _ done: @escaping () -> Void) {
        let tail = windows
            ? WindowsDurable.readCommand(chatID: chatID, fromLine: linesRead + 1, follow: false)
            : "tail -n +\(linesRead + 1) \(dir)/out.jsonl"
        utility(tail, nil) { [weak self] result in
            guard let self, self.generation == mine else { return }
            if case .success(let text) = result {
                // the last piece is either empty or a line still being written
                var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                if !lines.isEmpty { lines.removeLast() }
                for line in lines {
                    self.linesRead += 1
                    self.onProgress?(self.linesRead)
                    if line.isEmpty || line.hasPrefix("{\"type\":\"shh_exit\"") { continue }
                    self.onLine?(String(line))
                }
            }
            done()
        }
    }

    private func consume(_ line: String) {
        linesRead += 1
        onProgress?(linesRead)
        guard !line.isEmpty else { return }
        if line.hasPrefix("{\"type\":\"shh_exit\"") {
            claudeExited(code: Self.exitCode(inMarker: line))
            return
        }
        onLine?(line)
    }

    static func exitCode(inMarker line: String) -> Int32 {
        guard let d = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let code = o["code"] as? Int else { return 1 }
        return Int32(code)
    }

    /// Claude Code itself ended inside tmux. Fetch why, then report it.
    private func claudeExited(code: Int32) {
        stopReader()
        guard code != 0 else { onClosed?(0); return }
        let tail = windows ? WindowsDurable.errorTailCommand(chatID: chatID)
                           : "tail -n 4 \(dir)/err.log 2>/dev/null"
        utility(tail, nil) { [weak self] result in
            if case .success(let text) = result {
                for line in PowerShell.clean(text).split(separator: "\n") {
                    self?.onStderr?(String(line))
                }
            }
            self?.onClosed?(code)
        }
    }

    private func stopReader() {
        guard let r = reader else { return }
        reader = nil
        r.terminate()
    }

    private func fallBack(resume: String?) {
        let d = DirectTransport(launch: launch, makeChannel: makeChannel)
        d.onLine = { [weak self] in self?.onLine?($0) }
        d.onStderr = { [weak self] in self?.onStderr?($0) }
        d.onClosed = { [weak self] in self?.onClosed?($0) }
        direct = d
        d.open(resume: resume)
        let lines = queued
        queued = []
        lines.forEach(d.send)
    }

    /// For tests and the development autopilot: lose the connection now.
    public func simulateDrop() {
        guard let r = reader else { return }
        r.terminate()
    }
}

#endif
