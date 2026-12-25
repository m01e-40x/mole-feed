import AppKit

/// Show the title and toolbar above the list. On the search page, show the search field and filters instead.
@MainActor
final class ListHeaderView: FlatView, NSSearchFieldDelegate {
    private let model: AppModel
    private let actions: Actions
    private let title = label("", Theme.pageTitle)
    private let showSidebar = IconButton("sidebar.left", "Show Sidebar ( [ )")
    private let mark = IconButton("checkmark", "Mark All as Read (⇧A)")
    private let markMenu = IconButton("chevron.down", "Mark Older Articles as Read", size: 8)
    private let layoutButton = IconButton("rectangle.grid.1x2", "Layout")
    private let favorite = IconButton("heart", "Add to Favorites")
    private let refresh = IconButton("arrow.clockwise", "Refresh (R)")
    private let more = IconButton("ellipsis", "More")
    private let field = NSSearchField()
    private let scopePopup = NSPopUpButton(), datePopup = NSPopUpButton()
    private let titleOnly = NSButton(checkboxWithTitle: "Title only", target: nil, action: nil)
    private let sources = NSStackView()
    private let note = label("", .systemFont(ofSize: 11), Theme.tertiary)
    private var scopes: [Scope] = []
    private var isSearch: Bool { model.page == .search }

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        super.init(Theme.page)
        [title, showSidebar, mark, markMenu, layoutButton, favorite, refresh, more, field, scopePopup, datePopup, titleOnly, sources, note].forEach(addSubview)
        title.lineBreakMode = .byTruncatingTail
        showSidebar.onPress = { actions.toggleSidebar() }
        mark.onPress = { model.markAllRead() }
        markMenu.onPress = { [weak self] in self?.pop(actions.markOlderMenu(), self?.markMenu) }
        layoutButton.onPress = { [weak self] in self?.pop(actions.layoutMenu(), self?.layoutButton) }
        favorite.onPress = { if let s = model.currentScope { model.toggleFavorite(s) } }
        refresh.onPress = { model.refreshCurrent() }
        more.onPress = { [weak self] in self?.pop(actions.pageMenu(), self?.more) }
        field.placeholderString = "Search articles"
        field.font = .systemFont(ofSize: 15)
        field.controlSize = .large
        field.delegate = self
        field.sendsSearchStringImmediately = true
        for p in [scopePopup, datePopup] { p.controlSize = .small; p.font = .systemFont(ofSize: 12); p.target = self; p.action = #selector(filtersChanged) }
        datePopup.addItems(withTitles: ["Any time", "Last 24 hours", "Last 7 days", "Last 30 days"])
        titleOnly.controlSize = .small
        titleOnly.font = .systemFont(ofSize: 12)
        titleOnly.target = self
        titleOnly.action = #selector(filtersChanged)
        sources.spacing = 6
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    var preferredHeight: CGFloat { isSearch ? (sources.arrangedSubviews.isEmpty ? 128 : 164) : 96 }

    private func pop(_ m: NSMenu, _ v: NSView?) {
        guard let v else { return }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height + 4), in: v)
    }

    func update() {
        showSidebar.isHidden = !Settings.sidebarHidden
        let scope = model.currentScope
        [title, mark, markMenu, layoutButton, refresh, more].forEach { $0.isHidden = isSearch }
        [field, scopePopup, datePopup, titleOnly, sources, note].forEach { $0.isHidden = !isSearch }
        favorite.isHidden = true
        if isSearch { updateSearch(); needsLayout = true; return }
        guard let scope else { return }
        title.stringValue = model.title(scope)
        title.toolTip = model.title(scope)
        let chronicle = scope.isChronicle
        mark.isHidden = chronicle
        markMenu.isHidden = chronicle
        mark.badge = scope == .today ? "" : Theme.count(model.unreadCount(scope))
        layoutButton.set(model.currentView.layout == .titleOnly ? "list.bullet" : "rectangle.grid.1x2", "Layout")
        refresh.set("arrow.clockwise", "Refresh (R)", tint: model.progress.running ? Theme.accent : Theme.secondary)
        switch scope {
        case .feed, .folder:
            favorite.isHidden = false
            let on = model.isFavorite(scope)
            favorite.set(on ? "heart.fill" : "heart", on ? "Remove from Favorites" : "Add to Favorites", tint: on ? Theme.accent : Theme.secondary)
        default: break
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        showSidebar.frame = NSRect(x: 84, y: 10, width: 24, height: 24)
        let c = ArticleListViewController.column(in: bounds.width, layout: isSearch ? .magazine : model.currentView.layout)
        if isSearch {
            field.frame = NSRect(x: c.minX + 12, y: 46, width: c.width - 24, height: 32)
            scopePopup.sizeToFit(); datePopup.sizeToFit(); titleOnly.sizeToFit(); note.sizeToFit()
            scopePopup.frame.size.width = min(scopePopup.frame.width, 220)
            scopePopup.frame.origin = NSPoint(x: c.minX + 10, y: 88)
            datePopup.frame.origin = NSPoint(x: scopePopup.frame.maxX + 6, y: 88)
            titleOnly.frame.origin = NSPoint(x: datePopup.frame.maxX + 10, y: 91)
            note.frame.origin = NSPoint(x: c.maxX - 12 - note.frame.width, y: 93)
            note.isHidden = note.frame.minX < titleOnly.frame.maxX + 8
            sources.frame = NSRect(x: c.minX + 12, y: 122, width: c.width - 24, height: 28)
            return
        }
        var x = c.maxX - 10
        for b in [more, refresh, favorite, layoutButton] where !b.isHidden { x -= 30; b.frame = NSRect(x: x, y: 46, width: 28, height: 28); x -= 4 }
        if !mark.isHidden {
            x -= 14; markMenu.frame = NSRect(x: x, y: 51, width: 16, height: 18)
            x -= 28; mark.frame = NSRect(x: x, y: 46, width: 28, height: 28)
        }
        title.frame = NSRect(x: c.minX + 12, y: 42, width: max(40, x - c.minX - 24), height: 34)
    }

    override var mouseDownCanMoveWindow: Bool { true }

    // MARK: Search

    private func updateSearch() {
        let subs = model.subs
        var list: [(String, Scope)] = [("All sources", .all), ("Read later", .readLater)]
        list += subs.folders.map { ($0.name, .folder($0.id)) }
        if case .feed(let id) = model.search.scope, let f = subs.feeds[id] { list.append((f.name, .feed(id))) }
        if scopes != list.map(\.1) || scopePopup.itemTitles != list.map(\.0) {
            scopes = list.map(\.1)
            scopePopup.removeAllItems()
            for (name, _) in list { scopePopup.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: "")) }
        }
        scopePopup.selectItem(at: scopes.firstIndex(of: model.search.scope) ?? 0)
        titleOnly.state = model.search.titleOnly ? .on : .off
        if field.stringValue != model.search.text, field.currentEditor() == nil { field.stringValue = model.search.text }
        let n = model.rows.entries.count
        note.stringValue = model.search.text.trimmed.isEmpty || model.loading ? "" : model.searchTruncated ? "Showing the \(n) most recent results" : "\(n) result\(n == 1 ? "" : "s")"
        // List feeds with matching names before article results.
        sources.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !model.search.text.trimmed.isEmpty else { return }
        for id in model.index.matchingFeeds(model.search.text).prefix(4) {
            let b = NSButton(title: subs.feeds[id]?.name ?? "", target: self, action: #selector(openSource))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.image = model.icon(id).map { i in let c = i.copy() as! NSImage; c.size = NSSize(width: 14, height: 14); return c }
            b.imagePosition = b.image == nil ? .noImage : .imageLeading
            b.tag = Int(id)
            b.lineBreakMode = .byTruncatingTail
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 170).isActive = true
            sources.addArrangedSubview(b)
        }
    }

    func focusSearch() { window?.makeFirstResponder(field) }

    @objc private func openSource(_ b: NSButton) { model.go(.scope(.feed(Int64(b.tag)))) }

    func controlTextDidChange(_ n: Notification) { model.search.text = field.stringValue; model.runSearch() }

    @objc private func filtersChanged() {
        let i = scopePopup.indexOfSelectedItem
        model.search.scope = scopes.indices.contains(i) ? scopes[i] : .all
        model.search.titleOnly = titleOnly.state == .on
        let days = [nil, 1, 7, 30][datePopup.indexOfSelectedItem]
        model.search.since = days.map { Date().timestamp - Timestamp($0) * Tuning.day }
        model.runSearch()
    }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)):
            // Leave the search field so J/K can navigate the results.
            window?.makeFirstResponder(nil)
            if model.selected == nil { model.step(1, open: false) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            window?.makeFirstResponder(nil)
            return true
        default: return false
        }
    }
}

/// Explain why the list is empty and offer a next step.
@MainActor
final class EmptyStateView: FlatView {
    private let icon = NSImageView()
    private let heading = label("", .systemFont(ofSize: 17, weight: .semibold))
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let secondary = NSButton(title: "", target: nil, action: nil)
    private var onPrimary: (() -> Void)?, onSecondary: (() -> Void)?

    init() {
        super.init(Theme.page)
        icon.contentTintColor = Theme.tertiary
        detail.font = Theme.body
        detail.textColor = Theme.secondary
        detail.alignment = .center
        heading.alignment = .center
        for (b, s) in [(primary, #selector(pressPrimary)), (secondary, #selector(pressSecondary))] {
            b.bezelStyle = .rounded
            b.controlSize = .large
            b.target = self
            b.action = s
        }
        primary.bezelColor = Theme.accent
        [icon, heading, detail, primary, secondary].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressPrimary() { onPrimary?() }
    @objc private func pressSecondary() { onSecondary?() }

    func set(_ symbol: String, _ h: String, _ d: String, _ p: (String, () -> Void)? = nil, _ s: (String, () -> Void)? = nil) {
        icon.image = Theme.symbol(symbol, size: 34, weight: .light)
        heading.stringValue = h
        detail.stringValue = d
        primary.title = p?.0 ?? ""
        primary.isHidden = p == nil
        onPrimary = p?.1
        secondary.title = s?.0 ?? ""
        secondary.isHidden = s == nil
        onSecondary = s?.1
        needsLayout = true
    }

    func configure(_ m: AppModel, _ a: Actions) {
        if m.subs.feeds.isEmpty, m.page != .search {
            set("dot.radiowaves.up.forward", "Welcome to MoleFeed", "Follow a website, or import the OPML file you exported from Feedly or another reader. To keep your library on another disk, open Settings → Storage.",
                ("Follow Sources…", { a.follow(nil) }), ("Import OPML…", { a.importOPML() }))
            return
        }
        if m.page == .search {
            if m.search.text.trimmed.isEmpty {
                set("magnifyingglass", "Search your articles", "Separate words with spaces, or use quotation marks for an exact phrase.")
            } else {
                set("magnifyingglass", "No results for “\(m.search.text.trimmed)”", "Try fewer or different words.",
                    m.search.scope == .all ? nil : ("Search All Sources", { m.search.scope = .all; m.runSearch() }))
            }
            return
        }
        guard let scope = m.currentScope else { return }
        switch scope {
        case .readLater: set("bookmark", "Nothing saved yet", "Press S on any article to keep it here."); return
        case .recentlyRead: set("clock", "No reading history yet", "Articles you open in the last 30 days appear here."); return
        case .feed(let id):
            if let f = m.subs.feeds[id], f.lastSuccessAt == nil {
                if m.progress.running { set("arrow.down.circle", "Fetching articles…", "") } else if let e = f.lastError {
                    set("exclamationmark.triangle", "This source couldn't be loaded", e, ("Try Again", { m.refresh([id]) }), ("Edit Feed URL…", { a.editURL(id) }))
                } else { set("tray", "No articles yet", "", ("Refresh", { m.refresh([id]) })) }
                return
            }
        case .folder(let id):
            if m.subs.folder(id)?.feedIDs.isEmpty == true { set("folder", "This folder is empty", "Drag sources here from the sidebar."); return }
        default: break
        }
        if m.progress.running, m.unreadCount(.all) == 0 { set("arrow.down.circle", "Fetching articles…", "Fetched \(m.progress.done) of \(m.progress.total) sources"); return }
        let next = m.nextUnread.map { s in ("Next: \(m.title(s)) (\(Theme.count(m.unreadCount(s))))", { m.go(.scope(s)) }) }
        if m.currentView.unreadOnly || m.caughtUp {
            set("checkmark.circle", "All caught up", scope == .today ? "Nothing new in the last 24 hours." : "You've read everything here.", next,
                ("Show Read Articles", { m.setView { $0.unreadOnly = false } }))
        } else { set("tray", "No articles", "", next) }
    }

    /// Return activates the primary button.
    func performPrimary() -> Bool { guard !isHidden, let onPrimary else { return false }; onPrimary(); return true }

    override func layout() {
        super.layout()
        let mid = bounds.midX, y = max(40, bounds.height * 0.24), w = min(bounds.width - 40, 420)
        icon.frame = NSRect(x: mid - 26, y: y, width: 52, height: 46)
        heading.frame = NSRect(x: mid - w / 2, y: y + 58, width: w, height: 24)
        let h = detail.sizeThatFits(NSSize(width: w, height: 200)).height
        detail.frame = NSRect(x: mid - w / 2, y: y + 88, width: w, height: h)
        primary.sizeToFit(); secondary.sizeToFit()
        primary.frame.size.width = min(primary.frame.width, w)
        let total = (primary.isHidden ? 0 : primary.frame.width) + (secondary.isHidden ? 0 : secondary.frame.width) + (primary.isHidden || secondary.isHidden ? 0 : 10)
        var x = mid - total / 2
        for b in [primary, secondary] where !b.isHidden { b.frame.origin = NSPoint(x: x, y: y + 104 + h); x += b.frame.width + 10 }
    }
}
