import AppKit
import ChatCore

/// One agent or background command in the list above the message box.
private final class AgentTaskRow: NSView {
    var onClick: (() -> Void)?
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private var wasRunning: Bool?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        name.font = Fonts.sys(12.5, .medium)
        name.textColor = Text.primary
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        detail.font = Fonts.sys(11.5, .regular)
        detail.textColor = Text.secondary
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [spinner, icon] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 14).isActive = true
            v.heightAnchor.constraint(equalToConstant: 14).isActive = true
        }
        let row = NSStackView(views: [spinner, icon, name, detail])
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ t: RunningTask) {
        let running = t.status == .running
        if wasRunning != running {
            wasRunning = running
            spinner.isHidden = !running
            icon.isHidden = running
            if running { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
        let look: (String, NSColor) = {
            switch t.status {
            case .running: return ("circle", Text.muted)
            case .completed: return ("checkmark.circle.fill", Ink.success)
            case .failed: return ("exclamationmark.circle.fill", Ink.warning)
            case .stopped: return ("stop.circle.fill", Text.muted)
            }
        }()
        icon.image = NSImage(systemSymbolName: look.0, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        icon.contentTintColor = look.1

        let fallback = t.kind == .agent ? "Agent" : "Command"
        name.stringValue = (t.parent != nil ? "↳ " : "") + (t.title.isEmpty ? fallback : t.title)
        name.textColor = running ? Text.primary : Text.secondary

        var parts: [String] = [t.kind == .agent ? (t.type.isEmpty ? "agent" : t.type) : "command"]
        switch t.status {
        case .running:
            parts.append(t.lastTool.map { "using \($0)" }
                         ?? (t.background ? "working in the background" : "working"))
        case .completed: parts.append("done")
        case .failed: parts.append("failed")
        case .stopped: parts.append("stopped")
        }
        if t.toolUses > 0 { parts.append("\(t.toolUses) tool\(t.toolUses == 1 ? "" : "s")") }
        if t.tokens >= 1000 { parts.append("\(t.tokens / 1000)k tokens") }
        if t.durationMS >= 1000 {
            let s = t.durationMS / 1000
            parts.append(s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s")
        }
        detail.stringValue = parts.joined(separator: " · ")
        toolTip = t.summary.isEmpty ? nil : t.summary
    }

    override func mouseUp(with event: NSEvent) { onClick?() }
}

/// The agents and background commands of a chat: who is working, who is done.
final class AgentsPanel: NSView {
    /// A row was clicked; show its card in the conversation.
    var onPick: ((RunningTask) -> Void)?
    var onResize: (() -> Void)?

    private let box = ChatBox(radius: 12)
    private let column = NSStackView()
    private let header = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let more = NSTextField(labelWithString: "")
    private var rows: [String: AgentTaskRow] = [:]
    private var collapsed = false
    private var tasks: [RunningTask] = []
    private var zero: NSLayoutConstraint!
    /// Enough to see who is working without pushing the conversation away;
    /// "more" opens the rest.
    private static let fewRows = 6
    private static let allRows = 16
    private var showAll = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title.font = Fonts.sys(12, .semibold)
        title.textColor = Text.secondary
        chevron.contentTintColor = Text.muted
        more.font = Fonts.caption
        more.textColor = Text.muted
        header.setViews([title, chevron], in: .leading)
        header.spacing = 6
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 1
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        box.addSubview(column)
        zero = heightAnchor.constraint(equalToConstant: 0)
        let bottom = box.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottom,
            column.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            zero,
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ all: [RunningTask]) {
        guard all != tasks else { return }
        tasks = all
        render()
    }

    private func render() {
        let show = !tasks.isEmpty
        if isHidden == show {
            isHidden = !show
            zero.isActive = !show
        }
        guard show else { rows = [:]; column.setViews([], in: .top); onResize?(); return }

        let running = tasks.filter { $0.status == .running }
        let failed = tasks.filter { $0.status == .failed }.count
        let done = tasks.count - running.count - failed
        var head = ["Agents"]
        if !running.isEmpty { head.append("\(running.count) working") }
        if done > 0 { head.append("\(done) finished") }
        if failed > 0 { head.append("\(failed) failed") }
        title.stringValue = head.joined(separator: " · ")
        chevron.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down",
                                accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))

        var views: [NSView] = [header]
        if !collapsed {
            // the ones still working first, then the latest to finish
            let finished = tasks.filter { $0.status != .running }
            let shown = Array((running + finished.reversed())
                .prefix(showAll ? Self.allRows : Self.fewRows))
            var keep: [String: AgentTaskRow] = [:]
            for t in shown {
                let row = rows[t.id] ?? AgentTaskRow()
                row.update(t)
                row.onClick = { [weak self] in self?.onPick?(t) }
                keep[t.id] = row
                views.append(row)
            }
            rows = keep
            if tasks.count > shown.count {
                more.stringValue = "+ \(tasks.count - shown.count) more · click to show"
                views.append(more)
            } else if showAll, tasks.count > Self.fewRows {
                more.stringValue = "Show fewer"
                views.append(more)
            }
        }
        column.setViews(views, in: .top)
        column.setCustomSpacing(6, after: header)
        onResize?()
    }

    override func mouseUp(with event: NSEvent) {
        // the heading folds the list away
        let p = convert(event.locationInWindow, from: nil)
        let top = isFlipped ? p.y < 30 : p.y > bounds.height - 30
        if !top {
            // the "more" line at the bottom opens and closes the full list
            guard more.superview != nil, !collapsed,
                  more.convert(more.bounds, to: self).insetBy(dx: -200, dy: -4).contains(p)
            else { return }
            showAll.toggle()
            Motion.layout(superview, duration: Motion.quick) { self.render() }
            return
        }
        collapsed.toggle()
        Motion.layout(superview, duration: Motion.quick) { self.render() }
    }
}
