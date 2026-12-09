import AppKit
import ChatCore

/// One line in the sidebar's chat list.
private struct ChatListEntry: Equatable {
    enum Kind { case heading, chat, remote }
    var kind: Kind
    var id: String
    var title: String
    var detail = ""
    enum Activity { case none, working, waiting, offline }
    var activity = Activity.none
    var selected = false
    var dimmed = false
}

private final class ChatListRow: ThemedView {
    var onClick: (() -> Void)?
    var makeMenu: (() -> NSMenu?)?
    private let entry: ChatListEntry
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(_ entry: ChatListEntry) {
        self.entry = entry
        super.init(frame: .zero)
        softCorners(9)
        translatesAutoresizingMaskIntoConstraints = false
        title.stringValue = entry.title
        title.font = Fonts.sys(12.5, .medium)
        title.truncates(.byTruncatingTail)
        detail.stringValue = entry.detail
        detail.font = Fonts.micro
        detail.truncates(.byTruncatingMiddle)
        let texts = NSStackView(views: [title, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(texts)
        // what the chat is doing, at a glance: a spinner while Claude works,
        // an amber dot while it waits for an answer
        var trailing = trailingAnchor
        var mark: NSView?
        switch entry.activity {
        case .working:
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = false
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinner.widthAnchor.constraint(equalToConstant: 14).isActive = true
            spinner.heightAnchor.constraint(equalToConstant: 14).isActive = true
            spinner.startAnimation(nil)
            spinner.toolTip = "Claude is working"
            mark = spinner
        case .waiting:
            let dot = StatusDot(.warning, size: 8)
            dot.toolTip = "Waiting for your answer"
            mark = dot
        case .none, .offline:
            break
        }
        if let mark {
            addSubview(mark)
            NSLayoutConstraint.activate([
                mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                mark.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            trailing = mark.leadingAnchor
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            texts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailing, constant: -8),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = entry.title
        alphaValue = entry.dimmed ? 0.5 : 1
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() {
        layer?.backgroundColor = (entry.selected ? Ink.hover
                                  : (hovering ? Ink.hover.withAlphaComponent(0.6)
                                              : NSColor.clear)).cg(self)
        layer?.borderWidth = entry.selected ? 1 : 0
        layer?.borderColor = Ink.border.cg(self)
        title.textColor = entry.selected || hovering || entry.activity != .none
            ? Text.primary : Text.secondary
        switch entry.activity {
        case .working: detail.textColor = Ink.accent
        case .waiting: detail.textColor = Ink.warning
        case .offline, .none: detail.textColor = Text.muted
        }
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
    override func mouseDown(with event: NSEvent) { Motion.press(self, down: true, scale: 0.98) }
    override func mouseUp(with event: NSEvent) {
        Motion.press(self, down: false)
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
}

/// The sidebar while the Chat section is open: new chat, a filter, and every
/// chat, newest first. Picking one shows it on the right.
final class ChatListPanel: NSView {
    /// Back to the app's main menu.
    var onBack: (() -> Void)?

    private let search = SoftTextField(placeholder: "Search chats")
    private let filter = PickerChip(symbol: "line.3.horizontal.decrease", maxWidth: 208)
    private let list = NSStackView()
    private let doc = FlippedView()
    private var serverFilter: String?
    private var query = ""
    private var shown: [ChatListEntry] = []
    private var remote: [String: RemoteSession] = [:]
    private var manager: ChatManager { ChatManager.shared }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let back = SoftButton("Menu", symbol: "chevron.left", style: .quiet)
        back.onClick = { [weak self] in self?.onBack?() }
        back.toolTip = "Back to the main menu"
        let new = SoftButton("New chat", symbol: "square.and.pencil", style: .secondary)
        new.onClick = { [weak self] in self?.newChat() }
        new.toolTip = "Start a new chat"

        search.onChange = { [weak self] in
            self?.query = $0.trimmingCharacters(in: .whitespaces).lowercased()
            self?.rebuild()
        }
        filter.makeMenu = { [weak self] in self?.filterMenu() }
        filter.toolTip = "Show chats from one server"

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        let scroll = makeScrollView(doc)

        let top = NSStackView(views: [back, NSView(), new])
        top.alignment = .centerY
        for v in [top, search, filter, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor),
            top.leadingAnchor.constraint(equalTo: leadingAnchor),
            top.trailingAnchor.constraint(equalTo: trailingAnchor),
            search.topAnchor.constraint(equalTo: top.bottomAnchor, constant: Space.md),
            search.leadingAnchor.constraint(equalTo: leadingAnchor),
            search.trailingAnchor.constraint(equalTo: trailingAnchor),
            filter.topAnchor.constraint(equalTo: search.bottomAnchor, constant: Space.sm),
            filter.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: Space.sm),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            list.topAnchor.constraint(equalTo: doc.topAnchor),
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -Space.sm),
        ])
        let nc = NotificationCenter.default
        for name in [Notification.Name.chatsChanged, .chatSelectionChanged, ChatServerInfo.changed] {
            nc.addObserver(self, selector: #selector(changed), name: name, object: nil)
        }
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() { rebuild() }

    private func newChat() {
        if let serverFilter { manager.draftOrigin = (serverFilter, nil) }
        manager.select(nil)
    }

    // MARK: - contents

    private func group(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if date.timeIntervalSinceNow > -7 * 86_400 { return "This week" }
        return "Older"
    }

    private func matches(_ parts: String...) -> Bool {
        query.isEmpty || parts.contains { $0.lowercased().contains(query) }
    }

    private func entries() -> [ChatListEntry] {
        var out: [ChatListEntry] = []
        var lastGroup = ""
        for r in manager.store.chats {
            if let serverFilter, r.server != serverFilter { continue }
            // a chat nothing was ever said in isn't worth a row
            if r.title == "New chat", r.sessionID == nil, r.id != manager.selectedID,
               manager.controller(id: r.id) == nil { continue }
            let vm = AppModel.shared.serverVM(slug: r.server)
            let server = vm?.title ?? r.server
            guard matches(r.title, server, r.projectDir) else { continue }
            let when = Date(timeIntervalSince1970: r.lastUsed)
            let g = group(when)
            if g != lastGroup {
                lastGroup = g
                out.append(ChatListEntry(kind: .heading, id: "h:" + g, title: g))
            }
            var activity = ChatListEntry.Activity.none
            if let live = manager.controller(id: r.id) {
                if live.engine.transcript.pendingPrompt != nil { activity = .waiting }
                else if live.isBusy { activity = .working }
                else if case .disconnected = live.engine.state { activity = .offline }
            }
            let folder = (r.projectDir as NSString).lastPathComponent
            let place = (serverFilter == nil ? "\(server) · " : "") + folder
            let detail: String
            switch activity {
            case .working: detail = "Working… · \(place)"
            case .waiting: detail = "Waiting for your answer · \(place)"
            case .offline: detail = "Disconnected · \(place)"
            case .none: detail = "\(place) · \(chatAgo(when))"
            }
            out.append(ChatListEntry(
                kind: .chat, id: r.id, title: r.title, detail: detail,
                activity: activity, selected: r.id == manager.selectedID, dimmed: vm == nil))
        }

        // sessions Claude Code has on the server that this app hasn't opened
        remote = [:]
        if let serverFilter, let vm = AppModel.shared.serverVM(slug: serverFilter) {
            let unknown = (ChatServerInfo.shared.sessions[serverFilter] ?? []).filter {
                manager.store.chat(server: serverFilter, sessionID: $0.sessionID) == nil
                    && matches($0.title, $0.cwd)
            }
            if !unknown.isEmpty {
                out.append(ChatListEntry(kind: .heading, id: "h:remote",
                                         title: "Started on \(vm.title)"))
                for s in unknown.prefix(40) {
                    remote[s.sessionID] = s
                    out.append(ChatListEntry(
                        kind: .remote, id: s.sessionID, title: s.title,
                        detail: "\((s.cwd as NSString).lastPathComponent) · \(chatAgo(s.modified))"))
                }
            }
        }
        if out.isEmpty {
            out.append(ChatListEntry(kind: .heading, id: "h:none",
                                     title: query.isEmpty ? "No chats yet" : "No matches"))
        }
        return out
    }

    private func rebuild() {
        let serverTitle = serverFilter.flatMap { AppModel.shared.serverVM(slug: $0)?.title }
        if serverFilter != nil && serverTitle == nil { serverFilter = nil }
        filter.title = serverTitle ?? "All servers"

        let next = entries()
        guard next != shown else { return }
        // rows change one at a time far more often than the list is replaced;
        // only a different set of rows is worth a fade
        if next.map(\.id) != shown.map(\.id), window != nil { Motion.crossfade(doc) }
        shown = next
        list.arrangedSubviews.forEach { list.removeArrangedSubview($0); $0.removeFromSuperview() }
        for e in next {
            let view: NSView
            if e.kind == .heading {
                let l = NSTextField(labelWithString: e.title)
                l.font = Fonts.sys(10.5, .semibold)
                l.textColor = Text.muted
                let box = NSView()
                l.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(l)
                NSLayoutConstraint.activate([
                    box.heightAnchor.constraint(equalToConstant: 26),
                    l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                    l.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
                ])
                view = box
            } else {
                let row = ChatListRow(e)
                row.onClick = { [weak self] in self?.open(e) }
                row.makeMenu = { [weak self] in self?.rowMenu(e) }
                view = row
            }
            view.translatesAutoresizingMaskIntoConstraints = false
            list.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }

    private func open(_ e: ChatListEntry) {
        switch e.kind {
        case .chat:
            guard let record = manager.store.chat(id: e.id),
                  manager.controller(for: record) != nil else { NSSound.beep(); return }
            manager.select(e.id)
        case .remote:
            guard let slug = serverFilter, let vm = AppModel.shared.serverVM(slug: slug),
                  let session = remote[e.id],
                  let chat = manager.resume(server: vm.server, session: session) else { return }
            manager.select(chat.record.id)
        case .heading:
            break
        }
    }

    private func rowMenu(_ e: ChatListEntry) -> NSMenu? {
        guard e.kind == .chat else { return nil }
        let menu = NSMenu()
        if manager.controller(id: e.id) != nil {
            menu.addItem(ClosureMenuItem("Close Chat") { [weak self] in
                self?.manager.close(id: e.id)
            })
        }
        menu.addItem(ClosureMenuItem("Rename…") { [weak self] in
            guard let self, let window = self.window else { return }
            self.manager.askToRename(id: e.id, in: window)
        })
        menu.addItem(ClosureMenuItem("Delete Chat") { [weak self] in
            self?.manager.delete(id: e.id)
        })
        return menu
    }

    // MARK: - filter

    private func filterMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("All servers", checked: serverFilter == nil) { [weak self] in
            self?.setFilter(nil)
        })
        menu.addItem(.separator())
        for vm in AppModel.shared.serverList {
            menu.addItem(ClosureMenuItem(vm.title, checked: vm.slug == serverFilter) {
                [weak self] in self?.setFilter(vm.slug)
            })
        }
        if let slug = serverFilter, let vm = AppModel.shared.serverVM(slug: slug) {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Refresh from \(vm.title)", symbol: "arrow.clockwise") {
                ChatServerInfo.shared.load(vm.server, force: true)
            })
            menu.addItem(ClosureMenuItem("Clean Up Chats on \(vm.title)…", symbol: "trash") {
                [weak self] in self?.cleanUp(vm)
            })
        }
        return menu
    }

    private func setFilter(_ slug: String?) {
        serverFilter = slug
        if let slug, let vm = AppModel.shared.serverVM(slug: slug) {
            ChatServerInfo.shared.load(vm.server)
        }
        rebuild()
    }

    /// Chats run in tmux so they survive a dropped connection, which means
    /// they stay on the server until someone ends them.
    private func cleanUp(_ vm: ServerVM) {
        guard let window else { return }
        let a = NSAlert()
        a.messageText = "Clean up chats on \(vm.title)?"
        a.informativeText = "This stops Claude Code for every chat on this server that "
            + "isn't open in the app right now, and deletes their working files in "
            + "~/.sshclaude. The conversations themselves stay resumable."
        a.addButton(withTitle: "Clean Up")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            let open = self.manager.openChats
                .filter { $0.server.name == vm.slug }.map(\.record.id)
            RemoteClaude.cleanUp(vm.server, keeping: open) { [weak self] result in
                guard let window = self?.window else { return }
                let done = NSAlert()
                switch result {
                case .success(let n):
                    done.messageText = n == 0 ? "Nothing to clean up"
                        : "Removed \(n) chat\(n == 1 ? "" : "s") from the server"
                case .failure(let e):
                    done.messageText = "Couldn't clean up"
                    done.informativeText = e.localizedDescription
                }
                done.beginSheetModal(for: window)
            }
        }
    }
}
