import AppKit
import ChatCore

/// A read-only text view that sizes itself to its text, for use in Auto
/// Layout without a scroll view. Selection and copy work across the whole
/// block, which a label can't do well.
final class ChatTextView: NSTextView {
    private var lastWidth: CGFloat = -1

    static func make() -> ChatTextView {
        // TextKit 1, explicitly: the height below comes from the layout manager
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 200,
                                                     height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        let v = ChatTextView(frame: .zero, textContainer: container)
        v.isEditable = false
        v.isSelectable = true
        v.drawsBackground = false
        v.textContainerInset = .zero
        v.isVerticallyResizable = false
        v.isHorizontallyResizable = false
        v.isAutomaticLinkDetectionEnabled = false
        v.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        v.translatesAutoresizingMaskIntoConstraints = false
        // redraw whenever the frame changes: a bubble is first sized off screen
        // and narrow, and a layer drawn then would otherwise be kept as it was
        v.layerContentsRedrawPolicy = .duringViewResize
        v.setContentHuggingPriority(.required, for: .vertical)
        v.setContentCompressionResistancePriority(.required, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func set(_ text: NSAttributedString) {
        guard textStorage?.isEqual(to: text) != true else { return }
        textStorage?.setAttributedString(text)
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        guard let layoutManager, let textContainer else { return super.intrinsicContentSize }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return NSSize(width: NSView.noIntrinsicMetric,
                      height: ceil(used.height + textContainerInset.height * 2))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastWidth) > 0.5 {
            lastWidth = newSize.width
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    /// The width this text would take on one line, capped.
    func naturalWidth(limit: CGFloat) -> CGFloat {
        guard let s = textStorage, s.length > 0 else { return 0 }
        let r = s.boundingRect(with: NSSize(width: limit, height: .greatestFiniteMagnitude),
                               options: [.usesLineFragmentOrigin, .usesFontLeading])
        return min(limit, ceil(r.width) + 1)
    }
}

/// A small text button whose title can change.
final class ChipButton: ThemedView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?
    private let tone: NSColor?

    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    init(_ title: String, symbol: String? = nil, tone: NSColor? = nil) {
        self.tone = tone
        super.init(frame: .zero)
        softCorners(7)
        layer?.borderWidth = 1
        label.stringValue = title
        label.font = Fonts.sys(11.5, .medium)
        // a chip is as wide as its title, never stretched by the row it sits in
        label.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        var views: [NSView] = []
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            views.append(icon)
        }
        views.append(label)
        let s = NSStackView(views: views)
        s.spacing = 5
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            s.centerYAnchor.constraint(equalTo: centerYAnchor),
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            s.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() {
        let c = tone ?? Text.secondary
        layer?.backgroundColor = (hovering ? Ink.hover : NSColor.clear).cg(self)
        layer?.borderColor = (tone?.withAlphaComponent(0.45) ?? Ink.border).cg(self)
        label.textColor = hovering && tone == nil ? Text.primary : c
        icon.contentTintColor = c
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                      .mouseEnteredAndExited],
                               owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; applyTheme() }
    override func mouseExited(with event: NSEvent) { hovering = false; applyTheme() }
    override func mouseDown(with event: NSEvent) { Motion.press(self, down: true, scale: 0.94) }
    override func mouseUp(with event: NSEvent) {
        Motion.press(self, down: false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

/// A bordered box that repaints on a theme change.
final class ChatBox: ThemedView {
    var fill: NSColor = Ink.surface { didSet { applyTheme() } }
    var stroke: NSColor = Ink.border { didSet { applyTheme() } }

    init(radius: CGFloat = 10) {
        super.init(frame: .zero)
        softCorners(radius)
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() {
        layer?.backgroundColor = fill.cg(self)
        layer?.borderColor = stroke.cg(self)
    }
}

/// One entry in the message list.
protocol ChatRow: NSView {
    func update(_ item: ChatItem)
}

private func symbol(_ name: String, size: CGFloat = 11, weight: NSFont.Weight = .semibold)
    -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

// MARK: - user

final class UserRow: NSView, ChatRow {
    private let bubble = ChatBox(radius: 14)
    /// The text in pieces: one view for a long paste is taller than a layer
    /// can be drawn, and shows as a blank bubble.
    private let pieces = NSStackView()
    private var texts: [ChatTextView] = []
    private var width: NSLayoutConstraint!

    /// At most `maxLines` lines and `maxChars` characters each; a longer line
    /// (minified JSON, a log line) is cut on its own.
    static func pieces(_ s: String, maxLines: Int = 80, maxChars: Int = 4000) -> [String] {
        var out: [String] = []
        var cur: [Substring] = [], n = 0
        func flush() {
            if !cur.isEmpty { out.append(cur.joined(separator: "\n")); cur = []; n = 0 }
        }
        for var line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            while line.count > maxChars {
                flush()
                let cut = line.index(line.startIndex, offsetBy: maxChars)
                out.append(String(line[..<cut]))
                line = line[cut...]
            }
            if cur.count >= maxLines || n + line.count > maxChars { flush() }
            cur.append(line)
            n += line.count + 1
        }
        flush()
        return out.isEmpty ? [""] : out
    }

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        bubble.fill = Ink.hover
        addSubview(bubble)
        pieces.orientation = .vertical
        pieces.alignment = .leading
        pieces.spacing = 0
        pieces.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(pieces)
        // a normal width from the start: laid out first at a sliver, a long
        // paste wraps into a view far taller than can be drawn
        width = bubble.widthAnchor.constraint(equalToConstant: 480)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            width,
            pieces.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 9),
            pieces.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -9),
            pieces.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
            pieces.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -13),
        ])
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .user(_, let s) = item else { return }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: ChatMarkdown.bodySize),
            .foregroundColor: Text.primary, .paragraphStyle: style]
        let parts = Self.pieces(s)
        while texts.count < parts.count {
            let t = ChatTextView.make()
            pieces.addArrangedSubview(t)
            t.widthAnchor.constraint(equalTo: pieces.widthAnchor).isActive = true
            texts.append(t)
        }
        while texts.count > parts.count { texts.removeLast().removeFromSuperview() }
        for (t, part) in zip(texts, parts) {
            t.set(NSAttributedString(string: part, attributes: attrs))
        }
        needsLayout = true
    }

    override func layout() {
        // the bubble hugs short messages and stops at 80% of the column
        guard bounds.width > 1 else { super.layout(); return }
        let limit = max(80, bounds.width * 0.8 - 26)
        let wanted = (texts.map { $0.naturalWidth(limit: limit) }.max() ?? 0) + 26
        if abs(width.constant - wanted) > 0.5 {
            width.constant = wanted
            texts.forEach { $0.needsDisplay = true }
        }
        super.layout()
    }
}

// MARK: - assistant

/// Fenced code or a table: fixed-width text in a box with a Copy button.
final class CodeBlockView: NSView {
    private let box = ChatBox(radius: 9)
    private let label = NSTextField(labelWithString: "")
    private let text = ChatTextView.make()
    private let copy = ChipButton("Copy", symbol: "doc.on.doc")
    private var raw = ""

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = Fonts.micro
        label.textColor = Text.muted
        label.translatesAutoresizingMaskIntoConstraints = false
        copy.translatesAutoresizingMaskIntoConstraints = false
        copy.onClick = { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.raw, forType: .string)
            Motion.crossfade(self.copy)
            self.copy.title = "Copied"
            Motion.pop(self.copy)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.copy.title = "Copy"
            }
        }
        addSubview(box)
        box.addSubview(label); box.addSubview(copy); box.addSubview(text)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: copy.centerYAnchor),
            copy.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            copy.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            text.topAnchor.constraint(equalTo: copy.bottomAnchor, constant: 4),
            text.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            text.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -11),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(label: String, body: String) {
        self.label.stringValue = label
        raw = body
        text.set(ChatMarkdown.mono(body))
    }
}

final class AssistantRow: NSView, ChatRow {
    private let stack = NSStackView()
    private var segments: [MDSegment] = []
    private var views: [NSView] = []
    private var pending: String?
    private var scheduled = false
    private let cursor = TypingDots()
    /// Called after the row re-renders, so the list can stay scrolled down.
    var onResize: (() -> Void)?

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        if case .assistant(_, let text, let streaming) = item { render(text, streaming: streaming) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .assistant(_, let text, let streaming) = item else { return }
        if !streaming {
            pending = nil
            render(text, streaming: false)
            return
        }
        // deltas arrive many times a second; laying out text that often is
        // wasted work, so coalesce them
        pending = text
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self else { return }
            self.scheduled = false
            if let t = self.pending {
                self.pending = nil
                self.render(t, streaming: true)
            }
        }
    }

    private func render(_ text: String, streaming: Bool) {
        let next = ChatMarkdown.segments(text)
        for (i, seg) in next.enumerated() {
            if i < segments.count {
                if segments[i] == seg { continue }
                if sameKind(segments[i], seg) {
                    fill(views[i], with: seg)
                    continue
                }
                // the kind changed here (prose became code): rebuild from here on
                removeViews(from: i)
            }
            let v = makeView(seg)
            views.append(v)
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            // a code block or table arriving mid-stream eases in
            if streaming, window != nil, !(v is ChatTextView) { Motion.appear(v, rise: 6) }
        }
        if next.count < views.count { removeViews(from: next.count) }
        segments = next

        // a dot while nothing has arrived yet, so the row isn't empty
        let waiting = streaming && next.isEmpty
        if waiting, cursor.superview == nil { stack.addArrangedSubview(cursor); cursor.start() }
        if !waiting, cursor.superview != nil {
            cursor.stop()
            stack.removeArrangedSubview(cursor); cursor.removeFromSuperview()
        }
        onResize?()
    }

    private func removeViews(from index: Int) {
        for v in views[index...] { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        views.removeSubrange(index...)
        if segments.count > index { segments.removeSubrange(index...) }
    }

    private func sameKind(_ a: MDSegment, _ b: MDSegment) -> Bool {
        switch (a, b) {
        case (.prose, .prose), (.code, .code), (.table, .table): return true
        default: return false
        }
    }

    private func makeView(_ seg: MDSegment) -> NSView {
        let v: NSView
        switch seg {
        case .prose: v = ChatTextView.make()
        case .code: v = CodeBlockView()
        case .table: v = TableBlockView()
        }
        fill(v, with: seg)
        return v
    }

    private func fill(_ view: NSView, with seg: MDSegment) {
        switch seg {
        case .prose(let s):
            (view as? ChatTextView)?.set(ChatMarkdown.prose(s))
        case .code(let lang, let body):
            (view as? CodeBlockView)?.set(label: lang.isEmpty ? "code" : lang, body: body)
        case .table(let rows):
            (view as? TableBlockView)?.set(rows)
        }
    }
}

/// A markdown table as a table: a header row, a line between rows, and text
/// that wraps inside its column. Columns get room by how much they hold.
final class TableBlockView: NSView {
    private let box = ChatBox(radius: 9)
    private let stack = NSStackView()
    private let copy = ChipButton("Copy", symbol: "doc.on.doc")
    private var rows: [[String]] = []
    private var cells: [[ChatTextView]] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        copy.translatesAutoresizingMaskIntoConstraints = false
        copy.toolTip = "Copy as a markdown table"
        copy.onClick = { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ChatMarkdown.tableText(self.rows), forType: .string)
            Motion.crossfade(self.copy)
            self.copy.title = "Copied"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.copy.title = "Copy"
            }
        }
        addSubview(box)
        box.addSubview(stack)
        addSubview(copy)
        NSLayoutConstraint.activate([
            copy.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            copy.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.topAnchor.constraint(equalTo: copy.bottomAnchor, constant: 4),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ rows: [[String]]) {
        guard rows != self.rows else { return }
        let columns = rows.map(\.count).max() ?? 0
        let sameShape = rows.count == self.rows.count
            && columns == (self.rows.map(\.count).max() ?? 0)
        self.rows = rows
        if !sameShape { rebuild(columns: columns) }
        for (r, row) in rows.enumerated() {
            for c in 0..<columns {
                let text = c < row.count ? row[c] : ""
                let font = r == 0 ? NSFont.systemFont(ofSize: 12.5, weight: .semibold)
                                  : NSFont.systemFont(ofSize: 12.5)
                cells[r][c].set(ChatMarkdown.inline(text, font: font, color: Text.primary))
            }
        }
    }

    private func rebuild(columns: Int) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        cells = []
        guard columns > 0 else { return }
        // room by content: the longest cell in each column, within limits, so
        // a column of short labels doesn't take as much as one of sentences
        let weights = (0..<columns).map { c -> CGFloat in
            let longest = rows.map { c < $0.count ? $0[c].count : 0 }.max() ?? 0
            return CGFloat(min(max(longest, 6), 48))
        }
        let total = weights.reduce(0, +)
        for (r, _) in rows.enumerated() {
            let line = ChatBox(radius: 0)
            line.layer?.borderWidth = 0
            line.fill = r == 0 ? Ink.hover : .clear
            let cellsStack = NSStackView()
            cellsStack.orientation = .horizontal
            cellsStack.alignment = .top
            cellsStack.spacing = 0
            cellsStack.distribution = .fill
            cellsStack.translatesAutoresizingMaskIntoConstraints = false
            line.addSubview(cellsStack)
            var rowCells: [ChatTextView] = []
            for c in 0..<columns {
                let t = ChatTextView.make()
                t.textContainerInset = NSSize(width: 10, height: 7)
                cellsStack.addArrangedSubview(t)
                t.widthAnchor.constraint(equalTo: cellsStack.widthAnchor,
                                         multiplier: weights[c] / total).isActive = true
                rowCells.append(t)
            }
            NSLayoutConstraint.activate([
                cellsStack.topAnchor.constraint(equalTo: line.topAnchor),
                cellsStack.bottomAnchor.constraint(equalTo: line.bottomAnchor),
                cellsStack.leadingAnchor.constraint(equalTo: line.leadingAnchor),
                cellsStack.trailingAnchor.constraint(equalTo: line.trailingAnchor),
            ])
            if r > 0 {
                let rule = ChatBox(radius: 0)
                rule.layer?.borderWidth = 0
                rule.fill = Ink.border
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                stack.addArrangedSubview(rule)
                rule.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            cells.append(rowCells)
        }
    }
}

// MARK: - tool card

final class ToolRow: NSView, ChatRow {
    private let box = ChatBox()
    private let statusIcon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let name = NSTextField(labelWithString: "")
    private let summary = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let detail = ChatTextView.make()
    private let rerun = ChipButton("Re-run with more permissions", symbol: "lock.open",
                                   tone: Ink.error)
    private let column = NSStackView()
    private var expanded = false
    private var card: ToolCard?
    var onResize: (() -> Void)?
    var onRerun: (() -> Void)?

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        name.font = Fonts.sys(12.5, .semibold)
        name.textColor = Text.primary
        name.setContentHuggingPriority(.required, for: .horizontal)
        name.setContentCompressionResistancePriority(.required, for: .horizontal)
        summary.font = Fonts.mono(11.5)
        summary.textColor = Text.secondary
        summary.truncates(.byTruncatingTail)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        chevron.contentTintColor = Text.muted

        for v in [statusIcon, spinner] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 14).isActive = true
            v.heightAnchor.constraint(equalToConstant: 14).isActive = true
        }
        let header = NSStackView(views: [statusIcon, spinner, name, summary, chevron])
        header.spacing = 8
        header.alignment = .centerY

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(header)
        column.addArrangedSubview(rerun)
        column.addArrangedSubview(detail)
        header.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        detail.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        rerun.onClick = { [weak self] in self?.onRerun?() }

        addSubview(box)
        box.addSubview(column)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
            column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
        ])
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .tool(let c) = item else { return }
        let previous = card?.status
        // a to-do list is the point of its card: show it without a click
        if card == nil, c.name == "TodoWrite" { expanded = true }
        if card == nil, c.agent != nil, ChatDev.expandAgents { expanded = true }
        card = c
        name.stringValue = c.name == "TodoWrite" ? "To-do" : (c.agent != nil ? "Agent" : c.name)
        summary.stringValue = Self.todoProgress(c) ?? c.agent.map { Self.agentLine(c, $0) }
            ?? c.summary
        summary.font = c.agent != nil ? Fonts.sys(12, .regular) : Fonts.mono(11.5)
        summary.toolTip = c.agent?.prompt ?? c.summary

        let look: (String?, NSColor) = {
            if c.isBusy { return (nil, Text.muted) }
            if c.agent?.failed == true {
                return ("exclamationmark.circle.fill", Ink.warning)
            }
            switch c.status {
            case .running: return (nil, Text.muted)
            case .done: return ("checkmark.circle.fill", Ink.success)
            case .failed: return ("exclamationmark.circle.fill", Ink.warning)
            case .denied: return ("lock.fill", Ink.error)
            }
        }()
        if let previous, previous != c.status { Motion.crossfade(box) }
        statusIcon.isHidden = look.0 == nil
        statusIcon.image = look.0.flatMap { symbol($0, size: 12) }
        statusIcon.contentTintColor = look.1
        spinner.isHidden = !c.isBusy
        if c.isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        box.stroke = c.status == .denied ? Ink.error : Ink.border
        rerun.isHidden = c.status != .denied
        renderDetail()
    }

    private func renderDetail() {
        guard let c = card else { return }
        chevron.image = symbol(expanded ? "chevron.down" : "chevron.right", size: 9)
        detail.isHidden = !expanded
        guard expanded else { onResize?(); return }

        if let a = c.agent {
            detail.set(Self.agentDetail(c, a, clip: clip))
            onResize?()
            return
        }
        let out = NSMutableAttributedString()
        if let special = Self.todoList(c) ?? Self.diff(c) {
            out.append(special)
            // their results only repeat the input; an error still matters
            if c.status == .done || c.status == .running { detail.set(out); onResize?(); return }
        } else {
            out.append(ChatMarkdown.mono(clip(c.input.pretty()), size: 11.5, color: Text.secondary))
        }
        if let r = c.result {
            let heading = c.status == .denied ? "\n\nDenied\n"
                        : c.status == .failed ? "\n\nError\n" : "\n\nResult\n"
            out.append(NSAttributedString(string: heading, attributes: [
                .font: Fonts.micro, .foregroundColor: Text.muted]))
            out.append(ChatMarkdown.mono(
                clip(r.isEmpty ? "(no output)" : r), size: 11.5,
                color: c.status == .done ? Text.primary : Ink.error))
        }
        detail.set(out)
        onResize?()
    }

    // MARK: subagents

    private static func duration(_ ms: Int) -> String? {
        guard ms >= 1000 else { return nil }
        let s = ms / 1000
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }

    /// The collapsed line: what it was asked, what it is doing now, how much so far.
    private static func agentLine(_ c: ToolCard, _ a: AgentRun) -> String {
        var parts: [String] = [a.title.isEmpty ? (a.type.isEmpty ? "Subagent" : a.type) : a.title]
        if c.isBusy {
            if a.background { parts.append("in the background") }
            if let step = a.steps.last {
                let what = step.summary.isEmpty ? step.name : "\(step.name) \(step.summary)"
                parts.append(String(what.prefix(70)))
            } else {
                parts.append("starting")
            }
        } else if a.failed {
            parts.append(c.status == .denied ? "not allowed" : "did not finish")
        }
        if a.toolUses > 0 { parts.append("\(a.toolUses) tool\(a.toolUses == 1 ? "" : "s")") }
        if let d = duration(a.durationMS) { parts.append(d) }
        return parts.joined(separator: " · ")
    }

    /// Expanded: the task, the tools it used, and what it reported back.
    private static func agentDetail(_ c: ToolCard, _ a: AgentRun,
                                    clip: (String) -> String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func heading(_ s: String) {
            out.append(NSAttributedString(string: (out.length == 0 ? "" : "\n\n") + s + "\n",
                attributes: [.font: Fonts.micro, .foregroundColor: Text.muted]))
        }
        func body(_ s: String, _ color: NSColor = Text.primary) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2
            out.append(NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: color,
                .paragraphStyle: style]))
        }
        heading(a.type.isEmpty ? "Task" : "Task for \(a.type)")
        body(a.prompt.count > 900 ? String(a.prompt.prefix(900)) + "…" : a.prompt, Text.secondary)

        if !a.steps.isEmpty {
            heading("Steps")
            if a.droppedSteps > 0 {
                out.append(ChatMarkdown.mono("  … \(a.droppedSteps) earlier\n", size: 11.5,
                                             color: Text.muted))
            }
            for (i, step) in a.steps.enumerated() {
                let mark: (String, NSColor) = {
                    switch step.status {
                    case .running: return ("▸", Ink.accent)
                    case .done: return ("✓", Ink.success)
                    case .failed: return ("!", Ink.warning)
                    case .denied: return ("×", Ink.error)
                    }
                }()
                out.append(ChatMarkdown.mono("\(mark.0) ", size: 11.5, color: mark.1))
                let line = "\(step.name) \(String(step.summary.prefix(140)))"
                out.append(ChatMarkdown.mono(line + (i == a.steps.count - 1 ? "" : "\n"),
                                             size: 11.5, color: Text.secondary))
            }
        }
        if c.isBusy {
            if !a.lastText.isEmpty {
                heading("Latest")
                body(a.lastText.count > 700 ? String(a.lastText.prefix(700)) + "…" : a.lastText)
            }
        } else if let report = a.report ?? (a.background ? nil : c.result), !report.isEmpty {
            heading(a.failed ? "Ended with" : "Result")
            // the report is Markdown, like any reply
            if a.failed { body(clip(report), Ink.error) } else { out.append(ChatMarkdown.prose(clip(report))) }
        }
        return out
    }

    // MARK: to-do lists and edits

    private static func todos(_ c: ToolCard) -> [(text: String, status: String)]? {
        guard c.name == "TodoWrite", let list = c.input["todos"]?.arrayValue, !list.isEmpty
        else { return nil }
        return list.map { t in
            let status = t["status"]?.stringValue ?? "pending"
            let text = (status == "in_progress" ? t["activeForm"]?.stringValue : nil)
                ?? t["content"]?.stringValue ?? ""
            return (text, status)
        }
    }

    private static func todoProgress(_ c: ToolCard) -> String? {
        guard let t = todos(c) else { return nil }
        let done = t.filter { $0.status == "completed" }.count
        let now = t.first { $0.status == "in_progress" }?.text
        return "\(done) of \(t.count) done" + (now.map { " · \($0)" } ?? "")
    }

    private static func todoList(_ c: ToolCard) -> NSAttributedString? {
        guard let t = todos(c) else { return nil }
        let out = NSMutableAttributedString()
        for (i, item) in t.enumerated() {
            let done = item.status == "completed", active = item.status == "in_progress"
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: active ? .semibold : .regular),
                .foregroundColor: done ? Text.muted : (active ? Text.primary : Text.secondary)]
            out.append(NSAttributedString(
                string: done ? "✓  " : (active ? "▸  " : "○  "),
                attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                             .foregroundColor: done ? Ink.success : (active ? Ink.accent : Text.muted)]))
            if done { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: item.text + (i == t.count - 1 ? "" : "\n"),
                                          attributes: attrs))
        }
        return out
    }

    /// Edits read as a diff: what went out in red, what came in in green.
    private static func diff(_ c: ToolCard) -> NSAttributedString? {
        var pairs: [(String, String)] = []
        switch c.name {
        case "Edit":
            pairs = [(c.input["old_string"]?.stringValue ?? "", c.input["new_string"]?.stringValue ?? "")]
        case "MultiEdit":
            pairs = (c.input["edits"]?.arrayValue ?? []).map {
                ($0["old_string"]?.stringValue ?? "", $0["new_string"]?.stringValue ?? "")
            }
        case "Write":
            pairs = [("", c.input["content"]?.stringValue ?? "")]
        default:
            return nil
        }
        guard !pairs.isEmpty else { return nil }
        let out = NSMutableAttributedString()
        if let path = c.input["file_path"]?.stringValue {
            out.append(ChatMarkdown.mono(path + "\n", size: 11.5, color: Text.muted))
        }
        func lines(_ s: String, _ sign: String, _ color: NSColor, _ limit: Int) {
            guard !s.isEmpty else { return }
            let all = s.components(separatedBy: "\n")
            for l in all.prefix(limit) {
                out.append(ChatMarkdown.mono("\(sign) \(l)\n", size: 11.5, color: color))
            }
            if all.count > limit {
                out.append(ChatMarkdown.mono("  … \(all.count - limit) more lines\n", size: 11.5,
                                             color: Text.muted))
            }
        }
        for (i, p) in pairs.enumerated() {
            if i > 0 { out.append(ChatMarkdown.mono("\n", size: 11.5)) }
            lines(p.0, "-", Ink.error, 60)
            lines(p.1, "+", Ink.success, 120)
        }
        return out
    }

    /// Tool output can be megabytes; the card shows the start of it.
    private func clip(_ s: String) -> String {
        let limit = 6000
        guard s.count > limit else { return s }
        return String(s.prefix(limit)) + "\n… \(s.count - limit) more characters"
    }

    override func mouseUp(with event: NSEvent) {
        // the header toggles; clicks in the expanded text are for selecting
        let p = convert(event.locationInWindow, from: nil)
        guard p.y > bounds.height - 36 else { return }
        expanded.toggle()
        Motion.crossfade(chevron)
        if expanded {
            detail.alphaValue = 0
            Motion.layout(enclosingScrollView?.documentView) {
                self.renderDetail()
                self.detail.animator().alphaValue = 1
            }
        } else {
            Motion.layout(enclosingScrollView?.documentView) { self.renderDetail() }
        }
    }
}

// MARK: - shell card

final class ShellRow: NSView, ChatRow {
    private let box = ChatBox()
    private let command = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let output = ChatTextView.make()
    private let stop = ChipButton("Stop", symbol: "stop.fill", tone: Ink.error)
    private let send = ChipButton("Send to Claude", symbol: "arrow.up.message")
    private let showAll = ChipButton("Show all")
    private var card: ShellCard?
    private var showingAll = false
    private var scheduled = false
    var onResize: (() -> Void)?
    var onStop: (() -> Void)?
    var onSend: (() -> Void)?

    static let tailLines = 200

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        box.fill = Ink.bg
        command.font = Fonts.mono(12)
        command.textColor = Text.primary
        command.truncates(.byTruncatingTail)
        status.font = Fonts.mono(11)
        status.textColor = Text.muted
        status.setContentHuggingPriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 14).isActive = true

        let prompt = NSTextField(labelWithString: "$")
        prompt.font = Fonts.mono(12)
        prompt.textColor = Ink.terminal
        prompt.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [prompt, command, spinner, status, stop])
        header.spacing = 8
        header.alignment = .centerY
        let footerSpace = NSView()
        footerSpace.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [showAll, send, footerSpace])
        footer.spacing = 8

        let column = NSStackView(views: [header, output, footer])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        output.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        stop.onClick = { [weak self] in self?.onStop?() }
        send.onClick = { [weak self] in self?.onSend?() }
        showAll.onClick = { [weak self] in
            guard let self else { return }
            self.showingAll.toggle()
            self.render()
        }

        addSubview(box)
        box.addSubview(column)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
        ])
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .shell(let c) = item else { return }
        let finished = card?.isRunning == true && !c.isRunning
        card = c
        // output streams in fast; redraw at most a few times a second
        if finished || !c.isRunning { render(); return }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.scheduled = false
            self?.render()
        }
    }

    private func render() {
        guard let c = card else { return }
        command.stringValue = c.command
        command.toolTip = c.command
        if c.isRunning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !c.isRunning
        stop.isHidden = !c.isRunning
        send.isHidden = c.isRunning

        let time = c.duration.map { $0 < 10 ? String(format: "%.1fs", $0)
                                            : String(format: "%.0fs", $0) }
        if c.stopped {
            status.stringValue = "stopped" + (time.map { " · \($0)" } ?? "")
            status.textColor = Ink.warning
        } else if let code = c.exitCode {
            status.stringValue = "exit \(code)" + (time.map { " · \($0)" } ?? "")
            status.textColor = code == 0 ? Ink.success : Ink.error
        } else {
            status.stringValue = "running"
            status.textColor = Text.muted
        }

        var text = c.output
        if text.hasSuffix("\n") { text.removeLast() }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let hidden = max(0, lines.count - Self.tailLines)
        if hidden > 0 && !showingAll {
            text = lines.suffix(Self.tailLines).joined(separator: "\n")
        }
        showAll.isHidden = hidden == 0
        showAll.title = showingAll ? "Show last \(Self.tailLines) lines"
                                   : "Show all (\(lines.count) lines)"
        output.isHidden = text.isEmpty
        output.set(ChatMarkdown.mono(text, size: 11.5))
        onResize?()
    }
}

// MARK: - notice

final class NoticeRow: NSView, ChatRow {
    private let text = ChatTextView.make()

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: topAnchor),
            text.bottomAnchor.constraint(equalTo: bottomAnchor),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
        ])
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .notice(_, let s, let isError) = item else { return }
        text.set(NSAttributedString(string: s, attributes: [
            .font: Fonts.caption,
            .foregroundColor: isError ? Ink.error : Text.muted]))
    }
}

// MARK: - prompts

/// One choice in a question: a radio button or a checkbox, with its label and
/// what it means.
private final class OptionRow: ThemedView {
    var onClick: (() -> Void)?
    var isOn = false { didSet { applyTheme() } }
    private let mark = NSImageView()
    private let multi: Bool
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(label: String, detail text: String, multi: Bool) {
        self.multi = multi
        super.init(frame: .zero)
        softCorners(9)
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        title.stringValue = label
        title.font = Fonts.sys(12.5, .medium)
        title.wraps(lines: 2)
        detail.stringValue = text
        detail.font = Fonts.caption
        detail.wraps(lines: 3)
        detail.isHidden = text.isEmpty || text == label
        let texts = NSStackView(views: [title, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        for v in [mark, texts] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 16),
            texts.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 9),
            texts.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            texts.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            texts.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() {
        let symbol = multi ? (isOn ? "checkmark.square.fill" : "square")
                           : (isOn ? "largecircle.fill.circle" : "circle")
        mark.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        mark.contentTintColor = isOn ? Ink.accent : Text.muted
        layer?.backgroundColor = (isOn || hovering ? Ink.hover : NSColor.clear).cg(self)
        layer?.borderColor = (isOn ? Ink.accent.withAlphaComponent(0.6) : Ink.border).cg(self)
        title.textColor = Text.primary
        detail.textColor = Text.secondary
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
    override func mouseDown(with event: NSEvent) { Motion.press(self, down: true, scale: 0.985) }
    override func mouseUp(with event: NSEvent) {
        Motion.press(self, down: false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

/// Claude waiting on the user, in the conversation where the wait happens:
/// Allow / Deny for a tool, or a set of questions with choices. Once answered
/// it shrinks to a line saying what was decided.
final class PromptRow: NSView, ChatRow {
    var onResize: (() -> Void)?
    /// allow, and whether to keep allowing it in this chat
    var onDecide: ((_ allow: Bool, _ always: Bool) -> Void)?
    var onAnswer: (([(question: String, answer: String)]) -> Void)?

    private let box = ChatBox(radius: 12)
    private let stack = NSStackView()
    private var shown: (id: String, status: PromptCard.Status)?
    private var card: PromptCard?
    // questions being answered
    private var picked: [Set<Int>] = []
    private var others: [SoftTextField] = []
    private var optionRows: [[OptionRow]] = []
    private var submit: SoftButton?

    init(_ item: ChatItem) {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        addSubview(box)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
        ])
        update(item)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ChatItem) {
        guard case .prompt(let c) = item else { return }
        card = c
        if let shown, shown.id == c.id, shown.status == c.status { return }
        let animate = shown != nil && window != nil
        shown = (c.id, c.status)
        let build = {
            self.stack.arrangedSubviews.forEach {
                self.stack.removeArrangedSubview($0); $0.removeFromSuperview()
            }
            if c.status != .pending { self.buildResolved(c) }
            else if c.toolName == "ExitPlanMode" { self.buildPlan(c) }
            else if c.isQuestion { self.buildQuestions(c) }
            else { self.buildPermission(c) }
        }
        if animate {
            Motion.crossfade(box)
            Motion.layout(superview, build)
        } else {
            build()
        }
        onResize?()
    }

    private func label(_ text: String, _ font: NSFont, _ color: NSColor, lines: Int = 6)
        -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = font
        l.textColor = color
        l.wraps(lines: lines)
        l.isSelectable = true
        return l
    }

    private func addWide(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func buttonRow(_ views: [NSView]) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: views + [spacer])
        row.spacing = Space.sm
        return row
    }

    // MARK: permission

    private func buildPermission(_ c: PromptCard) {
        box.stroke = Ink.warning.withAlphaComponent(0.55)
        box.fill = Ink.surface
        addWide(label("Allow \(c.toolName)?", Fonts.sys(13, .semibold), Text.primary))
        let detail: String
        if let command = c.input["command"]?.stringValue { detail = command }
        else if !c.summary.isEmpty { detail = c.summary }
        else { detail = c.input.pretty() }
        addWide(label(detail, Fonts.mono(11.5), Text.secondary, lines: 8))
        if let why = c.input["description"]?.stringValue, why != detail {
            addWide(label(why, Fonts.caption, Text.muted, lines: 3))
        }
        let allow = SoftButton("Allow", symbol: "checkmark", style: .primary)
        allow.onClick = { [weak self] in self?.onDecide?(true, false) }
        let deny = SoftButton("Deny", symbol: "xmark", style: .destructive)
        deny.onClick = { [weak self] in self?.onDecide?(false, false) }
        var buttons: [NSView] = [allow]
        if c.rule != nil {
            let always = SoftButton("Always in this chat", style: .secondary)
            always.toolTip = "Stop asking about this for the rest of the chat. "
                + "Nothing is saved on the server."
            always.onClick = { [weak self] in self?.onDecide?(true, true) }
            buttons.append(always)
        }
        buttons.append(deny)
        stack.setCustomSpacing(12, after: stack.arrangedSubviews.last!)
        addWide(buttonRow(buttons))
    }

    // MARK: plan

    private func buildPlan(_ c: PromptCard) {
        box.stroke = Ink.accent.withAlphaComponent(0.5)
        box.fill = Ink.surface
        addWide(label("PLAN", Fonts.sys(10, .semibold), Ink.accent, lines: 1))
        let plan = ChatTextView.make()
        plan.set(ChatMarkdown.prose(c.input["plan"]?.stringValue ?? c.input.pretty()))
        addWide(plan)
        let approve = SoftButton("Approve plan", symbol: "checkmark", style: .primary)
        approve.onClick = { [weak self] in self?.onDecide?(true, false) }
        let revise = SoftButton("Keep planning", style: .secondary)
        revise.toolTip = "Don't start yet; say what should change in your next message"
        revise.onClick = { [weak self] in self?.onDecide?(false, false) }
        stack.setCustomSpacing(12, after: plan)
        addWide(buttonRow([approve, revise]))
    }

    // MARK: questions

    private func buildQuestions(_ c: PromptCard) {
        box.stroke = Ink.accent.withAlphaComponent(0.5)
        box.fill = Ink.surface
        let questions = c.questions
        picked = Array(repeating: [], count: questions.count)
        others = []
        optionRows = []
        for (qi, q) in questions.enumerated() {
            if !q.header.isEmpty {
                addWide(label(q.header.uppercased(), Fonts.sys(10, .semibold), Ink.accent, lines: 1))
                stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)
            }
            addWide(label(q.question, Fonts.sys(13, .semibold), Text.primary))
            var rows: [OptionRow] = []
            for (oi, o) in q.options.enumerated() {
                let row = OptionRow(label: o.label, detail: o.detail, multi: q.multiSelect)
                row.onClick = { [weak self] in self?.toggle(qi, oi, multi: q.multiSelect) }
                rows.append(row)
                addWide(row)
                stack.setCustomSpacing(5, after: row)
            }
            optionRows.append(rows)
            let other = SoftTextField(placeholder: q.multiSelect
                ? "Something else to add (optional)" : "Or type your own answer")
            other.onChange = { [weak self] text in
                guard let self else { return }
                // a typed answer replaces a single choice
                if !q.multiSelect, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    self.picked[qi] = []
                    self.optionRows[qi].forEach { $0.isOn = false }
                }
                self.refreshSubmit()
            }
            others.append(other)
            addWide(other)
            stack.setCustomSpacing(qi == questions.count - 1 ? 12 : 18, after: other)
        }
        let send = SoftButton(questions.count > 1 ? "Send answers" : "Send answer",
                              symbol: "arrow.up", style: .primary)
        send.onClick = { [weak self] in self?.sendAnswers() }
        submit = send
        let skip = SoftButton("Skip", style: .quiet)
        skip.toolTip = "Decline to answer; Claude carries on without it"
        skip.onClick = { [weak self] in self?.onDecide?(false, false) }
        addWide(buttonRow([send, skip]))
        refreshSubmit()
    }

    private func toggle(_ q: Int, _ o: Int, multi: Bool) {
        if multi {
            if picked[q].contains(o) { picked[q].remove(o) } else { picked[q].insert(o) }
        } else {
            picked[q] = [o]
            others[q].stringValue = ""
        }
        for (i, row) in optionRows[q].enumerated() { row.isOn = picked[q].contains(i) }
        refreshSubmit()
    }

    private func answers() -> [(question: String, answer: String)]? {
        guard let questions = card?.questions else { return nil }
        var out: [(question: String, answer: String)] = []
        for (i, q) in questions.enumerated() {
            var parts = picked[i].sorted().map { q.options[$0].label }
            let typed = others[i].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty { parts.append(typed) }
            guard !parts.isEmpty else { return nil }
            out.append((q.question, parts.joined(separator: ", ")))
        }
        return out
    }

    private func refreshSubmit() {
        submit?.animator().alphaValue = answers() == nil ? 0.45 : 1
    }

    private func sendAnswers() {
        guard let a = answers() else { NSSound.beep(); return }
        onAnswer?(a)
    }

    // MARK: answered

    private func buildResolved(_ c: PromptCard) {
        box.stroke = Ink.border
        box.fill = .clear
        let symbol: String, tint: NSColor, text: String
        let isPlan = c.toolName == "ExitPlanMode"
        let what = c.isQuestion ? "" : (isPlan ? "the plan" : "\(c.toolName)  \(c.summary)")
        switch c.status {
        case .allowed:
            symbol = "checkmark.circle.fill"; tint = Ink.accent
            text = isPlan ? "Plan approved"
                : (c.answer == "always" ? "Always allowed in this chat" : "Allowed") + " · " + what
        case .denied:
            symbol = "xmark.circle.fill"; tint = Ink.error
            text = c.isQuestion ? "Skipped the question"
                : (isPlan ? "Kept planning" : "Denied · " + what)
        case .answered:
            symbol = "checkmark.bubble.fill"; tint = Ink.accent
            text = c.answer.isEmpty ? "Answered" : "Answered · " + c.answer
        default:
            symbol = "clock"; tint = Text.muted
            text = c.isQuestion ? "Question no longer waiting" : "No longer waiting · " + what
        }
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        icon.contentTintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let l = NSTextField(labelWithString: text)
        l.font = Fonts.caption
        l.textColor = Text.secondary
        l.truncates(.byTruncatingTail)
        l.toolTip = text
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, l])
        row.spacing = 7
        addWide(row)
    }
}
