import AppKit
import ChatCore

extension Notification.Name {
    /// The set of chats, or one chat's title or state, changed.
    static let chatsChanged = Notification.Name("sshm.chatsChanged")
    /// A different chat, or the new-chat screen, should be on screen.
    static let chatSelectionChanged = Notification.Name("sshm.chatSelectionChanged")
}

/// One open chat: its engine, its saved record, and the shell commands run
/// from its input bar. Lives as long as the chat is open, whichever page is on
/// screen, so leaving the chat page never interrupts Claude.
final class ChatController {
    let server: Server
    private(set) var record: ChatRecord
    let engine: ChatEngine
    let logURL: URL

    private let store: ChatStore
    private var shells: [String: ProcessChannel] = [:]
    /// Remote process ids of running shell commands, by card id.
    private var shellPIDs: [String: String] = [:]
    /// True when this chat's Claude Code runs in tmux and outlives the app.
    let durable: Bool
    private var saveLines: DispatchWorkItem?
    private var retries = 0
    private var retryWork: DispatchWorkItem?
    private var shellCounter = 0
    private(set) var host: ClaudeHost?

    /// The chat screen. Built once and kept, so scroll position and a
    /// half-typed message survive navigating away.
    private(set) var view: ChatView!

    var title: String { record.title }
    var projectDir: String { record.projectDir }
    var serverTitle: String {
        AppModel.shared.serverVM(slug: server.name)?.title ?? server.name
    }
    var accent: NSColor {
        AppModel.shared.serverVM(slug: server.name)?.accent ?? Ink.accent
    }

    var preset: PermissionPreset {
        store.workspace(server: server.name, projectDir: record.projectDir).preset
    }

    var shellHistory: [String] {
        store.workspace(server: server.name, projectDir: record.projectDir).shellHistory
    }

    init(server: Server, record: ChatRecord, store: ChatStore) {
        self.server = server
        self.record = record
        self.store = store
        self.logURL = store.logURL(chatID: record.id)

        let log = ChatLog(url: logURL)
        let dir = record.projectDir
        let slug = server.name
        let launch: () -> ClaudeLaunch = { [store] in
            ClaudeLaunch(projectDir: dir,
                         preset: store.workspace(server: slug, projectDir: dir).preset,
                         model: ChatDev.model
                            ?? store.workspace(server: slug, projectDir: dir).model,
                         // read at every start, by which time it is known
                         windows: RemoteClaude.isWindows(server))
        }
        let makeChannel: (String) -> ProcessChannel = {
            ChatSSH.channel(server: server, command: $0)
        }
        // With durable sessions on, Claude Code runs inside tmux on the server
        // (under a detached runner on Windows) and survives a dropped connection. A chat keeps whichever mode it
        // was created in, so its saved line count stays meaningful.
        // A Windows chat that has never read a line was direct only because
        // Windows chats could not be kept alive yet, so it follows the setting.
        let saved = RemoteClaude.isWindows(server) && record.remoteLines == nil
            ? nil : record.durable
        durable = saved ?? AppModel.shared.settings.durableSessions
        let transport: ChatTransport
        var durableTransport: DurableTransport?
        if durable {
            let t = DurableTransport(
                chatID: record.id, linesRead: record.remoteLines ?? 0,
                launch: launch, makeChannel: makeChannel,
                utility: { command, input, done in
                    ChatSSH.run(server: server, command: command, input: input, completion: done)
                })
            durableTransport = t
            transport = t
        } else {
            transport = DirectTransport(launch: launch, makeChannel: makeChannel)
        }
        // a chat that was open before comes back with its messages
        engine = ChatEngine(transport: transport, log: log, resume: record.sessionID,
                            transcript: log.replay(endTurn: !durable))
        self.record.durable = durable
        durableTransport?.onProgress = { [weak self] n in self?.linesRead(n) }
        durableTransport?.onStartedFresh = { [weak self] in self?.engine.remoteStartedFresh() }
        // coming back to the app is a good moment to try a lost connection again
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, case .disconnected = self.engine.state else { return }
            self.retries = min(self.retries, 1)
            self.scheduleReconnect()
        }
        self.durableTransport = durableTransport

        engine.onSessionID = { [weak self] sid in
            self?.updateRecord { $0.sessionID = sid }
        }
        view = ChatView(controller: self)
        engine.onPrompt = { [weak self] card in self?.prompted(card) }
        engine.onTurnDone = { [weak self] ok in self?.turnDone(ok) }
        checkHost()
        // if Claude Code is still running from last time, pick up its output
        // (a chat that has never read a line has nothing to pick up)
        if durable, record.remoteLines != nil { engine.resumeIfRunning() }
    }

    private weak var durableTransport: DurableTransport?
    private var activeObserver: NSObjectProtocol?
    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    /// Development only: lose the connection as a network drop would.
    func simulateDrop() { durableTransport?.simulateDrop() }

    /// Remember how far into out.jsonl we have read. It changes with every
    /// line, so it is saved at most twice a second.
    private func linesRead(_ n: Int) {
        record.remoteLines = n
        retries = 0
        guard saveLines == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.saveLines = nil
            self.store.save(self.record)
        }
        saveLines = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// A durable chat reconnects by itself: nothing is lost by trying, since
    /// reading resumes from the last line seen.
    private func scheduleReconnect() {
        retryWork?.cancel()
        guard durable, AppModel.shared.settings.autoReconnect,
              case .disconnected = engine.state else { return }
        // Each try is a new connection, and a server that sees too many in a
        // row starts refusing them. Slow down, then leave it to the Reconnect
        // button.
        let waits: [Double] = [2, 5, 10, 20, 30, 60, 60, 60]
        guard retries < waits.count else { return }
        let wait = waits[retries]
        retries += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .disconnected = self.engine.state else { return }
            if NetworkWatch.shared.isOnline {
                self.engine.reconnect()
            } else {
                NetworkWatch.shared.onceOnline { [weak self] in self?.scheduleReconnect() }
            }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The view tells us when the engine's state moves, so lists elsewhere
    /// can show which chats are busy.
    func stateChanged() {
        wasBusy = isBusy
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
        if case .disconnected = engine.state { scheduleReconnect() }
    }

    /// Claude is answering, or agents and commands it started are still going.
    var isBusy: Bool {
        engine.state == .working
            || (engine.state == .ready && engine.transcript.tasks.contains { $0.status == .running })
    }
    private var wasBusy = false

    /// Background agents finishing changes the list's spinner without any
    /// change of state; tell the list only when it flips.
    func busyMayHaveChanged() {
        guard isBusy != wasBusy else { return }
        wasBusy = isBusy
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
    }

    func rename(_ title: String) {
        updateRecord { $0.title = title }
        view.refreshHeader()
    }

    private func updateRecord(_ body: (inout ChatRecord) -> Void) {
        body(&record)
        store.save(record)
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
    }

    /// Confirm Claude Code is there before the first message needs it.
    private func checkHost() {
        RemoteClaude.check(server) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let host):
                self.host = host
                if !host.hasClaude {
                    self.engine.addNotice(
                        "Claude Code isn't on the PATH of a login shell on \(self.serverTitle). "
                        + "Install it there and sign in (run `claude` once in a terminal), "
                        + "then send a message.", isError: true)
                }
            case .failure(let e):
                self.engine.addNotice("Couldn't reach \(self.serverTitle): "
                                      + e.localizedDescription, isError: true)
            }
            self.view.refreshHeader()
        }
    }

    // MARK: - input

    /// Whatever was typed in the input bar. `!` means a shell command.
    func submit(_ raw: String, attachments: [URL] = []) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !attachments.isEmpty, !text.hasPrefix("!") {
            sendWithAttachments(text, attachments)
            return
        }
        guard !text.isEmpty else { return }
        if text.hasPrefix("!") {
            let command = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !command.isEmpty { runShell(command) }
            return
        }
        if text.hasPrefix("/"), runHere(text) { return }
        sendToClaude(text)
    }

    // MARK: - slash commands

    /// Commands that only work in Claude Code's own terminal screen, done by
    /// the app instead, and ones the app has to know about. True when handled
    /// here; everything else goes to Claude Code, which runs it.
    private func runHere(_ text: String) -> Bool {
        let parts = text.split(separator: " ", maxSplits: 1)
        let name = parts[0].dropFirst().lowercased()
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch name {
        case "help":
            engine.addReply(helpText())
        case "status":
            engine.addReply(statusText())
        case "permissions":
            view.openPresetMenu()
        case "model":
            // a name switches through the picker's path, so the chip follows
            if arg.isEmpty { view.openModelMenu() } else { setModel(arg == "default" ? nil : arg) }
        case "resume":
            view.openResumeMenu()
        case "export":
            view.exportConversation()
        case "memory":
            showMemory()
        case "rename", "name":
            // Claude Code names its session; the chat list shows the same name
            if !arg.isEmpty { rename(arg) }
            return false
        default:
            return false
        }
        return true
    }

    /// Commands done here, for /help.
    static let appCommands: [(name: String, detail: String)] = [
        ("help", "This list"),
        ("status", "Server, folder, session, model and permissions of this chat"),
        ("model", "Choose the model, or /model <name>"),
        ("permissions", "Choose what Claude may do without asking"),
        ("resume", "Open an earlier Claude session from this server"),
        ("export", "Save this conversation as a Markdown file"),
        ("memory", "Show the CLAUDE.md files Claude reads here"),
    ]

    private func helpText() -> String {
        var lines = ["**Commands**", ""]
        lines += Self.appCommands.map { "- `/\($0.name)` — \($0.detail)" }
        let claude = ChatServerInfo.shared.commands(server)
            .filter { c in !Self.appCommands.contains { $0.name == c.name } }
        let builtin = claude.filter(\.builtin)
        if !builtin.isEmpty {
            lines += ["", "**Claude Code**", ""]
            lines += builtin.map { c in
                "- `/\(c.name)\(c.argument.isEmpty ? "" : " " + c.argument)` — \(c.detail)"
            }
        }
        let skills = claude.count - builtin.count
        if skills > 0 {
            lines += ["", "Plus \(skills) skill and plugin command\(skills == 1 ? "" : "s"). "
                      + "Type / to see them all."]
        }
        lines += ["", "`!command` runs a shell command in the project folder."]
        return lines.joined(separator: "\n")
    }

    private func statusText() -> String {
        let state: String
        switch engine.state {
        case .idle: state = "Not running"
        case .ready: state = "Connected"
        case .working: state = "Working"
        case .disconnected(let why): state = "Disconnected (\(why))"
        }
        var rows: [(String, String)] = [
            ("Server", "\(serverTitle) (\(server.user)@\(server.host))"),
            ("Folder", record.projectDir),
            ("Session", engine.sessionID ?? "Not started yet"),
            ("Model", ChatModel.label(model, in: ChatServerInfo.shared.models(server))),
            ("Permissions", preset.label),
            ("Claude Code", state),
        ]
        if let v = host?.version, !v.isEmpty { rows.append(("Version", v)) }
        return "**Status**\n\n" + rows.map { "- **\($0.0):** \($0.1)" }.joined(separator: "\n")
    }

    /// The memory files Claude Code loads for this folder. Changing them is
    /// a job for Claude ("add to CLAUDE.md: …") or the terminal.
    private func showMemory() {
        let windows = RemoteClaude.isWindows(server)
        let dir = ShellQuote.path(record.projectDir)
        let windowsCommand = PowerShell.utility(
            "$d=\(PowerShell.pathExpr(record.projectDir));"
            + "foreach($f in @((Join-Path $HOME '.claude\\CLAUDE.md'),(Join-Path $d 'CLAUDE.md'),"
            + "(Join-Path $d 'CLAUDE.local.md'))){if(Test-Path -LiteralPath $f -PathType Leaf){"
            + "$t=[IO.File]::ReadAllText($f);if($t.Length -gt 20000){$t=$t.Substring(0,20000)};"
            + "[Console]::Out.Write([string][char]1+$f+\"`n\"+$t+\"`n\")}}")
        let script = "for f in \"$HOME/.claude/CLAUDE.md\" \(dir)/CLAUDE.md \(dir)/CLAUDE.local.md; do "
            + "[ -f \"$f\" ] && { printf '\\001%s\\n' \"$f\"; head -c 20000 \"$f\"; echo; }; done; true"
        ChatSSH.run(server: server,
                    command: windows ? windowsCommand : ClaudeCommand.loginWrap(script)) {
            [weak self] result in
            guard let self else { return }
            guard case .success(let raw) = result else {
                self.engine.addNotice("Couldn't read the memory files.", isError: true); return
            }
            let out = PowerShell.clean(raw)
            let files = out.components(separatedBy: "\u{1}").filter { !$0.isEmpty }
            guard !files.isEmpty else {
                self.engine.addReply("No CLAUDE.md here yet. Ask Claude to create one, "
                                     + "or run `/init` to have it write one for this project.")
                return
            }
            let parts = files.map { f -> String in
                let lines = f.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                let body = lines.count > 1 ? String(lines[1]) : ""
                return "**\(lines[0])**\n\n```markdown\n\(body.trimmingCharacters(in: .newlines))\n```"
            }
            self.engine.addReply(parts.joined(separator: "\n\n")
                + "\n\nTo change these, ask Claude, e.g. \"add to CLAUDE.md: always run the tests\".")
        }
    }

    /// Files being copied to the server for a message that is about to go.
    private(set) var uploading = 0

    /// Copy the files up first, then send the message with their paths in it.
    private func sendWithAttachments(_ text: String, _ urls: [URL]) {
        uploading += urls.count
        view.refreshQueue()
        ChatAttachments.upload(urls, server: server) { [weak self] result in
            guard let self else { return }
            self.uploading -= urls.count
            self.view.refreshQueue()
            switch result {
            case .success(let paths):
                self.sendToClaude(ChatAttachments.message(text, paths: paths))
            case .failure(let e):
                self.engine.addNotice("The upload failed, so the message was not sent. "
                                      + e.localizedDescription, isError: true)
                self.view.restoreDraft(text: text, attachments: urls)
            }
        }
    }

    /// Commands typed while Claude was busy, and messages that could not be
    /// handed to it mid-turn, sent in order as turns finish.
    private(set) var queued: [String] = []
    /// Don't wait for the turn to end: hand Claude the next queued message
    /// now. Nothing is interrupted. Claude Code reads it at its next step, so
    /// the agents and background tasks of the running turn carry on. (This
    /// used to interrupt the turn, and a slow interrupt ended Claude Code.)
    func sendQueuedNow() {
        guard !queued.isEmpty else { return }
        let next = queued.removeFirst()
        view.refreshQueue()
        if engine.state == .working, engine.steer(next) {
            updateRecord { $0.lastUsed = Date().timeIntervalSince1970 }
            return
        }
        sendToClaude(next)
    }

    var model: String? {
        store.workspace(server: server.name, projectDir: record.projectDir).model
    }

    func setModel(_ model: String?) {
        guard model != self.model else { return }
        store.updateWorkspace(server: server.name, projectDir: record.projectDir) {
            $0.model = model
        }
        // Claude Code switches model while it runs; otherwise the next start uses it
        let name = ChatModel.label(model, in: ChatServerInfo.shared.models(server))
        engine.switchModel(model)
        engine.addNotice("Model: \(name).")
        view.refreshHeader()
    }
    private var restartPending = false

    private func turnDone(_ finished: Bool) {
        let ok = finished
        if restartPending {
            restartPending = false
            engine.restart()
        }
        if !queued.isEmpty, ok {
            let next = queued.removeFirst()
            view.refreshQueue()
            DispatchQueue.main.async { [weak self] in self?.sendToClaude(next) }
            return
        }
        if !ok, !queued.isEmpty {
            // don't pile messages onto a turn that failed or was stopped
            engine.addNotice("\(queued.count) queued message\(queued.count == 1 ? " was" : "s were") "
                           + "not sent because the turn didn't finish.")
            queued = []
            view.refreshQueue()
        }
        if !NSApp.isActive {
            Notifier.shared.notifySharing(
                title: ok ? "Claude finished" : "Claude stopped",
                body: "\(title) · \(serverTitle)")
        }
    }

    func clearQueue() {
        queued = []
        view.refreshQueue()
    }

    func sendToClaude(_ text: String) {
        if case .disconnected = engine.state {
            // the turn that was running when the connection dropped may still
            // be going on the server; the message joins it below
            engine.reconnect()
        }
        if engine.state == .working {
            // Claude Code takes a message mid-turn: it reads it at its next
            // step and carries on with it in mind, as its own terminal does.
            // Holding it back until the turn ends would make Claude finish
            // without it and then start over. A command is not something to
            // fold into a turn, so it waits; so does anything that could not
            // be handed over.
            if !queued.isEmpty || text.hasPrefix("/") || !engine.steer(text) {
                queued.append(text)
                view.refreshQueue()
            } else {
                updateRecord { $0.lastUsed = Date().timeIntervalSince1970 }
            }
            return
        }
        engine.send(text)
        updateRecord {
            if $0.title == "New chat", !text.hasPrefix("/") { $0.title = chatTitle(from: text) }
            $0.lastUsed = Date().timeIntervalSince1970
        }
    }

    func stop() {
        // stopping means stop: nothing queued should fire afterwards
        if !queued.isEmpty { clearQueue() }
        engine.stop()
    }

    /// Claude Code is asking: may it use a tool, or what are the answers.
    private func prompted(_ card: PromptCard) {
        // Full trust chosen while Claude Code was already running: it cannot
        // enter that mode without a restart, which would end its agents and
        // background tasks. The app says yes on its behalf instead. Questions
        // and plans are still the user's to answer.
        if preset == .fullTrust && !card.isQuestion && card.toolName != "ExitPlanMode" {
            engine.answerPrompt(id: card.id, allow: true)
            return
        }
        // Read-only means what it says. Claude's own questions still get asked.
        if preset == .readOnly && !card.isQuestion {
            engine.answerPrompt(id: card.id, allow: false,
                                message: "This chat is read-only. The user has not allowed "
                                       + "changes or commands here.")
            return
        }
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
        // the answer is needed before anything else happens; say so if the
        // app is in the background
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
            Notifier.shared.notifySharing(
                title: card.isQuestion ? "Claude has a question"
                     : (card.toolName == "ExitPlanMode" ? "Claude's plan is ready"
                        : "Claude needs permission"),
                body: card.isQuestion ? (card.questions.first?.question ?? title)
                    : "\(card.toolName) \(card.summary) · \(title)")
        }
    }

    func answerPrompt(id: String, allow: Bool, always: Bool = false,
                      answers: [(question: String, answer: String)]? = nil,
                      message: String? = nil) {
        engine.answerPrompt(id: id, allow: allow, always: always, answers: answers,
                            message: message)
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
    }

    func reconnect() {
        retries = 0
        engine.reconnect()
    }

    func setPreset(_ preset: PermissionPreset) {
        guard preset != self.preset else { return }
        store.updateWorkspace(server: server.name, projectDir: record.projectDir) {
            $0.preset = preset
        }
        // Claude Code switches mode while it runs, even mid-turn. Full trust
        // is the exception: it needs a fresh start in that mode, and a restart
        // ends every agent and background task. So a running Claude Code
        // stays, and the app allows what it asks for (see `prompted`).
        if engine.switchMode(preset == .fullTrust ? .acceptEdits : preset) {
            engine.addNotice("Permissions: \(preset.label).")
        } else if engine.state == .working {
            engine.addNotice("Permissions change to “\(preset.label)” when this turn finishes.")
            restartPending = true
        } else {
            engine.restart()
            engine.addNotice("Permissions: \(preset.label).")
        }
        view.refreshHeader()
    }

    /// Restart with the next wider preset and try the last request again.
    func rerunWithMorePermissions() {
        guard let wider = preset.wider, engine.state != .working else { return }
        setPreset(wider)
        sendToClaude("Permissions have been widened. Please try again what was "
                   + "blocked in your last turn.")
    }

    // MARK: - shell commands

    func runShell(_ command: String) {
        guard ShellQuote.isSafe(command) else {
            engine.addNotice("A shell command has to fit on one line.", isError: true)
            return
        }
        store.updateWorkspace(server: server.name, projectDir: record.projectDir) {
            $0.shellHistory.removeAll { $0 == command }
            $0.shellHistory.append(command)
            if $0.shellHistory.count > 200 { $0.shellHistory.removeFirst() }
        }

        shellCounter += 1
        let id = "sh-\(Int(Date().timeIntervalSince1970))-\(shellCounter)"
        let started = Date()
        engine.addShell(ShellCard(id: id, command: command, output: "", exitCode: nil,
                                  startedAt: started, duration: nil, stopped: false))

        let channel = ChatSSH.channel(
            server: server,
            command: ClaudeCommand.shellCommand(command, projectDir: record.projectDir,
                                                windows: RemoteClaude.isWindows(server)))
        // stdout and stderr interleave into one card, as they would in a terminal
        var pending = Data()
        let feed: (Data) -> Void = { [weak self] data in
            // a chunk can end in the middle of a character; hold those bytes back
            pending.append(data)
            var cut = pending.count
            while cut > 0, cut > pending.count - 4,
                  String(data: pending.prefix(cut), encoding: .utf8) == nil { cut -= 1 }
            if cut <= pending.count - 4 || cut == 0 { cut = pending.count }
            var text = String(decoding: pending.prefix(cut), as: UTF8.self)
            pending = Data(pending.dropFirst(cut))
            // the first line names the remote process, for Stop; it isn't output
            if text.hasPrefix(ClaudeCommand.pidMarker), let nl = text.firstIndex(of: "\n") {
                let pid = text[text.index(text.startIndex,
                                          offsetBy: ClaudeCommand.pidMarker.count)..<nl]
                self?.shellPIDs[id] = String(pid)
                text = String(text[text.index(after: nl)...])
                if text.isEmpty { return }
            }
            self?.engine.updateShell(id: id) {
                $0.output += text
                // a runaway command must not eat the app's memory
                if $0.output.utf8.count > 2_000_000 {
                    $0.output = "[earlier output dropped]\n" + String($0.output.suffix(1_000_000))
                }
            }
        }
        channel.onStdout = feed
        channel.onStderr = feed
        channel.onExit = { [weak self] code in
            guard let self else { return }
            self.shells[id] = nil
            self.shellPIDs[id] = nil
            self.engine.updateShell(id: id) {
                $0.duration = Date().timeIntervalSince(started)
                if !$0.stopped { $0.exitCode = code }
                if code == ClaudeCommand.exitNoSuchDir && $0.output.isEmpty {
                    $0.output = "That folder doesn't exist on the server.\n"
                }
            }
            if let i = self.engine.transcript.items.lastIndex(where: { $0.id == id }),
               case .shell(let card) = self.engine.transcript.items[i] {
                self.engine.logShell(card)
            }
        }
        // nothing to type into it: end of input straight away
        do {
            try channel.start()
            channel.closeInput()
            shells[id] = channel
        } catch {
            engine.updateShell(id: id) {
                $0.output = "Could not start ssh: \(error.localizedDescription)\n"
                $0.exitCode = 127
            }
        }
    }

    /// Closing the channel is what stops the command on the server.
    func stopShell(id: String) {
        engine.updateShell(id: id) { $0.stopped = true }
        if let pid = shellPIDs[id], pid.allSatisfy(\.isNumber) {
            ChatSSH.run(server: server,
                        command: ClaudeCommand.killCommand(
                            pid: pid, windows: RemoteClaude.isWindows(server))) { _ in }
        }
        shells[id]?.terminate()
    }

    /// Hand a finished command and its output to Claude as context.
    func sendShellToClaude(id: String, instruction: String) {
        guard let item = engine.transcript.items.last(where: { $0.id == id }),
              case .shell(let card) = item else { return }
        var output = card.output
        // the end of the output is where the failures are
        let limit = 12_000
        if output.count > limit {
            output = "[… \(output.count - limit) earlier characters left out …]\n"
                   + String(output.suffix(limit))
        }
        let status = card.stopped ? "stopped before it finished"
                                  : "exit code \(card.exitCode ?? 0)"
        let ask = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        sendToClaude("I ran `\(card.command)` in the project folder (\(status)). Output below."
                   + (ask.isEmpty ? "" : " \(ask)")
                   + "\n\n```\n\(output)\n```")
    }

    // MARK: - lifetime

    var isLive: Bool { engine.state != .idle || !shells.isEmpty }

    /// Close the chat in the app. A durable chat's Claude Code keeps running
    /// on the server unless `endRemote` says to stop it too.
    func close(endRemote: Bool = false) {
        retryWork?.cancel()
        saveLines?.perform()
        shells.keys.forEach(stopShell)
        shells.removeAll()
        engine.shutdown(endRemote: endRemote || !durable)
        // a chat's view stays in the window while it is open
        view.removeFromSuperview()
    }
}

/// Every chat that is open right now, and the store behind them.
final class ChatManager {
    static let shared = ChatManager()

    let store = ChatStore(directory: ConfigPaths.dir)
    private var open: [String: ChatController] = [:]

    func controller(id: String) -> ChatController? { open[id] }

    /// The chat on screen in the Chat section; nil is the new-chat screen.
    private(set) var selectedID: String?
    /// Where the next new chat should start, when it was asked for from a
    /// particular place.
    var draftOrigin: (server: String, dir: String?)?

    func select(_ id: String?) {
        selectedID = id
        NotificationCenter.default.post(name: .chatSelectionChanged, object: nil)
    }

    var openChats: [ChatController] { Array(open.values) }

    /// Open a saved chat, or bring back the one already open.
    func controller(for record: ChatRecord) -> ChatController? {
        if let c = open[record.id] { return c }
        guard let server = ServerStore.shared.servers.first(where: { $0.name == record.server })
        else { return nil }
        let c = ChatController(server: server, record: record, store: store)
        open[record.id] = c
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
        return c
    }

    /// A brand-new chat in a folder.
    func newChat(server: Server, projectDir: String) -> ChatController? {
        let record = ChatRecord(server: server.name, projectDir: projectDir)
        store.save(record)
        return controller(for: record)
    }

    /// Resume a session found on the server, reusing its saved chat if this
    /// app has opened it before.
    func resume(server: Server, session: RemoteSession) -> ChatController? {
        if let known = store.chat(server: server.name, sessionID: session.sessionID) {
            return controller(for: known)
        }
        var record = ChatRecord(server: server.name, projectDir: session.cwd,
                                sessionID: session.sessionID, title: session.title)
        record.lastUsed = Date().timeIntervalSince1970
        store.save(record)
        let c = controller(for: record)
        c?.engine.addNotice("Resumed a session started outside this app. Claude has the "
                          + "full conversation; earlier messages aren't shown here.")
        return c
    }

    func close(id: String) {
        if selectedID == id { select(nil) }
        open[id]?.close()
        open[id] = nil
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
    }

    /// Give a chat a name of your own. An open chat keeps its own copy of
    /// the record, so it is renamed there too, or the old title comes back.
    func rename(id: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if let c = open[id] {
            c.rename(t)
        } else if var r = store.chat(id: id) {
            r.title = t
            store.save(r)
            NotificationCenter.default.post(name: .chatsChanged, object: nil)
        }
    }

    /// Ask for a new name in a sheet on `window`.
    func askToRename(id: String, in window: NSWindow) {
        guard let record = store.chat(id: id) else { return }
        let a = NSAlert()
        a.messageText = "Rename chat"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = record.title
        a.accessoryView = field
        a.addButton(withTitle: "Rename")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            self?.rename(id: id, to: field.stringValue)
        }
    }

    func delete(id: String) {
        let record = store.chat(id: id)
        if selectedID == id { select(nil) }
        open[id]?.close(endRemote: true)
        open[id] = nil
        // a durable chat also has a tmux session and a folder on the server
        if let record, record.durable == true,
           let server = ServerStore.shared.servers.first(where: { $0.name == record.server }) {
            RemoteClaude.cleanUp(server, only: [record.id]) { _ in }
        }
        store.delete(id: id)
        NotificationCenter.default.post(name: .chatsChanged, object: nil)
    }

    func closeAll() {
        open.values.forEach { $0.close() }
        open.removeAll()
    }
}
