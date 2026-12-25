import AppKit
import SwiftUI

/// Handle single-key shortcuts at the window level so they work in both the list and the reader.
final class MainWindow: NSWindow {
    var keyHandler: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate {
    let model: AppModel
    let actions: Actions
    let reader: ReaderViewController
    private let sidebar: SidebarViewController
    private let list: ArticleListViewController
    private let split = SplitView()
    private let toast = ToastView()
    private let blocked = EmptyStateView()
    private var goTo: GoToPanel?
    private var pendingG: Date?

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        sidebar = SidebarViewController(model: model, actions: actions)
        list = ArticleListViewController(model: model, actions: actions)
        reader = ReaderViewController(model: model, actions: actions)
        let w = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        super.init(window: w)
        w.title = "MoleFeed"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 860, height: 560)
        w.backgroundColor = Theme.page
        w.tabbingMode = .disallowed
        w.delegate = self
        w.keyHandler = { [weak self] in self?.handleKey($0) ?? false }

        let root = DropView(Theme.page)
        root.onLayout = { [weak self] in self?.layout() }
        root.onDrop = { [weak self] in self?.dropped($0) }
        w.contentView = root
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(list.view)
        root.addSubview(split)
        root.addSubview(reader.view)
        root.addSubview(blocked)
        root.addSubview(toast)
        blocked.isHidden = true
        toast.onUndo = { [weak self] in self?.model.undo.undo() }
        toast.isHidden = true
        w.center()
        w.setFrameAutosaveName("Main")
        layout()
        applySidebar()
        model.observe { [weak self] e in
            switch e {
            case .phase: self?.showPhase()
            case .toast: self?.showToast()
            case .page: self?.pageChanged()
            default: break
            }
        }
        showPhase()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func layout() {
        guard let b = window?.contentView?.bounds else { return }
        split.frame = b
        reader.view.frame = b
        blocked.frame = b
        goTo?.frame = b
        let s = toast.preferredSize
        toast.frame = NSRect(x: (b.width - s.width) / 2, y: b.height - s.height - 24, width: s.width, height: s.height)
    }

    private func pageChanged() {
        if model.page == .search { DispatchQueue.main.async { self.list.focusSearch() } }
        if let s = model.currentScope { window?.title = model.title(s) } else { window?.title = "Search" }
    }

    private func showPhase() {
        blocked.isHidden = model.phase == .ready
        split.isHidden = model.phase != .ready
        switch model.phase {
        case .ready: closeGoTo()
        case .starting: blocked.set("", "", "")
        case .moving: blocked.set("externaldrive", "Moving your library…", "This can take a moment. Your current library isn't changed until the copy has been verified.")
        case .failed(let why): blocked.set("exclamationmark.triangle", "The library couldn't be opened", why, ("Try Again", { [model] in Task { await model.start() } }), ("Choose Another Location…", { [actions] in actions.chooseLocation() }))
        case .unavailable(let path, let volume):
            blocked.set("externaldrive.badge.exclamationmark", "The storage location isn't available",
                        "\(volume.map { "Connect the disk “\($0)”. MoleFeed continues automatically." } ?? "The library folder was moved or deleted.")\n\(path)",
                        ("Try Again", { [model] in Task { await model.start() } }), ("Choose Another Location…", { [actions] in actions.chooseLocation() }))
        }
    }

    private func showToast() {
        if let t = model.toast { toast.set(t); toast.isHidden = false; layout() } else { toast.isHidden = true }
    }

    // MARK: Sidebar

    func toggleSidebar() {
        Settings.sidebarHidden.toggle()
        applySidebar()
    }

    private func applySidebar() {
        if Settings.sidebarHidden { sidebar.view.removeFromSuperview() } else if sidebar.view.superview == nil {
            split.insertArrangedSubview(sidebar.view, at: 0)
            split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        }
        split.adjustSubviews()
        if !Settings.sidebarHidden { split.setPosition(Settings.sidebarWidth, ofDividerAt: 0) }
        list.view.needsLayout = true
        list.view.subviews.compactMap { $0 as? ListHeaderView }.forEach { $0.update() }
    }

    func focusFilter() {
        if Settings.sidebarHidden { toggleSidebar() }
        model.closeReader()
        sidebar.focusFilter()
    }

    func splitView(_ s: NSSplitView, constrainMinCoordinate m: CGFloat, ofSubviewAt i: Int) -> CGFloat { 220 }
    func splitView(_ s: NSSplitView, constrainMaxCoordinate m: CGFloat, ofSubviewAt i: Int) -> CGFloat { min(440, s.bounds.width - 480) }
    func splitView(_ s: NSSplitView, shouldAdjustSizeOfSubview v: NSView) -> Bool { v !== sidebar.view }
    func splitViewDidResizeSubviews(_ n: Notification) {
        // Save the divider position only after a user drag.
        if n.userInfo?["NSSplitViewDividerIndex"] != nil, !Settings.sidebarHidden, sidebar.view.frame.width >= 200 { Settings.sidebarWidth = sidebar.view.frame.width }
    }

    // MARK: Overlays

    func showGoTo() {
        guard model.phase == .ready else { return }
        if goTo != nil { closeGoTo(); return }
        let p = GoToPanel(model: model, actions: actions)
        p.onClose = { [weak self] in self?.closeGoTo() }
        window?.contentView?.addSubview(p)
        goTo = p
        layout()
        p.focus()
    }

    private func closeGoTo() {
        guard let p = goTo else { return }
        goTo = nil
        p.removeFromSuperview()
        window?.makeFirstResponder(nil)
    }

    func present<V: View>(_ v: V) {
        guard let w = window, w.attachedSheet == nil, model.phase == .ready else { return }
        let sheet = SheetWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.contentViewController = NSHostingController(rootView: v.environment(\.closeSheet) { [weak sheet] in sheet?.dismiss() })
        w.beginSheet(sheet)
    }

    private func dropped(_ urls: [URL]) {
        if let f = urls.first(where: \.isFileURL) { actions.importOPML(f) } else if let u = urls.first { actions.follow(u.absoluteString) }
    }

    // MARK: Keyboard

    private func handleKey(_ e: NSEvent) -> Bool {
        guard model.phase == .ready, window?.attachedSheet == nil, goTo == nil else { return false }
        // Let text input pass through.
        if window?.firstResponder is NSTextView { return false }
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        let shift = e.modifierFlags.contains(.shift), open = model.openID != nil
        switch e.keyCode {
        case 53: // Esc
            if open { model.closeReader() } else if model.toast != nil { model.dismissToast() } else { model.select(nil) }
            return true
        case 36, 76: // Return
            if model.rows.isEmpty || model.caughtUp { list.performEmptyAction() } else { model.toggleOpen() }
            return true
        case 49: // Space
            // Holding the key only scrolls. At the end, press again to advance to the next article.
            let held = e.isARepeat, id = model.openID
            if open { Task { if await reader.page(shift ? -1 : 1), !shift, !held, model.openID == id { model.step(1, open: true) } } } else { list.scrollPage(shift ? -1 : 1) }
            return true
        case 125: if open { reader.line(1) } else { model.step(1, open: false) }; return true
        case 126: if open { reader.line(-1) } else { model.step(-1, open: false) }; return true
        default: break
        }
        // Use the letter on the key so Chinese input methods and Caps Lock don't affect shortcuts.
        guard let c = (e.characters(byApplyingModifiers: shift ? .shift : []) ?? e.charactersIgnoringModifiers)?.lowercased() else { return false }
        if let g = pendingG {
            pendingG = nil
            if -g.timeIntervalSinceNow < 1, goKey(c) { return true }
        }
        if e.isARepeat, !["j", "k", "n", "p"].contains(c) { return true }
        switch (c, shift) {
        case ("j", false): model.step(1, open: true, repeating: e.isARepeat)
        case ("k", false): model.step(-1, open: true, repeating: e.isARepeat)
        case ("n", false): model.step(1, open: false)
        case ("p", false): model.step(-1, open: false)
        case ("j", true): model.stepScope(1)
        case ("k", true): model.stepScope(-1)
        case ("o", false): model.toggleOpen()
        case ("v", false): if let id = model.target { actions.openInBrowser(id, background: false) }
        case ("b", false): if let id = model.target { actions.openInBrowser(id, background: true) }
        case ("m", false): model.toggleRead()
        case ("x", false): model.hide()
        case ("s", false): model.toggleSaved()
        case ("a", true): model.markAllRead()
        case ("r", false): model.refreshCurrent()
        case ("[", false): toggleSidebar()
        case ("g", false): pendingG = Date()
        case ("/", false): model.go(.search)
        case ("?", _), ("/", true): actions.shortcuts()
        default: return false
        }
        return true
    }

    private func goKey(_ c: String) -> Bool {
        switch c {
        case "t": model.go(.scope(.today))
        case "a": model.go(.scope(.all))
        case "l": model.go(.scope(.readLater))
        case "r": model.go(.scope(.recentlyRead))
        case "o": actions.organize()
        case "p": (NSApp.delegate as? AppDelegate)?.showSettings()
        default: return false
        }
        return true
    }

    // MARK: Window

    func windowWillReturnUndoManager(_ w: NSWindow) -> UndoManager? { model.undo }

    /// Release UI memory when the window closes and keep refreshing in the background.
    func windowWillClose(_ n: Notification) {
        Task {
            await reader.releaseWeb()
            if window?.isVisible == false { model.releaseMemory() }
        }
    }

    func reopen() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        reader.restore()
        Task { try? await Task.sleep(for: .seconds(1)); if window?.isVisible == true { reader.warmUp() } }
    }
}

extension ArticleListViewController {
    func performEmptyAction() { _ = view.subviews.compactMap { $0 as? EmptyStateView }.first?.performPrimary() }
}

/// A SwiftUI dialog that Esc can close even when a text field has focus.
private final class SheetWindow: NSWindow {
    func dismiss() { sheetParent?.endSheet(self) }
    override func cancelOperation(_ sender: Any?) { dismiss() }
}

private final class SplitView: NSSplitView { override var dividerColor: NSColor { Theme.separator } }

/// Accept dropped OPML files and URLs.
private final class DropView: FlatView {
    var onLayout: (() -> Void)?
    var onDrop: (([URL]) -> Void)?
    override init(_ fill: NSColor? = nil) { super.init(fill); registerForDraggedTypes([.fileURL, .URL]) }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); onLayout?() }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { s.draggingSource == nil && !urls(s).isEmpty ? .copy : [] }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool { let u = urls(s); if !u.isEmpty { onDrop?(u) }; return !u.isEmpty }
    private func urls(_ s: NSDraggingInfo) -> [URL] {
        (s.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []).filter { $0.isFileURL ? ["opml", "xml"].contains($0.pathExtension.lowercased()) : FeedParser.isHTTP($0.absoluteString) }
    }
}

final class ToastView: FlatView {
    private let text = label("", Theme.body, .white)
    private let button = NSButton(title: "Undo", target: nil, action: nil)
    var onUndo: (() -> Void)?

    init() {
        super.init(Theme.toast)
        layer?.cornerRadius = 8
        button.isBordered = false
        button.attributedTitle = NSAttributedString(string: "Undo", attributes: [.font: Theme.bodyBold, .foregroundColor: NSColor(srgbRed: 0.42, green: 0.85, blue: 0.53, alpha: 1)])
        button.target = self
        button.action = #selector(undo)
        button.refusesFirstResponder = true
        addSubview(text)
        addSubview(button)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func undo() { onUndo?() }

    func set(_ t: Toast) {
        text.stringValue = t.text
        button.isHidden = !t.undo
        needsLayout = true
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [.announcement: t.text])
    }
    var preferredSize: NSSize { NSSize(width: min(ceil(text.intrinsicContentSize.width) + 6, 560) + 36 + (button.isHidden ? 0 : 54), height: 40) }
    override func layout() {
        super.layout()
        text.frame = NSRect(x: 18, y: 11, width: bounds.width - 36 - (button.isHidden ? 0 : 54), height: 18)
        button.frame = NSRect(x: bounds.width - 62, y: 8, width: 50, height: 24)
    }
}
