import Foundation

#if os(macOS) || os(Linux)

/// A child process with streaming stdout and stderr and a stdin that stays
/// open. Over SSH this is one exec channel: `ssh -S <socket> host <command>`.
public final class ProcessChannel {
    public var onStdout: ((Data) -> Void)?
    public var onStderr: ((Data) -> Void)?
    /// Called once, after the last byte of output has been delivered.
    public var onExit: ((Int32) -> Void)?

    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let queue: DispatchQueue
    private var started = false
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    public init(executable: String, arguments: [String],
                environment: [String: String]? = nil, queue: DispatchQueue = .main) {
        // writing to a channel whose far end has gone must be an error, not a
        // signal that kills the app
        _ = Self.ignoreSIGPIPE
        self.queue = queue
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
    }

    public var isRunning: Bool { started && process.isRunning }

    public func start() throws {
        let done = DispatchGroup()
        for (pipe, isErr) in [(stdout, false), (stderr, true)] {
            done.enter()
            pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let data = h.availableData
                if data.isEmpty {
                    h.readabilityHandler = nil
                    done.leave()
                    return
                }
                self?.queue.async {
                    if isErr { self?.onStderr?(data) } else { self?.onStdout?(data) }
                }
            }
        }
        done.enter()
        process.terminationHandler = { _ in done.leave() }
        try process.run()
        started = true
        // exit is reported only after both pipes hit end of file, on the same
        // serial queue as the data, so no output can arrive after it
        done.notify(queue: queue) { [weak self] in
            guard let self else { return }
            self.onExit?(self.process.terminationStatus)
        }
    }

    /// Returns false when the far end is gone.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        guard isRunning else { return false }
        do {
            try stdin.fileHandleForWriting.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    /// End of input. A well-behaved remote command finishes and exits.
    public func closeInput() {
        try? stdin.fileHandleForWriting.close()
    }

    public func terminate() {
        guard isRunning else { return }
        process.terminate()
    }
}

/// How lines reach Claude Code and come back. One implementation holds an exec
/// channel open; another keeps Claude in tmux and moves lines through files.
public protocol ChatTransport: AnyObject {
    var onLine: ((String) -> Void)? { get set }
    var onStderr: ((String) -> Void)? { get set }
    /// The stream ended. The code is the channel's exit status.
    var onClosed: ((Int32) -> Void)? { get set }
    var isOpen: Bool { get }
    /// Start Claude Code (resuming a session if given), or attach to one that
    /// is already running.
    func open(resume: String?)
    func send(_ line: String)
    /// Drop the connection. With `endRemote`, also stop Claude on the server.
    func close(endRemote: Bool)
    /// True when Claude Code keeps running on the server after the connection
    /// is lost, so a turn in progress is still in progress.
    var survivesDisconnect: Bool { get }
    /// Attach to Claude Code if it is already running, without starting it.
    func attachIfRunning(_ done: @escaping (Bool) -> Void)
}

public extension ChatTransport {
    var survivesDisconnect: Bool { false }
    func attachIfRunning(_ done: @escaping (Bool) -> Void) { done(isOpen) }
}

/// Claude Code on an exec channel: stdin and stdout are the conversation.
public final class DirectTransport: ChatTransport {
    public var onLine: ((String) -> Void)?
    public var onStderr: ((String) -> Void)?
    public var onClosed: ((Int32) -> Void)?

    private let makeChannel: (String) -> ProcessChannel
    private let launch: () -> ClaudeLaunch
    private var channel: ProcessChannel?
    private var out = LineBuffer(), err = LineBuffer()

    /// - Parameters:
    ///   - launch: read at every open, so a changed permission preset applies
    ///     to the next start.
    ///   - makeChannel: turns a remote command line into a channel.
    public init(launch: @escaping () -> ClaudeLaunch,
                makeChannel: @escaping (String) -> ProcessChannel) {
        self.launch = launch
        self.makeChannel = makeChannel
    }

    public var isOpen: Bool { channel?.isRunning ?? false }

    public func open(resume: String?) {
        close(endRemote: true)
        var l = launch()
        l.resume = resume
        let c = makeChannel(ClaudeCommand.launchCommand(l))
        out = LineBuffer(); err = LineBuffer()
        c.onStdout = { [weak self, weak c] data in
            guard let self, self.channel === c else { return }
            for line in self.out.append(data) where !line.isEmpty { self.onLine?(line) }
        }
        c.onStderr = { [weak self, weak c] data in
            guard let self, self.channel === c else { return }
            for line in self.err.append(data) where !line.isEmpty { self.onStderr?(line) }
        }
        c.onExit = { [weak self, weak c] code in
            guard let self, self.channel === c else { return }
            if let rest = self.out.flush(), !rest.isEmpty { self.onLine?(rest) }
            if let rest = self.err.flush(), !rest.isEmpty { self.onStderr?(rest) }
            self.channel = nil
            self.onClosed?(code)
        }
        channel = c
        do { try c.start() } catch {
            channel = nil
            onStderr?("Could not start ssh: \(error.localizedDescription)")
            onClosed?(127)
        }
    }

    public func send(_ line: String) {
        channel?.write(Data((line + "\n").utf8))
    }

    public func close(endRemote: Bool) {
        guard let c = channel else { return }
        // forget it first, so its exit isn't reported as a disconnect
        channel = nil
        c.terminate()
    }
}

#endif

/// One chat: a transcript, a transport, and the rules between them.
///
/// Everything here runs on the queue it was created with (the main queue in
/// the app), including the transport's callbacks.
public final class ChatEngine {
    public enum State: Equatable {
        /// Nothing running. The next message starts Claude Code.
        case idle
        /// Claude Code is running and waiting for a message.
        case ready
        case working
        /// The channel died. `reconnect()` resumes the session.
        case disconnected(String)
    }

    public private(set) var transcript: Transcript
    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onState?(state) } }
    }
    public var sessionID: String? { transcript.sessionID ?? knownSessionID }

    public var onChanges: (([Transcript.Change]) -> Void)?
    public var onState: ((State) -> Void)?
    /// A new session id arrived; save it for resume.
    public var onSessionID: ((String) -> Void)?
    /// Every raw line, for the debug pane. `malformed` lines did not parse.
    public var onRawLine: ((ChatLog.Direction, String, _ malformed: Bool) -> Void)?
    /// A turn finished (true) or failed (false).
    public var onTurnEnd: ((Bool) -> Void)?
    /// The same moment, for the chat's owner (onTurnEnd is free for callers).
    public var onTurnDone: ((Bool) -> Void)?
    /// The list of agents and background commands changed.
    public var onTasks: (() -> Void)?
    /// Called for each line read from the transport, after it is applied.
    public var onLineConsumed: (() -> Void)?

    private let transport: ChatTransport
    private let log: ChatLog?
    private let queue: DispatchQueue
    private var knownSessionID: String?
    private var turn = 0
    private var interruptSent = false
    private var recentStderr: [String] = []
    private var requestCounter = 0
    /// A turn was running when a durable connection dropped.
    private var turnOutlivedDrop = false

    /// How long an interrupt gets to end the turn before the channel is closed
    /// and restarted instead.
    public var interruptGrace: TimeInterval = 5

    public init(transport: ChatTransport, log: ChatLog? = nil, resume sessionID: String? = nil,
                transcript: Transcript = Transcript(), queue: DispatchQueue = .main) {
        self.transport = transport
        self.log = log
        self.queue = queue
        self.knownSessionID = sessionID
        self.transcript = transcript
        transport.onLine = { [weak self] in self?.received($0) }
        transport.onStderr = { [weak self] in self?.stderr($0) }
        transport.onClosed = { [weak self] in self?.closed($0) }
    }

    // MARK: - commands

    /// Start Claude Code now instead of on the first message. With a transport
    /// that outlives the app, this is what re-attaches to a running turn.
    public func connect() {
        guard !transport.isOpen else { return }
        recentStderr = []
        transport.open(resume: sessionID)
        if state != .working { state = .ready }
    }

    public func send(_ text: String) {
        guard state != .working else { return }
        if !transport.isOpen {
            recentStderr = []
            transport.open(resume: sessionID)
        }
        let line = ClaudeCommand.userLine(text)
        note(.sent, line)
        transport.send(line)
        turn += 1
        interruptSent = false
        awaitingOutlivedTurn = false
        emit([transcript.addUser(text)])
        state = .working
    }

    /// Hand Claude a message while it is working, without stopping anything.
    /// Claude Code reads it at its next step and carries on with it in mind;
    /// agents and background tasks keep running. False when no turn is under
    /// way to receive it.
    @discardableResult
    public func steer(_ text: String) -> Bool {
        guard state == .working, transport.isOpen else { return false }
        let line = ClaudeCommand.userLine(text)
        note(.sent, line)
        transport.send(line)
        emit([transcript.addUser(text)])
        return true
    }

    /// Change the permission mode of the running Claude Code at once, even
    /// mid-turn. False when nothing is running; the next start reads it then.
    @discardableResult
    public func switchMode(_ preset: PermissionPreset) -> Bool {
        sendControl { ClaudeCommand.setModeLine(requestID: "mode-\($0)", preset: preset) }
    }

    /// Change the model of the running Claude Code at once. False when
    /// nothing is running.
    @discardableResult
    public func switchModel(_ model: String?) -> Bool {
        sendControl { ClaudeCommand.setModelLine(requestID: "model-\($0)", model: model) }
    }

    private func sendControl(_ line: (Int) -> String) -> Bool {
        guard state == .ready || state == .working else { return false }
        requestCounter += 1
        let l = line(requestCounter)
        note(.sent, l)
        transport.send(l)
        return true
    }

    /// Interrupt the running turn but keep the session.
    public func stop() {
        guard state == .working, !interruptSent else { return }
        interruptSent = true
        requestCounter += 1
        let line = ClaudeCommand.interruptLine(requestID: "stop-\(requestCounter)")
        note(.sent, line)
        transport.send(line)

        // Not every version honours the interrupt. If the turn is still going
        // after the grace period, close the channel; the next message resumes.
        // That ends Claude Code and every agent and background task with it,
        // so a Claude Code that has said it is stopping gets far longer.
        let stopID = "stop-\(requestCounter)"
        endIfStillWorking(turn: turn, stopID: stopID, after: interruptGrace, final: false)
    }

    /// Stop requests Claude Code has acknowledged.
    private var acknowledgedStops: Set<String> = []
    /// How long an acknowledged interrupt gets on top of the grace period.
    public var acknowledgedGrace: TimeInterval = 60

    private func endIfStillWorking(turn thisTurn: Int, stopID: String,
                                   after delay: TimeInterval, final: Bool) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.turn == thisTurn, self.state == .working else { return }
            if !final, self.acknowledgedStops.contains(stopID) {
                self.endIfStillWorking(turn: thisTurn, stopID: stopID,
                                       after: self.acknowledgedGrace, final: true)
                return
            }
            self.transport.close(endRemote: true)
            self.emit(self.transcript.endTurn() + [self.transcript.addNotice("Stopped.")])
            self.state = .idle
            self.onTurnEnd?(false); self.onTurnDone?(false)
        }
    }

    /// Restart after a disconnect, resuming the same session.
    public func reconnect() {
        guard case .disconnected = state else { return }
        recentStderr = []
        transport.open(resume: sessionID)
        // with a durable transport the turn carried on without us; its output
        // is about to arrive, result line included
        state = turnOutlivedDrop ? .working : .ready
        awaitingOutlivedTurn = turnOutlivedDrop
        turnOutlivedDrop = false
    }
    /// Reconnected expecting the rest of a turn that ran on without us.
    private var awaitingOutlivedTurn = false

    /// The transport found Claude Code gone and started it again. A turn we
    /// were waiting on will never finish; say so instead of waiting forever.
    public func remoteStartedFresh() {
        guard awaitingOutlivedTurn, state == .working else { return }
        awaitingOutlivedTurn = false
        emit(transcript.endTurn() + [transcript.addNotice(
            "Claude Code was no longer running on the server, so that turn did not "
            + "finish. Anything it had written is shown above.", isError: true)])
        state = .ready
        onTurnEnd?(false); onTurnDone?(false)
    }

    /// For a chat reopened from its log: if Claude Code is still running on
    /// the server, attach and carry on; if not, close off whatever turn the
    /// log left open.
    public func resumeIfRunning() {
        transport.attachIfRunning { [weak self] running in
            guard let self else { return }
            if running {
                if self.state == .idle {
                    self.state = self.transcript.turnActive ? .working : .ready
                }
            } else {
                self.emit(self.transcript.endTurn())
            }
        }
    }

    /// Restart Claude Code with whatever the launch settings are now.
    public func restart() {
        transport.close(endRemote: true)
        emit(transcript.endTurn())
        state = .idle
    }

    /// Close the chat. `endRemote` also stops Claude Code on the server when
    /// the transport would otherwise leave it running.
    public func shutdown(endRemote: Bool = true) {
        transport.close(endRemote: endRemote)
        state = .idle
    }

    /// Called when Claude Code starts waiting on the user.
    public var onPrompt: ((PromptCard) -> Void)?

    /// Answer a permission request or a set of questions.
    /// - Parameters:
    ///   - always: keep allowing this for the rest of the session
    ///   - answers: for questions, each one's text and the answer chosen
    public func answerPrompt(id: String, allow: Bool, always: Bool = false,
                             answers: [(question: String, answer: String)]? = nil,
                             message: String? = nil) {
        guard let card = transcript.prompt(id: id), card.status == .pending else { return }
        let line = ClaudeCommand.promptResponse(
            requestID: id, allow: allow, input: card.input, answers: answers,
            rule: always ? card.rule : nil, message: message)
        note(.sent, line)
        transport.send(line)
        let status: PromptCard.Status = !allow ? .denied : (answers != nil ? .answered : .allowed)
        let text = answers.map(ClaudeCommand.answerSummary) ?? (always ? "always" : "")
        if let c = transcript.resolvePrompt(id: id, status: status, answer: text) { emit([c]) }
    }

    /// Add something to the list that didn't come from Claude.
    public func addReply(_ text: String) {
        emit([transcript.addReply(text)])
    }

    public func addNotice(_ text: String, isError: Bool = false) {
        emit([transcript.addNotice(text, isError: isError)])
    }

    public func addShell(_ card: ShellCard) {
        emit([transcript.addShell(card)])
    }

    public func updateShell(id: String, _ body: (inout ShellCard) -> Void) {
        if let c = transcript.updateShell(id: id, body) { emit([c]) }
    }

    /// Write a finished shell card to the log so it survives a restart.
    public func logShell(_ card: ShellCard) {
        log?.append(.shell, ShellCardCodec.encode(card))
    }

    // MARK: - transport events

    private func received(_ line: String) {
        defer { onLineConsumed?() }
        let event: StreamEvent
        do { event = try StreamEvent.parse(line) } catch {
            // logged, shown in the debug pane, and otherwise ignored
            log?.append(.received, line)
            onRawLine?(.received, line, true)
            return
        }
        if let kept = ChatLog.slim(line) { log?.append(.received, kept) }
        onRawLine?(.received, line, false)

        // Claude Code can start a turn by itself, when a background agent
        // reports back; it is a turn like any other
        if case .messageStart = event, state == .ready || state == .idle {
            turn += 1
            interruptSent = false
            transcript.beginTurn()
            state = .working
        }
        let before = transcript.sessionID
        let changes = transcript.apply(event)
        reportTasks()
        if let sid = transcript.sessionID, sid != before || sid != knownSessionID {
            knownSessionID = sid
            onSessionID?(sid)
        }
        if case .result(let r) = event {
            awaitingOutlivedTurn = false
            emit(changes)
            interruptSent = false
            if state == .working { state = transport.isOpen ? .ready : .idle }
            onTurnEnd?(!r.isError)
            onTurnDone?(!r.isError)
            return
        }
        emit(changes)
        if case .controlResponse(let id, let ok) = event, ok, id.hasPrefix("stop-") {
            acknowledgedStops.insert(id)
        }
        if case .unsupportedRequest(let id, _) = event {
            let reply = ClaudeCommand.unsupportedResponse(requestID: id)
            note(.sent, reply)
            transport.send(reply)
        }
        if case .promptRequest(let r) = event, let card = transcript.prompt(id: r.requestID),
           card.status == .pending {
            onPrompt?(card)
        }
    }

    private func stderr(_ line: String) {
        note(.note, line)
        recentStderr.append(line)
        if recentStderr.count > 12 { recentStderr.removeFirst() }
    }

    private func closed(_ code: Int32) {
        let wasWorking = state == .working
        if code == 255 && transport.survivesDisconnect {
            // only the connection is gone; Claude Code is still working
            let message = Self.explain(exit: code, stderr: recentStderr)
            note(.note, "connection lost; Claude Code keeps running on the server")
            // also a chat reopened mid-turn that could not reach the server yet
            turnOutlivedDrop = wasWorking || transcript.turnActive
            state = .disconnected(message)
            return
        }
        emit(transcript.endTurn())
        let message = Self.explain(exit: code, stderr: recentStderr)
        note(.note, "channel closed (exit \(code))")
        if code == 0 && !wasWorking {
            // Claude Code finished cleanly; the next message starts it again
            state = .idle
            return
        }
        emit([transcript.addNotice(message, isError: true)])
        state = .disconnected(message)
        if wasWorking { onTurnEnd?(false); onTurnDone?(false) }
    }

    private func note(_ direction: ChatLog.Direction, _ line: String) {
        log?.append(direction, line)
        onRawLine?(direction, line, false)
    }

    private var reportedTasks = 0
    private func reportTasks() {
        guard transcript.tasksVersion != reportedTasks else { return }
        reportedTasks = transcript.tasksVersion
        onTasks?()
    }

    private func emit(_ changes: [Transcript.Change]) {
        reportTasks()
        if !changes.isEmpty { onChanges?(changes) }
    }

    static func explain(exit code: Int32, stderr: [String]) -> String {
        // a Windows server can't return the code itself, so it writes it down
        var code = code
        if let line = stderr.last(where: { $0.hasPrefix(ClaudeCommand.exitMarker) }),
           let c = Int32(line.dropFirst(ClaudeCommand.exitMarker.count)
                             .trimmingCharacters(in: .whitespaces)) { code = c }
        let stderr = stderr.filter { !$0.hasPrefix(ClaudeCommand.exitMarker) }
        switch code {
        case ClaudeCommand.exitNoSuchDir:
            return "That folder doesn't exist on the server."
        case ClaudeCommand.exitNoClaude:
            return "Claude Code isn't installed on this server, or isn't on the PATH "
                 + "of a login shell."
        case 255:
            let detail = stderr.last.map { " (\($0))" } ?? ""
            return "Disconnected from the server\(detail)."
        default:
            if stderr.contains(where: { $0.contains("cannot be used with root/sudo") }) {
                return "Full trust can't be used here: this server is logged in as root, and "
                     + "Claude Code refuses to skip its permission checks for root. "
                     + "Choose Auto in the permissions menu below instead."
            }
            // the same line over and over says nothing more than once
            var seen = Set<String>()
            let tail = stderr.suffix(4).filter { seen.insert($0).inserted }.joined(separator: "\n")
            return tail.isEmpty ? "Claude Code exited (code \(code))."
                                : "Claude Code exited (code \(code)):\n\(tail)"
        }
    }
}
