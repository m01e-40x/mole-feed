import AppKit
import UniformTypeIdentifiers

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, key: String = "", on: Bool = false, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: enabled ? #selector(fire) : nil, keyEquivalent: key)
        target = self
        state = on ? .on : .off
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// Actions that use dialogs, menus, or system services.
@MainActor
final class Actions {
    let model: AppModel
    weak var window: MainWindowController?

    init(model: AppModel) { self.model = model }

    func toggleSidebar() { window?.toggleSidebar() }
    func goTo() { window?.showGoTo() }

    // MARK: Browser

    func openInBrowser(_ id: Int64, background: Bool) {
        guard let u = model.article(id)?.url.flatMap({ URL(string: $0) }) else { NSSound.beep(); return }
        open(u, background: background)
    }

    func open(_ u: URL, background: Bool) {
        guard ["http", "https", "mailto"].contains(u.scheme?.lowercased()) else { return }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = !background
        NSWorkspace.shared.open(u, configuration: c)
    }

    // MARK: Menus

    private func menu(_ items: [NSMenuItem?]) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for i in items.compactMap({ $0 }) { if i is ActionItem || i.hasSubmenu || i.isSeparatorItem { if i.action == nil && !i.hasSubmenu { i.isEnabled = i.isSeparatorItem } }; m.addItem(i) }
        return m
    }

    func articleMenu(_ id: Int64) -> NSMenu? {
        guard let a = model.article(id) else { return nil }
        let m = model
        return menu([
            ActionItem("Open") { m.open(id) },
            ActionItem("Open in Browser", enabled: a.url != nil) { self.openInBrowser(id, background: false) },
            .separator(),
            ActionItem(a.isRead ? "Mark as Unread" : "Mark as Read") { m.toggleRead(id) },
            ActionItem("Mark as Read and Hide") { m.hide(id) },
            ActionItem(a.isSaved ? "Remove from Read later" : "Read later") { m.toggleSaved(id) },
            .separator(),
            ActionItem("Copy Link", enabled: a.url != nil) { copyText(a.url ?? "") },
            m.subs.feeds[a.feedID].map { f in ActionItem("Go to “\(f.name)”") { m.go(.scope(.feed(f.id))) } },
        ])
    }

    func feedMenu(_ id: Int64) -> NSMenu? {
        guard let f = model.subs.feeds[id] else { return nil }
        let m = model, scope = Scope.feed(id)
        let folders = NSMenuItem(title: "Folders", action: nil, keyEquivalent: "")
        let mine = Set(m.subs.folders(of: id).map(\.id))
        let sub = NSMenu()
        for folder in m.subs.folders {
            let on = mine.contains(folder.id)
            sub.addItem(ActionItem(folder.name, on: on) {
                let ids = Array(on ? mine.subtracting([folder.id]) : mine.union([folder.id]))
                m.edit { try await $0.setFolders(id, ids) }
            })
        }
        if !m.subs.folders.isEmpty { sub.addItem(.separator()) }
        sub.addItem(ActionItem("New Folder…") { self.newFolder { new in m.edit { try await $0.setFolders(id, Array(mine) + [new]) } } })
        folders.submenu = sub
        return menu([
            f.lastError.map { e in ActionItem(String(e.prefix(80)), enabled: false) {} },
            f.lastError.map { _ in NSMenuItem.separator() },
            ActionItem("Open Website", enabled: f.siteURL != nil) { if let u = f.siteURL.flatMap({ URL(string: $0) }) { self.open(u, background: false) } },
            ActionItem("Refresh") { m.refresh([id]) },
            ActionItem("Mark All as Read") { m.markAllRead(scope) },
            .separator(),
            ActionItem("Rename…") { self.renameFeed(id) },
            folders,
            ActionItem(f.isFavorite ? "Remove from Favorites" : "Add to Favorites") { m.toggleFavorite(scope) },
            .separator(),
            ActionItem("Copy Feed URL") { copyText(f.url) },
            ActionItem("Edit Feed URL…") { self.editURL(id) },
            .separator(),
            ActionItem("Unfollow") { m.unfollow([id]) },
        ])
    }

    func folderMenu(_ id: Int64) -> NSMenu? {
        guard let f = model.subs.folder(id) else { return nil }
        let m = model
        return menu([
            ActionItem("Refresh") { m.refresh(f.feedIDs) },
            ActionItem("Mark All as Read") { m.markAllRead(.folder(id)) },
            .separator(),
            ActionItem("Rename…") { self.renameFolder(id) },
            ActionItem(f.isFavorite ? "Remove from Favorites" : "Add to Favorites") { m.toggleFavorite(.folder(id)) },
            .separator(),
            ActionItem("Delete Folder…") { self.deleteFolder(id) },
        ])
    }

    func allMenu() -> NSMenu {
        let m = model
        return menu([
            ActionItem("Refresh All") { m.refresh() }, ActionItem("Mark All as Read") { m.markAllRead(.all) },
            .separator(),
            ActionItem("New Folder…") { self.newFolder() }, ActionItem("Organize Sources…") { self.organize() },
        ])
    }

    func layoutMenu() -> NSMenu {
        let m = model, v = m.currentView
        return menu([
            ActionItem("Title Only", on: v.layout == .titleOnly) { m.setView { $0.layout = .titleOnly } },
            ActionItem("Magazine", on: v.layout == .magazine) { m.setView { $0.layout = .magazine } },
        ])
    }

    func markOlderMenu() -> NSMenu {
        let m = model
        return menu([("Older Than 1 Day", 1), ("Older Than 1 Week", 7), ("Older Than 1 Month", 30)].map { t, d in ActionItem(t) { m.markAllRead(olderThan: d) } })
    }

    func pageMenu() -> NSMenu {
        let m = model, v = m.currentView
        var items: [NSMenuItem] = []
        if let s = m.currentScope, !s.isChronicle {
            items += [
                ActionItem("Unread Only", on: v.unreadOnly) { m.setView { $0.unreadOnly.toggle() } }, .separator(),
                ActionItem("Latest First", on: !v.oldestFirst) { m.setView { $0.oldestFirst = false } },
                ActionItem("Oldest First", on: v.oldestFirst) { m.setView { $0.oldestFirst = true } },
            ]
        }
        let extra: NSMenu? = switch m.currentScope {
        case .feed(let id): feedMenu(id)
        case .folder(let id): folderMenu(id)
        case .all: allMenu()
        default: nil
        }
        if let extra {
            items.append(.separator())
            for i in extra.items { extra.removeItem(i); items.append(i) }
        }
        return menu(items.isEmpty ? [ActionItem("No options for this page", enabled: false) {}] : items)
    }

    func textMenu() -> NSMenu {
        menu([
            ActionItem("Larger") { self.window?.reader.zoom(1) }, ActionItem("Smaller") { self.window?.reader.zoom(-1) }, ActionItem("Default Size") { self.window?.reader.zoom(0) },
            .separator(),
            ActionItem("Serif", on: Settings.serif) { Settings.serif = true; self.window?.reader.rerender() },
            ActionItem("Sans-Serif", on: !Settings.serif) { Settings.serif = false; self.window?.reader.rerender() },
        ])
    }

    // MARK: Dialogs

    private func prompt(_ title: String, _ info: String = "", value: String, button: String, width: CGFloat = 300, _ done: @escaping (String) -> Void) {
        guard let w = window?.window else { return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        f.stringValue = value
        f.cell?.usesSingleLineMode = true
        a.accessoryView = f
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { if $0 == .alertFirstButtonReturn { done(f.stringValue.trimmed) } }
    }

    func alert(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        if let w = window?.window, w.isVisible { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    func renameFeed(_ id: Int64) {
        guard let f = model.subs.feeds[id] else { return }
        prompt("Rename Source", "Leave empty to use the original name: \(f.title)", value: f.name, button: "Rename") { [model] s in
            model.edit { try await $0.rename(feed: id, s) }
        }
    }

    func renameFolder(_ id: Int64) {
        prompt("Rename Folder", value: model.subs.folder(id)?.name ?? "", button: "Rename") { [self] s in
            guard !s.isEmpty, let store = model.library?.store else { return }
            Task {
                if (try? await store.rename(folder: id, s)) == false { alert("A folder named “\(s)” already exists.", "Choose a different name.") }
                await model.reloadSubscriptions()
            }
        }
    }

    func newFolder(_ then: ((Int64) -> Void)? = nil) {
        prompt("New Folder", value: "", button: "Create") { [model] s in
            guard !s.isEmpty, let store = model.library?.store else { return }
            Task {
                if let id = try? await store.folder(named: s) { then?(id) }
                await model.reloadSubscriptions()
            }
        }
    }

    func deleteFolder(_ id: Int64) {
        guard let f = model.subs.folder(id), let w = window?.window else { return }
        // Keep following feeds that also belong to other folders.
        let only = f.feedIDs.filter { model.subs.folders(of: $0).count == 1 }
        let a = NSAlert()
        a.messageText = "Delete “\(f.name)”?"
        a.informativeText = "The \(f.feedIDs.count) sources in this folder can be kept outside of any folder."
        a.addButton(withTitle: "Keep Sources")
        a.addButton(withTitle: "Cancel")
        if !only.isEmpty { a.addButton(withTitle: "Unfollow \(only.count) Sources") }
        a.beginSheetModal(for: w) { [model] r in
            guard r == .alertFirstButtonReturn || r == .alertThirdButtonReturn else { return }
            if r == .alertThirdButtonReturn { model.unfollow(only) }
            model.edit { try await $0.deleteFolder(id) }
        }
    }

    func editURL(_ id: Int64) {
        guard let f = model.subs.feeds[id] else { return }
        prompt("Edit Feed URL", "Existing articles and their read state are kept.", value: f.url, button: "Save", width: 420) { [self] s in
            guard let url = FeedURL.clean(s) else { alert("This address isn't valid.", "Enter an http or https address."); return }
            guard let store = model.library?.store else { return }
            Task {
                if (try? await store.changeURL(id, url)) == false { alert("You already follow this address.", ""); return }
                await model.reloadSubscriptions()
                model.refresh([id])
            }
        }
    }

    func follow(_ address: String?) { window?.present(FollowView(model: model, address: address ?? "")) }
    func organize() { window?.present(OrganizeView(model: model, actions: self)) }
    func shortcuts() { window?.present(ShortcutsView()) }

    // MARK: OPML

    func importOPML() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "opml"), .xml].compactMap { $0 }
        p.allowsOtherFileTypes = true
        p.message = "Choose an OPML file. In Feedly, use Organize Sources → Export OPML."
        guard let w = window?.window else { return }
        p.beginSheetModal(for: w) { if $0 == .OK, let u = p.url { self.importOPML(u) } }
    }

    func importOPML(_ url: URL) {
        do {
            let o = try OPML.parse(Data(contentsOf: url))
            // Wait for the file picker to close before showing the preview.
            DispatchQueue.main.async { self.window?.present(ImportView(model: self.model, opml: o)) }
        } catch { alert("This file couldn't be imported.", error.localizedDescription) }
    }

    func exportOPML() {
        guard let w = window?.window else { return }
        let p = NSSavePanel()
        p.nameFieldStringValue = "MoleFeed.opml"
        p.message = "The file contains your feed addresses, which may include private tokens."
        p.beginSheetModal(for: w) { [self] r in
            guard r == .OK, let u = p.url else { return }
            do { try OPML.export(model.subs).write(to: u, atomically: true, encoding: .utf8) } catch { alert("The file couldn't be saved.", error.localizedDescription) }
        }
    }

    // MARK: Storage location

    func chooseLocation() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Choose"
        p.message = "MoleFeed creates a folder named “\(Library.folderName)” in the location you choose."
        if p.runModal() == .OK, let u = p.url { changeLocation(to: LibraryLocation.root(for: u)) }
    }

    func moveToDefault() { changeLocation(to: model.location.defaultRoot) }

    private func changeLocation(to root: URL) {
        Task {
            do {
                if Library.exists(at: root), root.standardizedFileURL.path != model.library?.root.standardizedFileURL.path {
                    let a = NSAlert()
                    a.messageText = "This location already contains a MoleFeed library."
                    a.informativeText = "You can switch to that library. Your current library stays where it is, and the two are not merged."
                    a.addButton(withTitle: "Use That Library")
                    a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn { try await model.useLibrary(at: root) }
                    return
                }
                // If the original library is unavailable, let the user choose to create a new one here.
                guard model.library != nil else {
                    let a = NSAlert()
                    a.messageText = "Create a new, empty library here?"
                    a.informativeText = "Your existing library is on a disk that isn't connected. It isn't deleted, and you can switch back to it later by choosing its folder."
                    a.addButton(withTitle: "Cancel")
                    a.addButton(withTitle: "Create New Library")
                    if a.runModal() == .alertSecondButtonReturn {
                        try LibraryMigrator.check(root, current: nil, needed: 0)
                        try await model.useLibrary(at: root)
                    }
                    return
                }
                guard let old = try await model.moveLibrary(to: root) else { return }
                let a = NSAlert()
                a.messageText = "Your library has been moved."
                a.informativeText = "It is now at \(root.path).\n\nThe previous copy is still at \(old.path). Keep it as a backup, or move it to the Trash."
                a.addButton(withTitle: "Keep Previous Copy")
                a.addButton(withTitle: "Move to Trash")
                if a.runModal() == .alertSecondButtonReturn {
                    do { try FileManager.default.trashItem(at: old, resultingItemURL: nil) } catch { alert("The previous copy couldn't be moved to the Trash.", error.localizedDescription) }
                }
            } catch { alert("The library wasn't moved.", "\(error.localizedDescription)\n\nMoleFeed is still using the previous location.") }
        }
    }
}
