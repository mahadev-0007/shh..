import AppKit
import ChatCore

/// The input field: Return sends, Shift-Return makes a new line, and the up
/// arrow walks back through `!` commands.
final class ChatInputTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onHistory: ((Int) -> Bool)?
    var onEscape: (() -> Void)?

    /// The `/` command list is open: its keys (Return, arrows, Escape) are its own.
    private(set) var completing = false

    /// List the slash commands under the cursor.
    func completeCommand() {
        completing = true
        complete(nil)
    }

    override func insertCompletion(_ word: String, forPartialWordRange charRange: NSRange,
                                   movement: Int, isFinal flag: Bool) {
        super.insertCompletion(word, forPartialWordRange: charRange, movement: movement,
                               isFinal: flag)
        if flag { completing = false }
    }

    // a command is the whole of "/name", slash included
    override var rangeForUserCompletion: NSRange {
        let s = string as NSString
        if s.hasPrefix("/"), !string.contains(" "), !string.contains("\n") {
            return NSRange(location: 0, length: s.length)
        }
        return super.rangeForUserCompletion
    }

    override func keyDown(with event: NSEvent) {
        if completing { super.keyDown(with: event); return }
        let mods = event.modifierFlags.intersection([.shift, .option, .control, .command])
        let plain = mods.isEmpty && !hasMarkedText()
        switch event.keyCode {
        case 36 where plain, 76 where plain:
            onSubmit?()
        case 36 where !hasMarkedText(), 76 where !hasMarkedText():
            // Shift-Return (or Option-Return): a real newline. The system's
            // own line break is U+2028, which a message can't be drawn with.
            insertText("\n", replacementRange: selectedRange())
        case 126 where plain:
            if onHistory?(-1) != true { super.keyDown(with: event) }
        case 125 where plain:
            if onHistory?(+1) != true { super.keyDown(with: event) }
        case 53 where plain:
            onEscape?()
        default:
            super.keyDown(with: event)
        }
    }

    /// Files or a picture pasted or dropped here become attachments.
    var onAttach: (([URL]) -> Void)?

    // typed and pasted text is always plain; a pasted file or picture is attached
    override func paste(_ sender: Any?) {
        if onAttach != nil, let urls = ChatAttachments.urls(from: .general), !urls.isEmpty {
            onAttach?(urls)
            return
        }
        pasteAsPlainText(sender)
    }

    // a plain-text view greys out Paste for a clipboard with only a picture
    // on it (a screenshot); that is an attachment here
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), onAttach != nil,
           ChatAttachments.hasFiles(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + ChatAttachments.dragTypes
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        ChatAttachments.hasFiles(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        ChatAttachments.hasFiles(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let urls = ChatAttachments.urls(from: sender.draggingPasteboard), !urls.isEmpty {
            onAttach?(urls)
            return true
        }
        return super.performDragOperation(sender)
    }
}

/// The whole chat screen for one chat.
final class ChatView: ThemedView {
    private unowned let controller: ChatController
    private var engine: ChatEngine { controller.engine }

    var onTerminal: (() -> Void)?

    // header
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let statusDot = StatusDot(.idle)
    private let statusLabel = NSTextField(labelWithString: "")
    private let reconnect = ChipButton("Reconnect", symbol: "arrow.clockwise", tone: Ink.error)
    private let headerRule = ThemedDivider()

    // messages
    private let column = NSStackView()
    private let doc = FlippedView()
    private var scroll: NSScrollView!
    private var rows: [ChatRow] = []
    /// The message `rows[0]` shows. A long conversation opens with its latest
    /// messages only: building and laying out hundreds of rows takes seconds.
    private var firstShown = 0
    private static let openWith = 50, loadMore = 100, keepAtMost = 160
    private let earlier = SoftButton("Show earlier messages", symbol: "chevron.up", style: .quiet)
    private var pinned = true
    private let empty = NSTextField(labelWithString: "")
    /// Shown under the last message while Claude is working but not writing.
    private let thinking = TypingDots()
    private var built = false

    // input
    private let composer = ChatComposer(placeholder: "Reply, or !command")
    private let hint = NSTextField(labelWithString: "")
    /// "2 messages queued", above the box while Claude is busy.
    private let queueStrip = NSStackView()
    private let agentsPanel = AgentsPanel()
    private let queueLabel = NSTextField(labelWithString: "")
    private let sendNow = ChipButton("Send now", symbol: "arrow.up")
    private let unqueue = ChipButton("Cancel", symbol: "xmark")

    // debug
    private let debugPane = ChatBox(radius: 10)
    private let debugText = NSTextView()
    private var debugHeight: NSLayoutConstraint!
    private var debugLines: [(String, NSColor)] = []
    private var debugVisible = false

    init(controller: ChatController) {
        self.controller = controller
        super.init(frame: .zero)
        build()
        wire()
        rebuildRows()
        refreshHeader()
        stateChanged()
        built = true
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scrollToBottomSoon()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // layer animations stop when a view leaves its window; start them again
        if window != nil, built { Motion.pulse(statusDot, engine.state == .working) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() { layer?.backgroundColor = Ink.bg.cg(self) }

    // MARK: - layout

    private func build() {
        // header
        titleLabel.font = Fonts.title
        titleLabel.textColor = Text.primary
        titleLabel.truncates(.byTruncatingTail)
        subtitleLabel.font = Fonts.mono(11)
        subtitleLabel.textColor = Text.muted
        subtitleLabel.truncates(.byTruncatingMiddle)
        titleLabel.toolTip = "Click to rename"
        titleLabel.addGestureRecognizer(NSClickGestureRecognizer(
            target: self, action: #selector(renameClicked)))
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1

        statusLabel.font = Fonts.caption
        statusLabel.textColor = Text.secondary
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        reconnect.onClick = { [weak self] in self?.controller.reconnect() }

        let terminal = SoftButton("Terminal", symbol: "terminal", style: .secondary)
        terminal.onClick = { [weak self] in self?.onTerminal?() }
        terminal.toolTip = "Open a terminal on this server, in this folder"
        let debug = SoftButton("Debug", symbol: "ladybug", style: .quiet)
        debug.onClick = { [weak self] in self?.toggleDebug() }
        debug.toolTip = "Show every raw line exchanged with Claude Code"

        let status = NSStackView(views: [statusDot, statusLabel])
        status.spacing = 6
        let header = NSStackView(views: [titles, status, reconnect, terminal, debug])
        header.spacing = Space.md
        header.alignment = .centerY
        header.setCustomSpacing(Space.lg, after: titles)
        header.translatesAutoresizingMaskIntoConstraints = false
        // the titles take all the spare width, so the controls sit at the right
        header.distribution = .fill
        for v in [titleLabel, subtitleLabel] as [NSView] {
            v.setContentHuggingPriority(.init(1), for: .horizontal)
            v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        for v in [status, reconnect, terminal, debug] as [NSView] {
            v.setContentHuggingPriority(.required, for: .horizontal)
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        titles.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        titles.setContentHuggingPriority(.init(1), for: .horizontal)

        // messages
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 14
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(earlier)
        earlier.isHidden = true
        earlier.onClick = { [weak self] in self?.showEarlier(Self.loadMore) }
        column.addArrangedSubview(thinking)
        thinking.isHidden = true
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(column)
        scroll = makeScrollView(doc)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Only the user's own scrolling decides whether the list follows new
        // messages. Bounds changes also happen while content is laid out, and
        // reading those as "scrolled away" unpins the list for good.
        for name in [NSScrollView.didLiveScrollNotification,
                     NSScrollView.didEndLiveScrollNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                                   name: name, object: scroll)
        }
        // text settles its height a layout pass late; follow the list as it grows
        doc.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(docResized), name: NSView.frameDidChangeNotification,
            object: doc)

        empty.stringValue = "Ask anything about this project.\n"
            + "Start a line with ! to run a shell command in the project folder."
        empty.font = Fonts.body
        empty.textColor = Text.muted
        empty.alignment = .center
        empty.wraps(lines: 3)
        empty.translatesAutoresizingMaskIntoConstraints = false

        // debug pane
        debugText.isEditable = false
        debugText.drawsBackground = false
        debugText.font = Fonts.mono(10.5)
        debugText.textContainerInset = NSSize(width: 8, height: 8)
        debugText.isVerticallyResizable = true
        debugText.autoresizingMask = [.width]
        debugText.textContainer?.widthTracksTextView = true
        let debugScroll = makeScrollView(debugText)
        debugScroll.translatesAutoresizingMaskIntoConstraints = false
        let reveal = ChipButton("Show log file", symbol: "doc.text.magnifyingglass")
        reveal.translatesAutoresizingMaskIntoConstraints = false
        reveal.onClick = { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([self.controller.logURL])
        }
        debugPane.fill = Ink.surface
        debugPane.addSubview(debugScroll)
        debugPane.addSubview(reveal)
        debugPane.isHidden = true
        debugHeight = debugPane.heightAnchor.constraint(equalToConstant: 0)

        // input: the server and folder are fixed once a chat exists; the
        // permissions can still change
        composer.onSubmit = { [weak self] in self?.submit($0) ?? false }
        composer.onStop = { [weak self] in self?.controller.stop() }
        composer.shellHistory = { [weak self] in self?.controller.shellHistory ?? [] }
        composer.serverChip.isLocked = true
        composer.folderChip.isLocked = true
        composer.serverChip.toolTip = "A chat stays on the server it started on. "
            + "Start a new chat to use another."
        composer.presetChip.toolTip = "What Claude may do without asking"
        composer.presetChip.makeMenu = { [weak self] in self?.presetMenu() }
        composer.slashCommands = { [weak self] in
            guard let self else { return [] }
            return ChatController.appCommands.map(\.name)
                + ChatServerInfo.shared.commands(self.controller.server).map(\.name)
        }
        composer.modelChip.makeMenu = { [weak self] in
            guard let self else { return nil }
            return ChatServerInfo.shared.modelMenu(self.controller.server,
                                                   current: self.controller.model) {
                [weak self] in self?.controller.setModel($0)
            }
        }
        ChatServerInfo.shared.loadModels(controller.server)
        NotificationCenter.default.addObserver(forName: ChatServerInfo.changed, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.refreshHeader()
        }
        queueLabel.font = Fonts.caption
        queueLabel.textColor = Text.secondary
        queueLabel.truncates(.byTruncatingTail)
        queueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendNow.onClick = { [weak self] in self?.controller.sendQueuedNow() }
        sendNow.toolTip = "Send this to Claude now. It reads it at its next step; nothing is stopped."
        unqueue.onClick = { [weak self] in self?.controller.clearQueue() }
        queueStrip.setViews([queueLabel, sendNow, unqueue], in: .leading)
        queueStrip.spacing = Space.sm
        queueStrip.isHidden = true

        hint.stringValue = "Return sends · Shift-Return adds a line · !command runs in "
            + "a fresh shell in the project folder · /clear starts over"
        hint.alignment = .center
        hint.font = Fonts.micro
        hint.textColor = Text.muted
        hint.truncates(.byTruncatingTail)
        hint.translatesAutoresizingMaskIntoConstraints = false

        registerForDraggedTypes(ChatAttachments.dragTypes)
        agentsPanel.onPick = { [weak self] in self?.reveal($0) }
        agentsPanel.onResize = { [weak self] in self?.contentResized() }
        addSubview(agentsPanel)
        for v in [header, headerRule, scroll!, empty, debugPane, queueStrip, composer, hint] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }

        // Both are plain constants, set in layout(). A "no wider than" rule tied
        // to this view's width would bound the whole view's fitting size, and
        // the split view then shrinks the content area to it, leaving a black
        // band beside the page in a wide or full-screen window.
        columnWidth = column.widthAnchor.constraint(equalToConstant: 600)
        wellWidth = composer.widthAnchor.constraint(equalToConstant: 600)
        // likewise, the header must never pull the page in around its content
        header.setHuggingPriority(.init(1), for: .horizontal)
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: Space.md),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Space.page),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Space.lg),
            header.heightAnchor.constraint(equalToConstant: 38),
            headerRule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Space.md),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),

            scroll.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: agentsPanel.topAnchor, constant: -Space.sm),
            agentsPanel.centerXAnchor.constraint(equalTo: centerXAnchor),
            agentsPanel.widthAnchor.constraint(equalTo: composer.widthAnchor),
            agentsPanel.bottomAnchor.constraint(equalTo: debugPane.topAnchor, constant: -Space.sm),

            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            column.topAnchor.constraint(equalTo: doc.topAnchor, constant: Space.xl),
            column.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -Space.xl),
            column.centerXAnchor.constraint(equalTo: doc.centerXAnchor),
            columnWidth,

            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualToConstant: 460),

            debugPane.centerXAnchor.constraint(equalTo: centerXAnchor),
            debugPane.widthAnchor.constraint(equalTo: composer.widthAnchor),
            debugHeight,
            debugPane.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -Space.sm),
            debugScroll.topAnchor.constraint(equalTo: reveal.bottomAnchor, constant: 4),
            debugScroll.bottomAnchor.constraint(equalTo: debugPane.bottomAnchor),
            debugScroll.leadingAnchor.constraint(equalTo: debugPane.leadingAnchor),
            debugScroll.trailingAnchor.constraint(equalTo: debugPane.trailingAnchor),
            reveal.topAnchor.constraint(equalTo: debugPane.topAnchor, constant: 6),
            reveal.trailingAnchor.constraint(equalTo: debugPane.trailingAnchor, constant: -8),

            queueStrip.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 6),
            queueStrip.trailingAnchor.constraint(lessThanOrEqualTo: composer.trailingAnchor),
            // above the agents list, which sits directly on the message box
            queueStrip.bottomAnchor.constraint(equalTo: agentsPanel.topAnchor, constant: -6),
            composer.centerXAnchor.constraint(equalTo: centerXAnchor),
            wellWidth,
            composer.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -6),

            hint.centerXAnchor.constraint(equalTo: composer.centerXAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: composer.widthAnchor),
            hint.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Space.md),
        ])
    }

    private var columnWidth: NSLayoutConstraint!
    private var wellWidth: NSLayoutConstraint!
    /// The message column and input bar stop widening here, centred.
    private static let maxColumn: CGFloat = 820

    override func layout() {
        let w = max(240, min(bounds.width - Space.page * 2, Self.maxColumn))
        if abs(columnWidth.constant - w) > 0.5 { columnWidth.constant = w }
        if abs(wellWidth.constant - w) > 0.5 { wellWidth.constant = w }
        super.layout()
    }

    private func wire() {
        engine.onChanges = { [weak self] in self?.apply($0) }
        engine.onState = { [weak self] _ in self?.stateChanged() }
        engine.onTasks = { [weak self] in self?.refreshTasks() }
        refreshTasks()
        engine.onRawLine = { [weak self] direction, line, malformed in
            self?.debug(direction, line, malformed: malformed)
        }
    }

    /// Put the cursor in the input field.
    func focusInput() { composer.focus() }

    // MARK: - header and state

    func refreshHeader() {
        titleLabel.stringValue = controller.title
        subtitleLabel.stringValue = "\(controller.serverTitle) · \(controller.projectDir)"
        subtitleLabel.toolTip = controller.host?.version.map { "Claude Code \($0)" }
        composer.serverChip.title = "on \(controller.serverTitle)"
        let dir = controller.projectDir
        let folder = PowerShell.lastComponent(dir)
        let project = AppModel.shared.projectList.first {
            $0.server?.slug == controller.server.name && $0.project.path == dir
        }
        composer.folderChip.title = project?.title ?? (folder.isEmpty ? dir : folder)
        composer.folderChip.toolTip = dir
        composer.presetChip.title = controller.preset.label
        composer.presetChip.tone = controller.preset == .fullTrust ? Ink.warning : nil
        composer.modelChip.title = ChatModel.label(
            controller.model, in: ChatServerInfo.shared.models(controller.server))
    }

    /// Show what is waiting to be sent once the current turn ends.
    func refreshQueue() {
        let n = controller.queued.count
        let up = controller.uploading
        if up > 0 {
            queueLabel.stringValue = "Uploading \(up) file\(up == 1 ? "" : "s") to "
                + "\(controller.serverTitle)…"
        } else if n > 0 {
            queueLabel.stringValue = (n == 1 ? "Queued: " : "\(n) queued, next: ")
                + (controller.queued.first ?? "").replacingOccurrences(of: "\n", with: " ")
        }
        sendNow.isHidden = up > 0 || n == 0
        unqueue.isHidden = up > 0 || n == 0
        Motion.setVisible(queueStrip, n > 0 || up > 0, in: self)
    }

    /// An upload failed: put the message back so nothing typed is lost.
    func restoreDraft(text: String, attachments: [URL]) {
        if composer.text.isEmpty { composer.text = text }
        composer.attach(attachments)
    }

    // files dropped anywhere on the conversation are attached to the next message
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        ChatAttachments.hasFiles(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = ChatAttachments.urls(from: sender.draggingPasteboard),
              !urls.isEmpty else { return false }
        composer.attach(urls)
        composer.focus()
        return true
    }

    /// "2 agents, 1 command in the background", or nil when nothing is.
    private func backgroundSummary() -> String? {
        let running = engine.transcript.tasks.filter { $0.status == .running }
        let agents = running.filter { $0.kind == .agent }.count
        let commands = running.count - agents
        var parts: [String] = []
        if agents > 0 { parts.append("\(agents) agent\(agents == 1 ? "" : "s")") }
        if commands > 0 { parts.append("\(commands) command\(commands == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + " in the background"
    }

    /// The list of agents above the message box, and the status that counts them.
    private func refreshTasks() {
        agentsPanel.set(engine.transcript.tasks)
        if engine.state == .ready {
            if let busy = backgroundSummary() {
                statusDot.set(.connecting); statusLabel.stringValue = busy
            } else {
                statusDot.set(.online); statusLabel.stringValue = "Connected"
            }
        }
        controller.busyMayHaveChanged()
    }

    /// Bring an agent's card into view.
    private func reveal(_ task: RunningTask) {
        let items = engine.transcript.items
        let i = items.lastIndex { $0.id == task.toolUseID } ?? items.lastIndex {
            if case .tool(let c) = $0 {
                return c.agent?.steps.contains { $0.id == task.toolUseID } == true
            }
            return false
        }
        guard let i else { NSSound.beep(); return }
        pinned = false
        if i < firstShown { showEarlier(firstShown - i) }
        guard i - firstShown < rows.count else { NSSound.beep(); return }
        let row = rows[i - firstShown]
        layoutSubtreeIfNeeded()
        let frame = row.convert(row.bounds, to: doc)
        let y = max(0, min(frame.minY - 40, doc.frame.height - scroll.contentView.bounds.height))
        Motion.scroll(scroll, to: NSPoint(x: 0, y: y), animated: true) {}
        Motion.pop(row, scale: 0.985)
    }

    private func stateChanged() {
        let state = engine.state
        let working = state == .working
        composer.isWorking = working
        Motion.crossfade(statusLabel)
        Motion.crossfade(statusDot)
        Motion.pulse(statusDot, working)
        updateThinking()
        var disconnected = false
        switch state {
        case .idle:
            statusDot.set(.idle); statusLabel.stringValue = "Not running"
        case .ready:
            // the turn is over, but agents it started may still be going
            if let busy = backgroundSummary() {
                statusDot.set(.connecting)
                statusLabel.stringValue = busy
            } else {
                statusDot.set(.online); statusLabel.stringValue = "Connected"
            }
        case .working:
            statusDot.set(.connecting)
            statusLabel.stringValue = engine.transcript.pendingPrompt != nil
                ? "Waiting for you" : "Working…"
        case .disconnected:
            statusDot.set(.offline); statusLabel.stringValue = "Disconnected"
            disconnected = true
        }
        Motion.setVisible(reconnect, disconnected, in: reconnect.superview)
        refreshHeader()
        controller.stateChanged()
    }

    private func presetMenu() -> NSMenu {
        let menu = NSMenu()
        for p in PermissionPreset.allCases {
            let item = ClosureMenuItem(p.label, checked: p == controller.preset) { [weak self] in
                self?.presetPicked(p)
            }
            item.toolTip = p.detail
            menu.addItem(item)
        }
        return menu
    }

    private func presetPicked(_ preset: PermissionPreset) {
        guard preset != controller.preset else { return }
        guard preset == .fullTrust, let window else {
            controller.setPreset(preset)
            return
        }
        let a = NSAlert()
        a.messageText = "Let Claude run anything on \(controller.serverTitle)?"
        a.informativeText = "Full trust skips every permission check: Claude can run any "
            + "command and change any file this account can reach, without asking. "
            + "Use it only on machines that are yours."
        a.alertStyle = .warning
        a.addButton(withTitle: "Use Full Trust")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard let self else { return }
            if r == .alertFirstButtonReturn { self.controller.setPreset(preset) }
            self.refreshHeader()
        }
    }

    // MARK: - messages

    private func makeRow(_ item: ChatItem) -> ChatRow {
        let resize: () -> Void = { [weak self] in self?.contentResized() }
        switch item {
        case .user:
            return UserRow(item)
        case .assistant:
            let r = AssistantRow(item)
            r.onResize = resize
            return r
        case .tool:
            let r = ToolRow(item)
            r.onResize = resize
            r.onRerun = { [weak self] in self?.controller.rerunWithMorePermissions() }
            return r
        case .shell(let card):
            let r = ShellRow(item)
            r.onResize = resize
            r.onStop = { [weak self] in self?.controller.stopShell(id: card.id) }
            r.onSend = { [weak self] in self?.askAboutShell(id: card.id) }
            return r
        case .notice:
            return NoticeRow(item)
        case .prompt(let card):
            let r = PromptRow(item)
            r.onResize = resize
            r.onDecide = { [weak self] allow, always in
                self?.controller.answerPrompt(
                    id: card.id, allow: allow, always: always,
                    message: card.toolName == "ExitPlanMode" && !allow
                        ? "The user wants to keep planning. Ask what should change." : nil)
            }
            r.onAnswer = { [weak self] answers in
                self?.controller.answerPrompt(id: card.id, allow: true, answers: answers)
            }
            return r
        }
    }

    private func add(_ row: ChatRow, animated: Bool = false) {
        row.translatesAutoresizingMaskIntoConstraints = false
        rows.append(row)
        // after the "earlier" button; the thinking indicator stays last
        column.insertArrangedSubview(row, at: rows.count)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        if animated && window != nil {
            // your own message pops up from the input bar; everything else rises in
            Motion.appear(row, rise: row is UserRow ? 22 : 10)
        }
    }

    /// Dots under the list while a turn is running and no text is streaming.
    private func updateThinking() {
        var show = engine.state == .working
        if show, case .assistant(_, _, true)? = engine.transcript.items.last { show = false }
        if show, case .tool(let card)? = engine.transcript.items.last, card.status == .running {
            show = false
        }
        // waiting on the user, not on Claude
        if engine.transcript.pendingPrompt != nil { show = false }
        guard thinking.isHidden == show else { return }
        thinking.isHidden = !show
        if show { thinking.start(); Motion.appear(thinking, rise: 6) } else { thinking.stop() }
        contentResized()
    }

    /// The next scroll to the bottom should glide rather than jump.
    private var glide = false

    private func rebuildRows() {
        rows.forEach { column.removeArrangedSubview($0); $0.removeFromSuperview() }
        rows = []
        let items = engine.transcript.items
        firstShown = max(0, items.count - Self.openWith)
        items[firstShown...].forEach { add(makeRow($0)) }
        refreshEarlier()
        empty.isHidden = !rows.isEmpty
        pinned = true
        scrollToBottomSoon()
    }

    /// A session that runs for hours adds rows without end, and every row is
    /// part of every layout. While the user is at the bottom, the oldest ones
    /// go back behind "Show earlier messages".
    private func trimRows() {
        guard pinned, rows.count > Self.keepAtMost else { return }
        let drop = rows.count - Self.openWith * 2
        rows.prefix(drop).forEach { column.removeArrangedSubview($0); $0.removeFromSuperview() }
        rows.removeFirst(drop)
        firstShown += drop
        refreshEarlier()
    }

    private func refreshEarlier() {
        earlier.isHidden = firstShown == 0
        earlier.title = firstShown == 1 ? "Show 1 earlier message"
                                        : "Show \(firstShown) earlier messages"
    }

    /// Put rows for older messages above the ones on screen, without moving
    /// what the user is looking at.
    private func showEarlier(_ count: Int) {
        let items = engine.transcript.items
        let from = max(0, firstShown - count)
        guard from < firstShown, firstShown <= items.count else { return }
        layoutSubtreeIfNeeded()
        let before = doc.frame.height
        let y = scroll.contentView.bounds.origin.y
        for (k, item) in items[from..<firstShown].enumerated() {
            let row = makeRow(item)
            row.translatesAutoresizingMaskIntoConstraints = false
            rows.insert(row, at: k)
            column.insertArrangedSubview(row, at: k + 1)
            row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        firstShown = from
        refreshEarlier()
        pinned = false
        layoutSubtreeIfNeeded()
        let grown = doc.frame.height - before
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y + grown)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func apply(_ changes: [Transcript.Change]) {
        let items = engine.transcript.items
        for change in changes {
            switch change {
            case .appended(let i):
                guard i - firstShown == rows.count, i < items.count else { rebuildRows(); return }
                add(makeRow(items[i]), animated: true)
                trimRows()
                // your own message always brings the list to the bottom
                if case .user = items[i] { pinned = true }
                glide = true
            case .updated(let i):
                let k = i - firstShown
                guard k >= 0, k < rows.count, i < items.count else { continue }
                rows[k].update(items[i])
            }
        }
        if empty.isHidden != !rows.isEmpty {
            Motion.crossfade(self)
            empty.isHidden = !rows.isEmpty
        }
        updateThinking()
        contentResized()
        if engine.state == .working {
            let waiting = engine.transcript.pendingPrompt != nil
            let text = waiting ? "Waiting for you" : "Working…"
            if statusLabel.stringValue != text {
                Motion.crossfade(statusLabel)
                statusLabel.stringValue = text
            }
        }
    }

    @objc private func scrolled() {
        let clip = scroll.contentView.bounds
        pinned = clip.maxY >= doc.frame.height - 48
    }

    private var gliding = false

    @objc private func docResized() {
        // a glide in progress finishes at the bottom by itself
        if pinned && !gliding { scrollToBottom() }
    }

    /// Keep the newest message in view, unless the user has scrolled up to
    /// read something.
    private func contentResized() {
        if pinned { scrollToBottomSoon() }
    }

    private func scrollToBottom(animated: Bool = false) {
        let y = max(0, doc.frame.height - scroll.contentView.bounds.height)
        gliding = animated
        Motion.scroll(scroll, to: NSPoint(x: 0, y: y), animated: animated) { [weak self] in
            guard let self, animated else { return }
            self.gliding = false
            // the list may have grown while the glide was running
            if self.pinned { self.scrollToBottom() }
        }
    }

    private var scrollPending = false

    /// One layout however many changes asked for it. While Claude is working
    /// they come many times a second, and laying out a long conversation for
    /// each one keeps the whole app busy.
    private func scrollToBottomSoon() {
        guard !scrollPending else { return }
        scrollPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            self.scrollPending = false
            // a chat nobody is looking at catches up when it is shown again
            guard self.pinned, self.window != nil, !self.isHiddenOrHasHiddenAncestor else { return }
            self.layoutSubtreeIfNeeded()
            // a new message glides into view; streaming text just follows
            self.scrollToBottom(animated: self.glide)
            self.glide = false
        }
    }

    @objc private func renameClicked() {
        guard let window else { return }
        ChatManager.shared.askToRename(id: controller.record.id, in: window)
    }

    // MARK: - slash commands done by the app

    func openPresetMenu() { composer.presetChip.open() }
    func openModelMenu() { composer.modelChip.open() }

    /// Claude sessions on this server, to continue one here.
    func openResumeMenu() {
        let server = controller.server
        let info = ChatServerInfo.shared
        guard let sessions = info.sessions[server.name] else {
            info.load(server)
            engine.addNotice("Looking up this server's sessions. Run /resume again in a moment.")
            return
        }
        guard !sessions.isEmpty else {
            engine.addNotice("No earlier Claude sessions on this server.")
            return
        }
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem.heading("Resume a session"))
        for s in sessions.prefix(20) {
            let folder = PowerShell.lastComponent(s.cwd)
            let item = ClosureMenuItem("\(s.title)  ·  \(folder)") {
                guard let chat = ChatManager.shared.resume(server: server, session: s) else { return }
                ChatManager.shared.select(chat.record.id)
            }
            item.toolTip = s.cwd
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: composer.bounds.height + 4), in: composer)
    }

    /// The conversation as a Markdown file.
    func exportConversation() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = controller.title
            .replacingOccurrences(of: "/", with: "-").prefix(60) + ".md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        let text = engine.transcript.markdown
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                self?.engine.addNotice("Saved to \(url.path).")
            } catch {
                self?.engine.addNotice("Couldn't save: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - input

    private func submit(_ text: String) -> Bool {
        // a message typed while Claude is busy is handed to it mid-turn (a
        // command waits its turn). A shell command runs right away, alongside.
        controller.submit(text, attachments: composer.attachments)
        return true
    }

    /// "Send to Claude" on a shell card: ask what to do with the output.
    private func askAboutShell(id: String) {
        guard let window else { return }
        guard engine.state != .working else { NSSound.beep(); return }
        let a = NSAlert()
        a.messageText = "Send this command and its output to Claude"
        a.informativeText = "Add what you want done with it, or leave it empty."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Fix the failures."
        a.accessoryView = field
        a.addButton(withTitle: "Send")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            self?.controller.sendShellToClaude(id: id, instruction: field.stringValue)
        }
    }

    // MARK: - debug pane

    private func debug(_ direction: ChatLog.Direction, _ line: String, malformed: Bool) {
        let arrow: String
        var color = Text.secondary
        switch direction {
        case .sent: arrow = "→"; color = Ink.info
        case .received: arrow = "←"
        case .note: arrow = "!"; color = Ink.warning
        case .shell: arrow = "$"
        }
        if malformed { color = Ink.error }
        let shown = line.count > 700 ? String(line.prefix(700)) + " …" : line
        let entry = ("\(arrow) \(malformed ? "[not valid JSON] " : "")\(shown)\n", color)
        debugLines.append(entry)
        if debugLines.count > 1500 { debugLines.removeFirst(300); if debugVisible { renderDebug() } }
        else if debugVisible { appendDebug(entry) }
    }

    private func appendDebug(_ entry: (String, NSColor)) {
        guard let storage = debugText.textStorage else { return }
        let atEnd = debugText.visibleRect.maxY >= debugText.bounds.height - 30
        storage.append(NSAttributedString(string: entry.0, attributes: [
            .font: Fonts.mono(10.5), .foregroundColor: entry.1]))
        if atEnd { debugText.scrollToEndOfDocument(nil) }
    }

    private func renderDebug() {
        debugText.textStorage?.setAttributedString(NSAttributedString())
        debugLines.forEach(appendDebug)
        debugText.scrollToEndOfDocument(nil)
    }

    /// For the development autopilot, which can't click the button.
    @objc func toggleDebugForTesting() { toggleDebug() }

    private func toggleDebug() {
        debugVisible.toggle()
        if debugVisible {
            debugPane.isHidden = false
            debugPane.alphaValue = 0
            renderDebug()
        }
        let show = debugVisible
        Motion.layout(self, {
            self.debugHeight.constant = show ? 220 : 0
            self.debugPane.animator().alphaValue = show ? 1 : 0
        }, completion: { [weak self] in
            guard let self, !self.debugVisible else { return }
            self.debugPane.isHidden = true
        })
        contentResized()
    }
}
