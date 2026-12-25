import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let model = AppModel()
    lazy var actions = Actions(model: model)
    private var main: MainWindowController!
    private var settings: NSWindow?
    private var background: BackgroundRefresh?
    private var volumes: VolumeMonitor?
    /// Files and URLs received before the library opens.
    private var pending: URL?

    func applicationDidFinishLaunching(_ n: Notification) {
        main = MainWindowController(model: model, actions: actions)
        actions.window = main
        NSApp.mainMenu = MainMenu.make(self)
        model.observe { [weak self] e in
            switch e {
            case .phase: self?.updateBadge(); self?.openPending()
            case .counts, .subscriptions: self?.updateBadge()
            default: break
            }
        }
        main.reopen()
        volumes = VolumeMonitor(model: model)
        Task {
            await model.start()
            log("first list")
            background = BackgroundRefresh(model: model)
            await model.autoRefresh()
        }
    }

    private func updateBadge() {
        let n = model.phase == .ready ? model.unreadCount(.all) : 0
        let s = Theme.count(n).nonEmpty
        if NSApp.dockTile.badgeLabel != s { NSApp.dockTile.badgeLabel = s }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ a: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool { main.reopen(); return false }

    /// Finish pending writes and close the database before quitting.
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.closeLibrary()
            a.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func application(_ a: NSApplication, open urls: [URL]) {
        // Show one dialog at a time.
        pending = urls.first
        openPending()
    }

    private func openPending() {
        guard let u = pending, main != nil, model.phase == .ready else { return }
        pending = nil
        // On first launch, wait until the main window appears.
        DispatchQueue.main.async { [self] in
            main.reopen()
            if u.isFileURL { actions.importOPML(u) } else { actions.follow(u.absoluteString) }
        }
    }

    func applicationDockMenu(_ s: NSApplication) -> NSMenu? {
        let m = NSMenu()
        m.addItem(ActionItem("Refresh All") { [model] in model.refresh() })
        m.addItem(ActionItem("Follow Source…") { [self] in main.reopen(); actions.follow(nil) })
        return m
    }

    /// Set MOLEFEED_TIMING to print timing data for measure.sh.
    private func log(_ s: String) {
        guard ProcessInfo.processInfo.environment["MOLEFEED_TIMING"] != nil else { return }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&mib, 4, &info, &size, nil, 0)
        let t = info.kp_proc.p_starttime, start = Double(t.tv_sec) + Double(t.tv_usec) / 1e6
        FileHandle.standardError.write(Data("\(s): \(Int((Date().timeIntervalSince1970 - start) * 1000)) ms\n".utf8))
    }

    // MARK: Menu commands

    @objc func showSettings() {
        if settings == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model, actions: actions)))
            w.styleMask = [.titled, .closable]
            w.title = "Settings"
            w.isReleasedWhenClosed = false
            w.center()
            settings = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.settings = nil } }
        }
        settings?.makeKeyAndOrderFront(nil)
    }
    @objc func showMain() { main.reopen() }
    @objc func followSource() { main.reopen(); actions.follow(nil) }
    @objc func newFolder() { actions.newFolder() }
    @objc func importOPML() { main.reopen(); actions.importOPML() }
    @objc func exportOPML() { main.reopen(); actions.exportOPML() }
    @objc func organize() { main.reopen(); actions.organize() }
    @objc func searchArticles() { main.reopen(); if case .feed? = model.currentScope { model.search.scope = model.currentScope! }; model.go(.search) }
    @objc func filterFeeds() { main.focusFilter() }
    @objc func titleOnly() { model.setView { $0.layout = .titleOnly } }
    @objc func magazine() { model.setView { $0.layout = .magazine } }
    @objc func unreadOnly() { model.setView { $0.unreadOnly.toggle() } }
    @objc func toggleSidebar() { main.toggleSidebar() }
    @objc func larger() { main.reader.zoom(1) }
    @objc func smaller() { main.reader.zoom(-1) }
    @objc func defaultSize() { main.reader.zoom(0) }
    @objc func goTo() { main.reopen(); main.showGoTo() }
    @objc func goBack() { model.goBack() }
    @objc func goForward() { model.goForward() }
    @objc func today() { model.go(.scope(.today)) }
    @objc func all() { model.go(.scope(.all)) }
    @objc func readLater() { model.go(.scope(.readLater)) }
    @objc func recentlyRead() { model.go(.scope(.recentlyRead)) }
    @objc func nextSource() { model.stepScope(1) }
    @objc func previousSource() { model.stepScope(-1) }
    @objc func refreshAll() { model.refresh() }
    @objc func markAllRead() { model.markAllRead() }
    @objc func nextArticle() { model.step(1, open: true) }
    @objc func previousArticle() { model.step(-1, open: true) }
    @objc func toggleRead() { model.toggleRead() }
    @objc func toggleSaved() { model.toggleSaved() }
    @objc func hideArticle() { model.hide() }
    @objc func openInBrowser() { if let id = model.target { actions.openInBrowser(id, background: false) } }
    @objc func copyLink() { if let u = model.target.flatMap({ model.article($0) })?.url { copyText(u) } }
    @objc func shortcuts() { main.reopen(); actions.shortcuts() }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        guard let a = i.action, a != #selector(showSettings), a != #selector(showMain) else { return true }
        guard model.phase == .ready, main?.window?.attachedSheet == nil else { return false }
        let view = model.currentView
        switch a {
        case #selector(toggleRead), #selector(toggleSaved), #selector(hideArticle), #selector(openInBrowser), #selector(copyLink): return model.target != nil
        case #selector(titleOnly): i.state = view.layout == .titleOnly ? .on : .off; return model.page != .search
        case #selector(magazine): i.state = view.layout == .magazine ? .on : .off; return model.page != .search
        case #selector(unreadOnly): i.state = view.unreadOnly ? .on : .off; return model.currentScope?.isChronicle == false
        case #selector(markAllRead): return model.currentScope?.isChronicle == false
        case #selector(toggleSidebar): i.title = Settings.sidebarHidden ? "Show Sidebar" : "Hide Sidebar"; return true
        case #selector(exportOPML): return !model.subs.feeds.isEmpty
        default: return true
        }
    }
}

@MainActor
enum MainMenu {
    static func make(_ d: AppDelegate) -> NSMenu {
        let bar = NSMenu()
        func item(_ t: String, _ s: Selector?, _ k: String = "", _ m: NSEvent.ModifierFlags = .command, target: AnyObject? = d) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: s, keyEquivalent: k)
            i.keyEquivalentModifierMask = m
            i.target = target
            return i
        }
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let i = NSMenuItem()
            i.submenu = m
            bar.addItem(i)
            return m
        }
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        _ = menu("MoleFeed", [
            item("About MoleFeed", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: nil), .separator(),
            item("Settings…", #selector(AppDelegate.showSettings), ","), .separator(), services, .separator(),
            item("Hide MoleFeed", #selector(NSApplication.hide(_:)), "h", target: nil), item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: nil),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: nil), .separator(), item("Quit MoleFeed", #selector(NSApplication.terminate(_:)), "q", target: nil),
        ])
        _ = menu("File", [
            item("Follow Sources…", #selector(AppDelegate.followSource), "n"), item("New Folder…", #selector(AppDelegate.newFolder), "n", [.command, .shift]), item("Organize Sources…", #selector(AppDelegate.organize)), .separator(),
            item("Import OPML…", #selector(AppDelegate.importOPML)), item("Export OPML…", #selector(AppDelegate.exportOPML)), .separator(),
            item("Refresh All", #selector(AppDelegate.refreshAll), "r"), .separator(), item("Close Window", #selector(NSWindow.performClose(_:)), "w", target: nil),
        ])
        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z", target: nil), item("Redo", Selector(("redo:")), "z", [.command, .shift], target: nil), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x", target: nil), item("Copy", #selector(NSText.copy(_:)), "c", target: nil), item("Paste", #selector(NSText.paste(_:)), "v", target: nil),
            item("Select All", #selector(NSText.selectAll(_:)), "a", target: nil), .separator(),
            item("Search Articles", #selector(AppDelegate.searchArticles), "f"), item("Filter Feeds", #selector(AppDelegate.filterFeeds), "f", [.command, .option]),
        ])
        _ = menu("View", [
            item("Title Only", #selector(AppDelegate.titleOnly), "1"), item("Magazine", #selector(AppDelegate.magazine), "2"), .separator(), item("Unread Only", #selector(AppDelegate.unreadOnly)), .separator(),
            item("Larger Text", #selector(AppDelegate.larger), "+"), item("Smaller Text", #selector(AppDelegate.smaller), "-"), item("Default Text Size", #selector(AppDelegate.defaultSize), "0"), .separator(),
            item("Hide Sidebar", #selector(AppDelegate.toggleSidebar), "s", [.command, .control]), item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control], target: nil),
        ])
        _ = menu("Go", [
            item("Go to…", #selector(AppDelegate.goTo), "k"), item("Back", #selector(AppDelegate.goBack), "["), item("Forward", #selector(AppDelegate.goForward), "]"), .separator(),
            item("Today", #selector(AppDelegate.today)), item("All", #selector(AppDelegate.all)), item("Read Later", #selector(AppDelegate.readLater)), item("Recently Read", #selector(AppDelegate.recentlyRead)), .separator(),
            item("Next Source", #selector(AppDelegate.nextSource)), item("Previous Source", #selector(AppDelegate.previousSource)),
        ])
        _ = menu("Article", [
            item("Next Article", #selector(AppDelegate.nextArticle)), item("Previous Article", #selector(AppDelegate.previousArticle)), .separator(),
            item("Mark as Read or Unread", #selector(AppDelegate.toggleRead)), item("Mark as Read and Hide", #selector(AppDelegate.hideArticle)), item("Read Later", #selector(AppDelegate.toggleSaved)), .separator(),
            item("Mark All as Read", #selector(AppDelegate.markAllRead)), .separator(),
            item("Open in Browser", #selector(AppDelegate.openInBrowser)), item("Copy Link", #selector(AppDelegate.copyLink), "c", [.command, .shift]),
        ])
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", target: nil), item("Zoom", #selector(NSWindow.performZoom(_:)), target: nil), .separator(), item("MoleFeed", #selector(AppDelegate.showMain)),
        ])
        NSApp.windowsMenu = window
        NSApp.helpMenu = menu("Help", [item("Keyboard Shortcuts", #selector(AppDelegate.shortcuts))])
        return bar
    }
}
