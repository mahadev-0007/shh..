import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var main: MainWindowController?

    func applicationDidFinishLaunching(_ n: Notification) {
        // the whole app, not just the window — otherwise popovers, menus and
        // open panels render light
        Theme.apply(mode: AppModel.shared.settings.theme)
        Theme.terminalFontSize = CGFloat(AppModel.shared.settings.fontSize)

        buildMenu()
        Updater.shared.start()
        Notifier.shared.configure()
        RemoteAccess.shared.resume()
        let c = MainWindowController()
        if ChatDev.isAutopilot {
            // a test run must not take the keyboard away from whoever is working
            NSApp.setActivationPolicy(.accessory)
            c.window?.orderBack(nil)
        } else {
            c.showWindow(nil)
            c.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        main = c
        ChatDev.startAutopilot(c)
    }

    /// shh://join?… links from an invite.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme == InviteCode.scheme }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        main?.joinInvite(link: url.absoluteString)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ n: Notification) {
        main?.root.shell.terminals.closeAll()
        ChatManager.shared.closeAll()
        MetaStore.shared.saveNow()
    }

    /// target: nil so every command walks the responder chain and whichever page
    /// or window controller can handle it, does.
    private func item(_ title: String, _ sel: Selector?, _ key: String,
                      _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = nil
        return i
    }

    private func buildMenu() {
        let bar = NSMenu()

        let appItem = NSMenuItem()
        let app = NSMenu()
        app.addItem(item("About shh", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""))
        app.addItem(item("Check for Updates…", #selector(MainWindowController.checkForUpdates(_:)), ""))
        app.addItem(.separator())
        app.addItem(item("Settings…", #selector(MainWindowController.showSettings(_:)), ","))
        app.addItem(.separator())
        app.addItem(item("Hide shh", #selector(NSApplication.hide(_:)), "h"))
        app.addItem(item("Quit shh", #selector(NSApplication.terminate(_:)), "q"))
        appItem.submenu = app
        bar.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "File")
        file.addItem(item("New…", #selector(MainWindowController.newItem(_:)), "n"))
        file.addItem(item("New Server…", #selector(MainWindowController.newServer(_:)), "n",
                          [.command, .shift]))
        file.addItem(item("Join with Invite…", #selector(MainWindowController.joinInvite(_:)), "j",
                          [.command, .shift]))
        file.addItem(.separator())
        file.addItem(item("Reload Config", #selector(MainWindowController.reloadConfig(_:)), "r"))
        file.addItem(.separator())
        file.addItem(item("Command Palette…", #selector(MainWindowController.commandPalette(_:)), "k"))
        fileItem.submenu = file
        bar.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        edit.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        edit.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        editItem.submenu = edit
        bar.addItem(editItem)

        let goItem = NSMenuItem()
        let go = NSMenu(title: "Go")
        // ⌘1…⌘9 belong to session tabs, as in a browser; sections take ⌃⌘
        let sectionKeys: NSEvent.ModifierFlags = [.command, .control]
        go.addItem(item("Dashboard", #selector(MainWindowController.showDashboard(_:)), "1", sectionKeys))
        go.addItem(item("Projects", #selector(MainWindowController.showProjects(_:)), "2", sectionKeys))
        go.addItem(item("Servers", #selector(MainWindowController.showServers(_:)), "3", sectionKeys))
        go.addItem(item("Sessions", #selector(MainWindowController.showSessions(_:)), "4", sectionKeys))
        go.addItem(item("Chat", #selector(MainWindowController.showChat(_:)), "5", sectionKeys))
        go.addItem(item("Files", #selector(MainWindowController.showFiles(_:)), "6", sectionKeys))
        go.addItem(item("Settings", #selector(MainWindowController.showSettings(_:)), "7", sectionKeys))
        go.addItem(.separator())
        go.addItem(item("Toggle Appearance", #selector(MainWindowController.toggleTheme(_:)), "t",
                        [.command, .option]))
        goItem.submenu = go
        bar.addItem(goItem)

        let winItem = NSMenuItem()
        let win = NSMenu(title: "Window")
        win.addItem(item("Close Tab", #selector(MainWindowController.closeSession(_:)), "w"))
        win.addItem(item("End Session…", #selector(MainWindowController.endSession(_:)), "w",
                         [.command, .option]))
        win.addItem(item("Reopen Closed Session",
                         #selector(MainWindowController.reopenClosedSession(_:)), "t",
                         [.command, .shift]))
        win.addItem(item("Duplicate Session",
                         #selector(MainWindowController.duplicateSession(_:)), "d",
                         [.command, .shift]))
        win.addItem(item("Browse Files", #selector(MainWindowController.browseFiles(_:)), "f",
                         [.command, .shift]))
        win.addItem(item("Next Session", #selector(MainWindowController.nextSession(_:)), "]",
                         [.command, .shift]))
        win.addItem(item("Previous Session", #selector(MainWindowController.prevSession(_:)), "[",
                         [.command, .shift]))
        let pick = NSMenu(title: "Go to Session")
        for n in 1...9 {
            let i = item(n == 9 ? "Last Session" : "Session \(n)",
                         #selector(MainWindowController.selectSessionNumber(_:)), "\(n)")
            i.tag = n
            pick.addItem(i)
        }
        let pickItem = NSMenuItem(title: "Go to Session", action: nil, keyEquivalent: "")
        pickItem.submenu = pick
        win.addItem(pickItem)
        win.addItem(.separator())
        win.addItem(item("Focus Mode", #selector(MainWindowController.toggleFocusMode(_:)), "f",
                         [.command, .control]))
        win.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f",
                         [.command, .control, .shift]))
        win.addItem(.separator())
        win.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        winItem.submenu = win
        bar.addItem(winItem)

        NSApp.mainMenu = bar
        NSApp.windowsMenu = win
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
