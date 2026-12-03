import AppKit
import ChatCore

/// Development aids for chat mode. Only `localShell` exists in a release
/// build, and there it is always false.
enum ChatDev {
    #if DEBUG
    /// SSHM_CHAT_LOCAL=1 runs every chat channel in a local shell instead of
    /// over ssh, so the whole chat UI can be exercised on a machine with no
    /// server to hand.
    static let localShell = ProcessInfo.processInfo.environment["SSHM_CHAT_LOCAL"] == "1"

    /// SSHM_CHAT_AUTOPILOT="<folder>|step|step…" opens a chat in that folder
    /// and plays the steps, writing a PNG of the window to SSHM_CHAT_SHOTS
    /// after each one. A step is a message, a `!command`, or one of
    /// `@stop=<seconds>` (press Stop that long into the next turn), `@debug`
    /// (toggle the debug pane), `@wait=<seconds>`, `@home` (go back to the
    /// chat list), `@resume` (close the chat and open it again).
    /// Set by the autopilot's `@offline` step: every channel fails as an
    /// unreachable server would, until `@online`.
    /// SSHM_CHAT_EXPAND=1 opens subagent cards, for screenshots.
    static let expandAgents = ProcessInfo.processInfo.environment["SSHM_CHAT_EXPAND"] == "1"
    static var offline = ProcessInfo.processInfo.environment["SSHM_CHAT_OFFLINE"] == "1"

    static var isAutopilot: Bool {
        !(ProcessInfo.processInfo.environment["SSHM_CHAT_AUTOPILOT"] ?? "").isEmpty
    }

    static func startAutopilot(_ window: MainWindowController) {
        let env = ProcessInfo.processInfo.environment
        guard let plan = env["SSHM_CHAT_AUTOPILOT"], !plan.isEmpty else { return }
        var steps = plan.components(separatedBy: "|")
        let dir = steps.removeFirst()
        let shots = URL(fileURLWithPath: env["SSHM_CHAT_SHOTS"] ?? NSTemporaryDirectory())
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        var shot = 0
        let root = window.root

        // SSHM_CHAT_WIDTH tries the layout at another window width; the saved
        // frame is put back on the way out, since it is shared with the real app
        let original = window.window?.frame
        if let w = env["SSHM_CHAT_WIDTH"].flatMap(Double.init), let win = window.window {
            var f = win.frame
            f.size.width = w
            win.setFrame(f, display: true)
        }
        atexit_b { if let original { window.window?.setFrame(original, display: false) } }

        func snap(_ name: String) {
            if let win = window.window, let content = win.contentView {
                print("window \(Int(win.frame.width)) content \(Int(content.frame.width)) "
                    + "fitting \(Int(content.fittingSize.width)) "
                    + "page \(Int(root.shell.view.frame.width))")
            }
            guard let view = window.window?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            shot += 1
            let file = shots.appendingPathComponent(String(format: "%02d-%@.png", shot, name))
            try? rep.representation(using: .png, properties: [:])?.write(to: file)
        }

        root.go(to: .chat)
        guard let server = ServerStore.shared.servers.first else {
            print("autopilot: no server in servers.conf"); exit(3)
        }
        var chat: ChatController?
        func openChat(_ c: ChatController?) {
            chat = c
            guard let c else { return }
            ChatManager.shared.select(c.record.id)
        }
        if env["SSHM_CHAT_REOPEN"] == "1", let last = ChatManager.shared.store.chats.first {
            openChat(ChatManager.shared.controller(for: last))
        } else {
            openChat(ChatManager.shared.newChat(server: server, projectDir: dir))
            // as the new-chat screen does: create the chat and send at once
            if let first = env["SSHM_CHAT_FIRST"] { chat?.submit(first) }
        }

        func after(_ seconds: Double, _ body: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body)
        }

        /// How long the window is stuck: the work itself, then the layout
        /// and drawing that follow it.
        func timed(_ label: String, _ body: () -> Void) {
            let t0 = CFAbsoluteTimeGetCurrent()
            body()
            let t1 = CFAbsoluteTimeGetCurrent()
            DispatchQueue.main.async { DispatchQueue.main.async {
                let t2 = CFAbsoluteTimeGetCurrent()
                print(String(format: "timing: %@ sync %.0f ms, then %.0f ms", label,
                             (t1 - t0) * 1000, (t2 - t1) * 1000))
            } }
        }

        var stopAfter: Double?
        func next() {
            guard let c = chat else { exit(3) }
            guard !steps.isEmpty else {
                after(1.0) { snap("final"); after(0.3) { exit(0) } }
                return
            }
            let step = steps.removeFirst()
            if step.hasPrefix("@stop=") {
                stopAfter = Double(step.dropFirst(6)); next()
            } else if step.hasPrefix("@wait=") {
                after(Double(step.dropFirst(6)) ?? 1) { snap("wait"); next() }
            } else if step.hasPrefix("@up=") {
                // scroll the conversation up from the bottom by that many points
                // the conversation is the tallest scroll view in the chat
                func all(_ v: NSView) -> [NSScrollView] {
                    (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(all)
                }
                func find(_ v: NSView) -> NSScrollView? {
                    all(v).filter { !$0.isHiddenOrHasHiddenAncestor }
                        .max { $0.frame.height < $1.frame.height }
                }
                if let s = find(c.view), let doc = s.documentView {
                    let y = max(0, doc.frame.height - s.contentView.bounds.height
                                   - (Double(step.dropFirst(4)) ?? 0))
                    s.contentView.scroll(to: NSPoint(x: 0, y: y))
                    s.reflectScrolledClipView(s.contentView)
                }
                after(0.6) { snap("up"); next() }
            } else if step.hasPrefix("@sendfile=") {
                // "@sendfile=<local path>::<message>": a message with one attachment
                let parts = String(step.dropFirst(10)).components(separatedBy: "::")
                c.submit(parts.count > 1 ? parts[1] : "",
                         attachments: [URL(fileURLWithPath: parts[0])])
                after(1.5) { snap("sendfile"); next() }
            } else if step == "@sendnow" {
                c.sendQueuedNow()
                after(1.0) { snap("sendnow"); next() }
            } else if step == "@offline" {
                ChatDev.offline = true
                c.simulateDrop()
                after(1.0) { snap("offline"); next() }
            } else if step == "@online" {
                ChatDev.offline = false
                after(0.2) { next() }
            } else if step == "@reconnect" {
                c.reconnect()
                after(1.5) { snap("reconnect"); next() }
            } else if step == "@debug" {
                c.view.perform(Selector(("toggleDebugForTesting")))
                after(0.6) { snap("debug"); next() }
            } else if step == "@earlier" {
                func find(_ v: NSView) -> SoftButton? {
                    if let b = v as? SoftButton, b.title.hasPrefix("Show "), !b.isHidden { return b }
                    for sub in v.subviews { if let b = find(sub) { return b } }
                    return nil
                }
                if let b = find(c.view) { timed("earlier") { b.onClick?() } }
                after(1.0) { snap("earlier"); next() }
            } else if step == "@home" {
                timed("home") { ChatManager.shared.select(nil) }
                after(0.8) { snap("home"); next() }
            } else if step.hasPrefix("@pick=") {
                // open the Nth chat in the list, newest first
                let all = ChatManager.shared.store.chats
                let arg = String(step.dropFirst(6))
                // a number, or the start of a chat's title
                let n = Int(arg) ?? all.firstIndex { $0.title.hasPrefix(arg) } ?? all.count
                guard n < all.count else { next(); return }
                timed("pick \(n) \(all[n].title.prefix(24))") {
                    openChat(ChatManager.shared.controller(for: all[n]))
                }
                after(1.2) { snap("pick"); next() }
            } else if step == "@resume" {
                let id = c.record.id
                ChatManager.shared.close(id: id)
                after(0.5) {
                    openChat(ChatManager.shared.store.chat(id: id)
                        .flatMap { ChatManager.shared.controller(for: $0) })
                    after(1.0) { snap("resumed"); next() }
                }
            } else if step == "@drop" {
                c.simulateDrop()
                after(1.0) { snap("dropped"); next() }
            } else if step == "@quit" {
                snap("quit"); after(0.3) { exit(0) }
            } else if step.hasPrefix("@send=") {
                // send without waiting for the turn to end
                c.submit(String(step.dropFirst(6)))
                after(1.0) { next() }
            } else if step == "@turnend" {
                if c.engine.state != .working { after(0.8) { snap("turn"); next() }; return }
                c.engine.onTurnEnd = { _ in
                    c.engine.onTurnEnd = nil
                    after(0.8) { snap("turn"); next() }
                }
            } else if step.hasPrefix("@prompt=") {
                // wait for Claude to ask, snap it, then answer: allow, always,
                // deny, or (for questions) first
                let how = String(step.dropFirst(8))
                func poll(_ left: Int) {
                    guard let card = c.engine.transcript.pendingPrompt else {
                        if left > 0 { after(0.5) { poll(left - 1) } } else { snap("noprompt"); next() }
                        return
                    }
                    after(0.8) {
                        snap("prompt")
                        if card.isQuestion && how != "deny" {
                            c.answerPrompt(id: card.id, allow: true, answers: card.questions.map {
                                ($0.question, $0.options.first?.label ?? "yes")
                            })
                        } else {
                            c.answerPrompt(id: card.id, allow: how != "deny", always: how == "always")
                        }
                        after(0.8) { snap("answered"); next() }
                    }
                }
                poll(120)
            } else if step == "@stopshell" {
                if case .shell(let card)? = c.engine.transcript.items.last {
                    c.stopShell(id: card.id)
                }
                after(1.5) { snap("stopped"); next() }
            } else if step.hasPrefix("!") {
                c.submit(step)
                after(4.0) { snap("shell"); next() }
            } else {
                c.engine.onTurnEnd = { _ in
                    c.engine.onTurnEnd = nil
                    after(0.8) { snap("turn"); next() }
                }
                c.submit(step)
                after(2.5) { snap("streaming") }
                if let s = stopAfter {
                    stopAfter = nil
                    after(s) { c.stop() }
                }
            }
        }
        after(1.5) { snap("opened"); next() }
    }
    /// SSHM_CHAT_MODEL picks a cheaper model for test runs.
    static let model = ProcessInfo.processInfo.environment["SSHM_CHAT_MODEL"]
    #else
    static let model: String? = nil
    static let isAutopilot = false
    static let localShell = false
    static let offline = false
    static let expandAgents = false
    static func startAutopilot(_ window: MainWindowController) {}
    #endif
}
