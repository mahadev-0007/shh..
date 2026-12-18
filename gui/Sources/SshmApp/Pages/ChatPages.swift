import AppKit
import ChatCore

/// "3h" for a list row.
func chatAgo(_ date: Date) -> String {
    let s = Date().timeIntervalSince(date)
    if s < 90 { return "now" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86_400 { return "\(Int(s / 3600))h" }
    if s < 86_400 * 30 { return "\(Int(s / 86_400))d" }
    let f = DateFormatter()
    f.dateFormat = "d MMM"
    return f.string(from: date)
}

/// What a server is known to hold, fetched once per server and shared by the
/// new-chat screen and the chat list.
final class ChatServerInfo {
    static let shared = ChatServerInfo()
    static let changed = Notification.Name("sshm.chatServerInfoChanged")

    private(set) var sessions: [String: [RemoteSession]] = [:]
    private var loading: Set<String> = []

    func home(_ server: Server) -> String? { RemoteClaude.cached(server)?.home }

    /// Claude Code's own model list per server (Fable, Opus, …), as its /model shows it.
    private var modelLists: [String: [ChatModel.Choice]] = [:]
    private var loadingModels: Set<String> = []

    /// Claude Code's slash commands per server, from the same answer.
    private var commandLists: [String: [ChatModel.Command]] = [:]
    func commands(_ server: Server) -> [ChatModel.Command] { commandLists[server.name] ?? [] }

    /// The server's own list once it has answered; the aliases until then.
    func models(_ server: Server) -> [ChatModel.Choice] {
        modelLists[server.name] ?? ChatModel.choices
    }

    /// Ask Claude Code on the server for its models, once per app run.
    func loadModels(_ server: Server) {
        let slug = server.name
        guard modelLists[slug] == nil, !loadingModels.contains(slug) else { return }
        loadingModels.insert(slug)
        RemoteClaude.os(server) { windows in
            let command = windows ? PowerShell.command(ChatModel.windowsListScript)
                                  : ClaudeCommand.loginWrap(ChatModel.listScript)
            ChatSSH.run(server: server, command: command) { [weak self] result in
                guard let self else { return }
                self.loadingModels.remove(slug)
                guard case .success(let out) = result else { return }
                let list = ChatModel.parseList(out)
                guard !list.isEmpty else { return }
                self.modelLists[slug] = list
                self.commandLists[slug] = ChatModel.parseCommands(out)
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
    }

    /// The model picker's menu for a server.
    func modelMenu(_ server: Server, current: String?,
                   pick: @escaping (String?) -> Void) -> NSMenu {
        loadModels(server)
        let menu = NSMenu()
        for m in models(server) {
            let item = ClosureMenuItem(m.label, checked: m.id == current) { pick(m.id) }
            item.toolTip = m.detail
            menu.addItem(item)
        }
        if modelLists[server.name] == nil {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem.heading("Asking Claude Code for its models…"))
        }
        return menu
    }

    /// Ask the server what it has, unless that is already known or under way.
    func load(_ server: Server, force: Bool = false) {
        let slug = server.name
        loadModels(server)
        guard force || sessions[slug] == nil, !loading.contains(slug) else { return }
        loading.insert(slug)
        if RemoteClaude.cached(server) == nil {
            RemoteClaude.check(server) { _ in
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }
        RemoteClaude.sessions(server) { [weak self] result in
            guard let self else { return }
            self.loading.remove(slug)
            if case .success(let found) = result { self.sessions[slug] = found }
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
}

// MARK: - new chat

/// The screen for a chat that doesn't exist yet: a greeting and the message
/// box, where the server, the folder and the permissions are chosen. Sending
/// the first message creates the chat.
final class NewChatView: ThemedView {
    /// server, folder, permissions, first message
    var onStart: ((ServerVM, String, PermissionPreset, String?, String, [URL]) -> Void)?
    /// Ask for a folder with the remote browser; call back with the choice.
    var onBrowse: ((ServerVM, String, @escaping (String) -> Void) -> Void)?
    var onAddServer: (() -> Void)?

    private let greeting = NSTextField(labelWithString: "What should we work on?")
    private let detail = NSTextField(labelWithString: "")
    private let composer = ChatComposer(placeholder: "Describe a task, ask a question, or !command")
    private let hint = NSTextField(labelWithString: "")
    private var width: NSLayoutConstraint!

    private var server: ServerVM?
    private var dir: String?
    private var preset: PermissionPreset = .auto
    private var model: String?
    private var store: ChatStore { ChatManager.shared.store }

    override init(frame: NSRect) {
        super.init(frame: frame)
        greeting.font = Fonts.rounded(26, .semibold)
        greeting.textColor = Text.primary
        greeting.alignment = .center
        detail.font = Fonts.body
        detail.textColor = Text.muted
        detail.alignment = .center
        detail.wraps(lines: 3)
        hint.stringValue = "Return sends · Shift-Return adds a line · "
            + "!command runs a shell command in the folder"
        hint.font = Fonts.micro
        hint.textColor = Text.muted
        hint.alignment = .center

        composer.onSubmit = { [weak self] in self?.submit($0) ?? false }
        composer.serverChip.makeMenu = { [weak self] in self?.serverMenu() }
        composer.folderChip.makeMenu = { [weak self] in self?.folderMenu() }
        composer.presetChip.makeMenu = { [weak self] in self?.presetMenu() }
        composer.modelChip.makeMenu = { [weak self] in
            guard let self, let server = self.server else { return nil }
            return ChatServerInfo.shared.modelMenu(server.server, current: self.model) {
                [weak self] in
                self?.model = $0
                self?.render()
            }
        }
        composer.slashCommands = { [weak self] in
            guard let server = self?.server else { return [] }
            return ChatController.appCommands.map(\.name)
                + ChatServerInfo.shared.commands(server.server).map(\.name)
        }
        composer.serverChip.toolTip = "The server. It follows the project; change it "
            + "to work in a folder on another machine."
        composer.presetChip.toolTip = "What Claude may do without asking"

        for v in [greeting, detail, composer, hint] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        // a constant set in layout(), never a rule tied to this view's width:
        // that would bound the window's content size
        width = composer.widthAnchor.constraint(equalToConstant: 600)
        let middle = composer.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 10)
        middle.priority = .defaultHigh
        NSLayoutConstraint.activate([
            composer.centerXAnchor.constraint(equalTo: centerXAnchor),
            width, middle,
            composer.topAnchor.constraint(greaterThanOrEqualTo: detail.bottomAnchor,
                                          constant: Space.lg),
            detail.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -Space.xl),
            detail.centerXAnchor.constraint(equalTo: centerXAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualTo: composer.widthAnchor),
            greeting.bottomAnchor.constraint(equalTo: detail.topAnchor, constant: -Space.sm),
            greeting.centerXAnchor.constraint(equalTo: centerXAnchor),
            greeting.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Space.lg),
            hint.topAnchor.constraint(equalTo: composer.bottomAnchor, constant: Space.sm),
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: composer.widthAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(infoChanged),
                                               name: ChatServerInfo.changed, object: nil)
        applyTheme()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func applyTheme() { layer?.backgroundColor = Ink.bg.cg(self) }

    override func layout() {
        let w = max(240, min(bounds.width - Space.page * 2, 760))
        if abs(width.constant - w) > 0.5 { width.constant = w }
        super.layout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        Motion.stagger([greeting, detail, composer, hint], step: 0.05)
    }

    func focusInput() { composer.focus() }

    @objc private func infoChanged() { render() }

    /// Start from the given place, or from wherever the last chat was.
    func prepare(server slug: String? = nil, dir newDir: String? = nil) {
        if let slug, let vm = AppModel.shared.serverVM(slug: slug) {
            choose(server: vm, dir: newDir)
        } else {
            refresh()
        }
    }

    /// Servers come and go; keep the choice valid.
    func refresh() {
        let servers = AppModel.shared.serverList
        if let s = server, let now = servers.first(where: { $0.slug == s.slug }) {
            server = now
        } else if let last = store.chats.first(where: { r in servers.contains { $0.slug == r.server } }),
                  let vm = servers.first(where: { $0.slug == last.server }) {
            choose(server: vm, dir: last.projectDir)
            return
        } else if let first = servers.first {
            choose(server: first, dir: nil)
            return
        } else {
            server = nil
            dir = nil
        }
        render()
    }

    private func choose(server vm: ServerVM, dir newDir: String?) {
        server = vm
        dir = newDir ?? store.chats.first { $0.server == vm.slug }?.projectDir
        preset = Self.startPreset(dir.map { store.workspace(server: vm.slug, projectDir: $0).preset })
        model = dir.flatMap { store.workspace(server: vm.slug, projectDir: $0).model }
        ChatServerInfo.shared.load(vm.server)
        render()
    }

    private func choose(dir raw: String) {
        guard let server else { return }
        var d = raw.trimmingCharacters(in: .whitespaces)
        guard !d.isEmpty, ShellQuote.isSafe(d) else { NSSound.beep(); return }
        // sessions are stored under the absolute path, so prefer that form
        let windows = RemoteClaude.isWindows(server.server)
        // Windows: one spelling, the one Claude Code stores its sessions under
        if windows { d = PowerShell.nativePath(d) }
        if let home = ChatServerInfo.shared.home(server.server), !home.isEmpty {
            if d == "~" { d = home }
            else if d.hasPrefix("~/") || d.hasPrefix("~\\") { d = home + d.dropFirst(1) }
        }
        if d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        if windows, d.count > 3, d.hasSuffix("\\") { d.removeLast() }
        dir = d
        preset = Self.startPreset(store.workspace(server: server.slug, projectDir: d).preset)
        model = store.workspace(server: server.slug, projectDir: d).model
        render()
        composer.focus()
    }

    /// A new chat starts in the folder's last mode, except Full trust: that
    /// is chosen again each time, on purpose. Auto otherwise.
    private static func startPreset(_ last: PermissionPreset?) -> PermissionPreset {
        guard let last, last != .fullTrust else { return .auto }
        return last
    }

    /// `/home/me/app` reads better as `~/app`.
    private func short(_ path: String) -> String {
        guard let server, let home = ChatServerInfo.shared.home(server.server), !home.isEmpty
        else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") || path.hasPrefix(home + "\\")
            ? "~" + path.dropFirst(home.count) : path
    }

    private func render() {
        composer.serverChip.title = server.map { "on \($0.title)" } ?? "Add a server"
        composer.serverChip.isPlaceholder = server == nil
        composer.folderChip.isHidden = server == nil
        composer.presetChip.isHidden = server == nil
        if let dir {
            let name = PowerShell.lastComponent(dir)
            composer.folderChip.title = project(at: dir)?.title ?? (name.isEmpty ? short(dir) : name)
            composer.folderChip.toolTip = dir
        } else {
            composer.folderChip.title = "Choose a project"
            composer.folderChip.toolTip = "The project folder Claude works in"
        }
        composer.folderChip.isPlaceholder = dir == nil
        composer.presetChip.title = preset.label
        composer.presetChip.tone = preset == .fullTrust ? Ink.warning : nil
        composer.modelChip.title = ChatModel.label(
            model, in: server.map { ChatServerInfo.shared.models($0.server) } ?? ChatModel.choices)
        composer.modelChip.isHidden = server == nil

        if let server {
            var line = "Runs on \(server.title)"
            if let dir {
                let name = PowerShell.lastComponent(dir)
                line += " in \(project(at: dir)?.title ?? (name.isEmpty ? short(dir) : name))"
            }
            detail.toolTip = dir
            let host = RemoteClaude.cached(server.server)
            if let host, !host.hasClaude {
                line = "Claude Code isn't installed on \(server.title) yet. Install it there "
                     + "and sign in by running claude once in a terminal."
                detail.textColor = Ink.error
            } else {
                line += ", over your SSH connection."
                detail.textColor = Text.muted
            }
            detail.stringValue = line
        } else {
            detail.stringValue = "Add a server that has Claude Code installed to start a chat."
            detail.textColor = Text.muted
        }
    }

    private func project(at path: String) -> ProjectVM? {
        AppModel.shared.projectList.first {
            !$0.isOrphan && $0.server?.slug == server?.slug && $0.project.path == path
        }
    }

    // MARK: - menus

    private func serverMenu() -> NSMenu? {
        let servers = AppModel.shared.serverList
        guard !servers.isEmpty else { onAddServer?(); return nil }
        let menu = NSMenu()
        for vm in servers {
            let item = ClosureMenuItem(vm.title, checked: vm.slug == server?.slug) { [weak self] in
                self?.choose(server: vm, dir: nil)
            }
            item.toolTip = vm.subtitle
            menu.addItem(item)
        }
        return menu
    }

    /// The main picker. A project carries its server with it, so one choice
    /// here usually settles both.
    private func folderMenu() -> NSMenu? {
        let menu = NSMenu()
        var seen = Set<String>()
        let key: (String, String) -> String = { "\($0)|\($1)" }
        let many = AppModel.shared.serverList.count > 1

        let projects = AppModel.shared.projectList.filter { !$0.isOrphan && $0.server != nil }
        if !projects.isEmpty {
            menu.addItem(ClosureMenuItem.heading("Projects"))
            for p in projects {
                guard let vm = p.server, seen.insert(key(vm.slug, p.project.path)).inserted
                else { continue }
                let path = p.project.path
                let item = ClosureMenuItem(
                    many ? "\(p.title)  ·  \(vm.title)" : p.title, symbol: "folder",
                    checked: vm.slug == server?.slug && path == dir) { [weak self] in
                    self?.choose(server: vm, dir: path)
                }
                item.toolTip = "\(vm.title): \(path)"
                menu.addItem(item)
            }
        }

        // folders chatted in before, on any server, then ones this server's
        // own Claude sessions used
        var recent: [(ServerVM, String)] = []
        for r in store.chats {
            guard let vm = AppModel.shared.serverVM(slug: r.server) else { continue }
            recent.append((vm, r.projectDir))
        }
        if let server {
            for s in ChatServerInfo.shared.sessions[server.slug] ?? [] { recent.append((server, s.cwd)) }
        }
        recent = recent.filter { seen.insert(key($0.0.slug, $0.1)).inserted }
        if !recent.isEmpty {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(ClosureMenuItem.heading("Recent folders"))
            for (vm, path) in recent.prefix(12) {
                let name = vm.slug == server?.slug ? short(path) : path
                let item = ClosureMenuItem(
                    many ? "\(name)  ·  \(vm.title)" : name, symbol: "clock",
                    checked: vm.slug == server?.slug && path == dir) { [weak self] in
                    self?.choose(server: vm, dir: path)
                }
                item.toolTip = "\(vm.title): \(path)"
                menu.addItem(item)
            }
        }

        if let server {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(ClosureMenuItem("Browse \(server.title)…", symbol: "folder.badge.gearshape") {
                [weak self] in
                guard let self else { return }
                self.onBrowse?(server, self.dir ?? "") { [weak self] in self?.choose(dir: $0) }
            })
            menu.addItem(ClosureMenuItem("Type a path…", symbol: "character.cursor.ibeam") {
                [weak self] in self?.askForPath()
            })
        }
        return menu.numberOfItems > 0 ? menu : nil
    }

    private func presetMenu() -> NSMenu {
        let menu = NSMenu()
        for p in PermissionPreset.allCases {
            let item = ClosureMenuItem(p.label, checked: p == preset) { [weak self] in
                self?.pick(preset: p)
            }
            item.toolTip = p.detail
            menu.addItem(item)
        }
        return menu
    }

    private func pick(preset p: PermissionPreset) {
        guard p == .fullTrust, p != preset, let window, let server else {
            preset = p
            render()
            return
        }
        let a = NSAlert()
        a.messageText = "Let Claude run anything on \(server.title)?"
        a.informativeText = "Full trust skips every permission check: Claude can run any "
            + "command and change any file this account can reach, without asking. "
            + "Use it only on machines that are yours."
        a.alertStyle = .warning
        a.addButton(withTitle: "Use Full Trust")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.preset = p }
            self?.render()
        }
    }

    private func askForPath() {
        guard let window else { return }
        let a = NSAlert()
        a.messageText = "Project folder"
        a.informativeText = "The folder on \(server?.title ?? "the server") to work in."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = "~/project  or  /srv/app"
        field.font = Fonts.mono(12)
        field.stringValue = dir.map(short) ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "Use Folder")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            self?.choose(dir: field.stringValue)
        }
    }

    // MARK: - sending

    private func submit(_ text: String) -> Bool {
        guard let server else { onAddServer?(); return false }
        guard let dir else {
            // the one thing still missing: ask for it where it is chosen
            composer.folderChip.shake()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.composer.folderChip.open()
            }
            return false
        }
        onStart?(server, dir, preset, model, text, composer.attachments)
        return true
    }
}

// MARK: - the chat section

/// The Chat section's one page. The sidebar lists the chats; this shows the
/// selected one, or the new-chat screen when none is.
final class ChatRootPageVC: PageViewController, NavigatingPage {
    var pushPage: ((PageViewController) -> Void)?
    var openSession: ((LaunchSpec, Bool) -> Void)?
    private lazy var draft = makeDraft()
    private var manager: ChatManager { ChatManager.shared }

    override func viewDidLoad() {
        super.viewDidLoad()
        pageTitle = "Chat"
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(selectionChanged),
                       name: .chatSelectionChanged, object: nil)
    }

    private func makeDraft() -> NewChatView {
        let v = NewChatView()
        v.onAddServer = { [weak self] in self?.shellController?.addServerFromAnywhere() }
        v.onBrowse = { [weak self] server, start, done in
            let browser = RemoteBrowserController(server: server, start: start)
            browser.onPick = done
            self?.presentAsSheet(browser)
        }
        v.onStart = { [weak self] server, dir, preset, model, text, files in
            guard let self else { return }
            self.manager.store.updateWorkspace(server: server.slug, projectDir: dir) {
                $0.preset = preset
                $0.model = model
            }
            guard let chat = self.manager.newChat(server: server.server, projectDir: dir)
            else { return }
            self.manager.select(chat.record.id)
            chat.submit(text, attachments: files)
        }
        return v
    }

    override var initialResponder: NSView? { current?.view ?? draft }

    private var current: ChatController? {
        guard let id = manager.selectedID, let record = manager.store.chat(id: id) else { return nil }
        return manager.controller(for: record)
    }

    override func handleModelChange() { draft.refresh() }

    override func reload() { show(animated: false) }

    @objc private func selectionChanged() {
        guard isViewLoaded, view.window != nil else { return }
        show(animated: true)
    }

    private func show(animated: Bool) {
        let chat = current
        let target: NSView = chat?.view ?? draft
        if let chat {
            chat.view.onTerminal = { [weak self, weak chat] in
                if let chat { self?.openTerminal(chat) }
            }
            pageTitle = chat.title
        } else {
            pageTitle = "Chat"
            if let from = manager.draftOrigin {
                draft.prepare(server: from.server, dir: from.dir)
                manager.draftOrigin = nil
            } else {
                draft.refresh()
            }
        }
        if animated, target.superview == nil || target.isHidden
            || target.superview?.isHidden == true {
            Motion.navigate(view, .fade)
        }
        setFullBleed(target, keep: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window != nil else { return }
            if let chat { chat.view.focusInput() } else { self.draft.focusInput() }
        }
    }

    /// A real terminal on the same server, starting in the project folder. It
    /// rides the same SSH connection as the chat; neither disturbs the other.
    private func openTerminal(_ controller: ChatController) {
        let vm = AppModel.shared.serverVM(slug: controller.server.name)
            ?? ServerVM(server: controller.server, meta: nil)
        let folder = PowerShell.lastComponent(controller.projectDir)
        let spec = LaunchSpec(server: controller.server, path: controller.projectDir,
                              agent: AppModel.shared.agents.first { $0.id == "shell" },
                              title: folder.isEmpty ? vm.title : folder,
                              subtitle: "\(vm.title) · Terminal",
                              icon: .mark("terminal"), accent: vm.accent, projectID: nil)
        openSession?(spec, true)
    }
}
