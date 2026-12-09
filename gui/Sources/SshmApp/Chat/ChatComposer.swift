import AppKit
import ChatCore

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, checked: Bool = false,
         _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
    }
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }

    /// A greyed-out line that labels the items under it.
    static func heading(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}

/// A small pill that shows the current choice and opens a menu to change it:
/// the server, the folder, the permissions.
final class PickerChip: ThemedView {
    /// Builds the menu each time the chip is clicked.
    var makeMenu: (() -> NSMenu?)?
    /// A locked chip shows its value but can't be changed.
    var isLocked = false { didSet { chevron.isHidden = isLocked; applyTheme() } }
    /// Tints the chip, for a choice that deserves attention.
    var tone: NSColor? { didSet { applyTheme() } }
    /// A quiet chip has no outline: a secondary choice, there when wanted.
    var isQuiet = false { didSet { applyTheme() } }
    /// The main choice stands out a little.
    var isProminent = false { didSet { applyTheme() } }
    /// Nothing chosen yet: the chip reads as a prompt.
    var isPlaceholder = false { didSet { applyTheme() } }

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(symbol: String, maxWidth: CGFloat = 220) {
        super.init(frame: .zero)
        softCorners(8)
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false

        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        label.font = Fonts.sys(12, .medium)
        label.truncates(.byTruncatingMiddle)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        for v in [icon, chevron] {
            v.setContentHuggingPriority(.required, for: .horizontal)
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let s = NSStackView(views: [icon, label, chevron])
        s.spacing = 6
        s.alignment = .centerY
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),
            s.centerYAnchor.constraint(equalTo: centerYAnchor),
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            s.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    var title: String {
        get { label.stringValue }
        set {
            guard newValue != label.stringValue else { return }
            Motion.crossfade(self)
            label.stringValue = newValue
        }
    }

    override func applyTheme() {
        let lit = hovering && !isLocked
        let c: NSColor = tone ?? (isPlaceholder ? Ink.accent
            : (isQuiet ? (lit ? Text.secondary : Text.muted)
               : (lit || isProminent ? Text.primary : Text.secondary)))
        layer?.backgroundColor = (lit || (isProminent && !isLocked)
                                  ? Ink.hover : NSColor.clear).cg(self)
        layer?.borderColor = (isQuiet ? NSColor.clear
            : ((tone ?? (isPlaceholder ? Ink.accent : nil))?.withAlphaComponent(0.5)
               ?? (isProminent ? Ink.borderStrong : Ink.border))).cg(self)
        label.font = Fonts.sys(12, isQuiet ? .regular : (isProminent ? .semibold : .medium))
        label.textColor = c
        icon.contentTintColor = c
        chevron.contentTintColor = c.withAlphaComponent(0.7)
        alphaValue = isLocked ? 0.8 : 1
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero,
                               options: [.inVisibleRect, .activeInKeyWindow,
                                         .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; applyTheme() }
    override func mouseExited(with event: NSEvent) { hovering = false; applyTheme() }

    override func mouseDown(with event: NSEvent) {
        guard !isLocked else { return }
        Motion.press(self, down: true)
        open()
        Motion.press(self, down: false)
    }

    /// Show the menu, as a click would.
    func open() {
        guard !isLocked, let menu = makeMenu?() else { return }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: isFlipped ? bounds.height + 6 : -6), in: self)
        hovering = false
        applyTheme()
    }

    /// A nudge toward a choice that still has to be made.
    func shake() {
        guard !Motion.reduced, let layer else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -6, 5, -3, 2, 0]
        a.duration = 0.32
        layer.add(a, forKey: "shake")
    }
}

/// The message box: text on top; under it the pickers on the left and Stop and
/// Send on the right. The same box starts a new chat and continues an open one.
final class ChatComposer: ThemedView, NSTextViewDelegate {
    /// Return true when the text was taken, which clears the field.
    var onSubmit: ((String) -> Bool)?
    var onStop: (() -> Void)?
    /// `!` commands for the up arrow, oldest first.
    var shellHistory: (() -> [String])?
    /// Command names typing `/` offers, without the slash.
    var slashCommands: (() -> [String])?

    /// The project is the main choice; the server follows from it and sits
    /// beside it as a quieter control.
    let folderChip = PickerChip(symbol: "folder", maxWidth: 260)
    let serverChip = PickerChip(symbol: "server.rack", maxWidth: 190)
    let presetChip = PickerChip(symbol: "lock.shield", maxWidth: 170)
    let modelChip = PickerChip(symbol: "cpu", maxWidth: 150)

    var isWorking = false {
        didSet {
            guard isWorking != oldValue else { return }
            Motion.setVisible(stopButton, isWorking, in: self)
        }
    }

    private let input: ChatInputTextView
    private let inputScroll = NSScrollView()
    private var inputHeight: NSLayoutConstraint!
    private let placeholder = NSTextField(labelWithString: "")
    private let sendButton = SoftButton("Send", symbol: "arrow.up", style: .primary)
    private let stopButton = SoftButton("Stop", symbol: "stop.fill", style: .destructive)
    private var historyIndex: Int?
    private var draft = ""
    private var focused = false

    /// Files that go up to the server with the next message.
    private(set) var attachments: [URL] = []
    private let attachButton = ChipButton("Attach", symbol: "paperclip")
    private let attachRow = NSStackView()
    private var attachHeight: NSLayoutConstraint!
    private static let minInput: CGFloat = 36

    init(placeholder text: String) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 200,
                                                     height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        input = ChatInputTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        softCorners(16)
        layer?.borderWidth = 1

        input.delegate = self
        input.isRichText = false
        input.font = NSFont.systemFont(ofSize: ChatMarkdown.bodySize)
        input.textColor = Text.primary
        input.insertionPointColor = Ink.accent
        input.drawsBackground = false
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        // without these the text view never grows past the box, so a long
        // message can't be scrolled
        input.minSize = NSSize(width: 0, height: Self.minInput)
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                               height: CGFloat.greatestFiniteMagnitude)
        input.autoresizingMask = [.width]
        input.textContainerInset = NSSize(width: 4, height: 8)
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.allowsUndo = true
        input.onSubmit = { [weak self] in self?.submit() }
        input.onHistory = { [weak self] in self?.history($0) ?? false }
        input.onEscape = { [weak self] in
            if self?.isWorking == true { self?.onStop?() }
        }
        input.onAttach = { [weak self] in self?.attach($0) }
        attachButton.toolTip = "Attach files or pictures. They are copied to the server "
            + "when you send. You can also drop or paste them here."
        attachButton.onClick = { [weak self] in self?.chooseFiles() }
        attachRow.spacing = 6
        attachRow.alignment = .centerY
        attachRow.translatesAutoresizingMaskIntoConstraints = false
        attachRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        attachHeight = attachRow.heightAnchor.constraint(equalToConstant: 0)
        registerForDraggedTypes(ChatAttachments.dragTypes)
        inputScroll.documentView = input
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.scrollerStyle = .overlay
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        inputHeight = inputScroll.heightAnchor.constraint(equalToConstant: Self.minInput)

        placeholder.stringValue = text
        placeholder.font = input.font
        placeholder.textColor = Text.muted
        placeholder.translatesAutoresizingMaskIntoConstraints = false

        sendButton.onClick = { [weak self] in self?.submit() }
        sendButton.alphaValue = 0.45
        stopButton.onClick = { [weak self] in self?.onStop?() }
        stopButton.toolTip = "Interrupt this turn. The chat keeps its history. (Esc)"
        stopButton.isHidden = true
        let buttons = NSStackView(views: [stopButton, sendButton])
        buttons.spacing = Space.sm
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        buttons.setContentHuggingPriority(.required, for: .horizontal)

        folderChip.isProminent = true
        serverChip.isQuiet = true
        modelChip.isQuiet = true
        modelChip.toolTip = "Which Claude model answers"
        let chips = NSStackView(views: [folderChip, serverChip, presetChip, modelChip,
                                        attachButton])
        chips.spacing = 6
        chips.translatesAutoresizingMaskIntoConstraints = false

        addSubview(inputScroll)
        addSubview(placeholder)
        addSubview(attachRow)
        addSubview(chips)
        addSubview(buttons)

        NSLayoutConstraint.activate([
            inputScroll.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            inputScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            inputScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            inputHeight,
            placeholder.leadingAnchor.constraint(equalTo: inputScroll.leadingAnchor, constant: 9),
            placeholder.topAnchor.constraint(equalTo: inputScroll.topAnchor, constant: 8),

            // the same gap to the right and below, so the button sits evenly in
            // the rounded corner
            attachRow.topAnchor.constraint(equalTo: inputScroll.bottomAnchor, constant: 2),
            attachRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            attachRow.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            attachHeight,
            buttons.topAnchor.constraint(equalTo: attachRow.bottomAnchor, constant: 4),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            buttons.heightAnchor.constraint(equalToConstant: 32),

            chips.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            chips.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            chips.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor,
                                            constant: -Space.sm),
        ])
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() {
        layer?.backgroundColor = Ink.surface.cg(self)
        layer?.borderColor = (focused ? Ink.accent.withAlphaComponent(0.55) : Ink.border).cg(self)
    }

    // the box lights up while it has the keyboard
    func textDidBeginEditing(_ notification: Notification) { setFocused(true) }
    func textDidEndEditing(_ notification: Notification) { setFocused(false) }

    private func setFocused(_ on: Bool) {
        focused = on
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.quick
            ctx.allowsImplicitAnimation = true
            applyTheme()
        }
    }

    /// Put the cursor in the field.
    func focus() { window?.makeFirstResponder(input) }

    var text: String {
        get { input.string }
        set {
            input.string = newValue
            textDidChange(Notification(name: NSText.didChangeNotification))
        }
    }

    private func submit() {
        let text = input.string
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        guard onSubmit?(text) == true else { return }
        historyIndex = nil
        // a shell command takes no files; they wait for the next message
        if !text.hasPrefix("!") { attachments = []; refreshAttachments() }
        self.text = ""
        Motion.pop(sendButton, scale: 0.9)
    }

    // MARK: - attachments

    func attach(_ urls: [URL]) {
        for url in urls where !attachments.contains(url) { attachments.append(url) }
        refreshAttachments()
    }

    private func chooseFiles() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.attach(panel.urls)
            self?.focus()
        }
    }

    private func refreshAttachments() {
        let shown = attachments.prefix(4)
        var views: [NSView] = shown.map { url in
            let chip = ChipButton(url.lastPathComponent, symbol: "xmark")
            chip.toolTip = "Remove \(url.path)"
            chip.onClick = { [weak self] in
                self?.attachments.removeAll { $0 == url }
                self?.refreshAttachments()
            }
            return chip
        }
        if attachments.count > shown.count {
            let more = NSTextField(labelWithString: "+\(attachments.count - shown.count) more")
            more.font = Fonts.caption
            more.textColor = Text.secondary
            views.append(more)
        }
        attachRow.setViews(views, in: .leading)
        let h: CGFloat = attachments.isEmpty ? 0 : 26
        if abs(attachHeight.constant - h) > 0.5 {
            Motion.layout(superview, duration: Motion.quick) { self.attachHeight.constant = h }
        }
        textDidChange(Notification(name: NSText.didChangeNotification))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        ChatAttachments.hasFiles(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = ChatAttachments.urls(from: sender.draggingPasteboard),
              !urls.isEmpty else { return false }
        attach(urls)
        focus()
        return true
    }

    /// Up and down walk the `!` history while the field is empty or holds a
    /// command. Returns false to let the arrow move the cursor instead.
    private func history(_ step: Int) -> Bool {
        let commands = shellHistory?() ?? []
        let current = input.string
        guard !commands.isEmpty, !current.contains("\n"),
              current.isEmpty || current.hasPrefix("!") else { return false }
        if historyIndex == nil {
            guard step < 0 else { return false }
            draft = current
            historyIndex = commands.count
        }
        let next = historyIndex! + step
        if next >= commands.count {
            historyIndex = nil
            input.string = draft
        } else {
            historyIndex = max(0, next)
            input.string = "!" + commands[historyIndex!]
        }
        textDidChange(Notification(name: NSText.didChangeNotification))
        input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
        return true
    }

    func textView(_ textView: NSTextView, completions words: [String],
                  forPartialWordRange charRange: NSRange,
                  indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
        guard input.string.hasPrefix("/"), let names = slashCommands?() else { return [] }
        let typed = (input.string as NSString).substring(with: charRange).dropFirst().lowercased()
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted && $0.lowercased().hasPrefix(typed) }
            .map { "/" + $0 }
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !input.string.isEmpty
        // a "/" on its own opens the command list; it narrows as you type
        if input.string == "/", slashCommands != nil, !input.completing {
            DispatchQueue.main.async { [weak self] in self?.input.completeCommand() }
        }
        guard let lm = input.layoutManager, let tc = input.textContainer else { return }
        lm.ensureLayout(for: tc)
        let wanted = ceil(lm.usedRect(for: tc).height) + 16
        let h = min(200, max(Self.minInput, wanted))
        if abs(inputHeight.constant - h) > 0.5 {
            Motion.layout(superview, duration: Motion.quick) { self.inputHeight.constant = h }
        }
        // keep the cursor in sight once the box stops growing
        input.scrollRangeToVisible(input.selectedRange())
        let ready = !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
        sendButton.animator().alphaValue = ready ? 1 : 0.45
    }
}
