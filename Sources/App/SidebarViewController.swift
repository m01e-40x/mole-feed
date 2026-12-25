import AppKit

/// Sidebar navigation, feed filter, folders, and feeds.
@MainActor
final class SidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Item: Hashable {
        case today, follow, search, goTo, readLater, recentlyRead
        case gap(Int), header, caption(String), all
        case folder(Int64, favorite: Bool)
        case feed(Int64, folder: Int64?, favorite: Bool)
        case noMatch, searchInstead
    }

    private let model: AppModel
    private let actions: Actions
    private let table = SidebarTable()
    private let scroll = NSScrollView()
    private let top = FlatView(Theme.sidebar)
    private let filterBar = FlatView(Theme.sidebar)
    private let filter = NSSearchField()
    private let feedsCaption = label("Feeds", Theme.body, Theme.tertiary)
    private let status = label("", .systemFont(ofSize: 11), Theme.tertiary)
    private let stop = IconButton("xmark", "Stop Refreshing", size: 9)
    private var items: [Item] = []
    /// The row selected with the keyboard while filtering.
    private var cursor: Int?
    private var lastQuery = ""
    private var headerRow: Int { items.firstIndex(of: .header) ?? 0 }
    private var query: String { filter.stringValue.trimmed }
    private static let topHeight: CGFloat = 44, headerHeight: CGFloat = 66
    private static let dragType = NSPasteboard.PasteboardType("io.molefeed.sidebar-item")

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = SidebarRoot(Theme.sidebar)
        root.onLayout = { [weak self] in self?.layout() }
        view = root

        let column = NSTableColumn(identifier: .init("c"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.menuProvider = { [weak self] in self?.menu(row: $0) }
        table.registerForDraggedTypes([Self.dragType])
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        table.setAccessibilityLabel("Sources")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        view.addSubview(scroll)

        filter.placeholderString = "Filter feeds"
        filter.font = Theme.body
        filter.focusRingType = .none
        filter.delegate = self
        filter.sendsSearchStringImmediately = true
        filter.setAccessibilityLabel("Filter feeds")
        filterBar.addSubview(feedsCaption)
        filterBar.addSubview(filter)
        view.addSubview(filterBar)

        let hide = IconButton("sidebar.left", "Hide Sidebar ( [ )") { [weak self] in self?.actions.toggleSidebar() }
        hide.identifier = .init("hide")
        top.addSubview(status)
        top.addSubview(stop)
        top.addSubview(hide)
        stop.onPress = { [weak self] in self?.model.cancelRefresh() }
        view.addSubview(top)

        model.observe { [weak self] e in
            switch e {
            case .subscriptions: self?.rebuild()
            case .counts, .page: self?.refreshVisible()
            case .progress: self?.showProgress()
            default: break
            }
        }
        rebuild()
        showProgress()
    }

    private func layout() {
        let b = view.bounds
        top.frame = NSRect(x: 0, y: 0, width: b.width, height: Self.topHeight)
        top.subviews.first { $0.identifier?.rawValue == "hide" }?.frame = NSRect(x: b.width - 34, y: 10, width: 24, height: 24)
        status.frame = NSRect(x: 84, y: 15, width: max(0, b.width - 84 - 58), height: 15)
        stop.frame = NSRect(x: b.width - 56, y: 13, width: 18, height: 18)
        scroll.frame = NSRect(x: 0, y: Self.topHeight, width: b.width, height: max(0, b.height - Self.topHeight))
        placeFilter()
    }

    /// The filter scrolls with the list until it reaches the top, then stays pinned.
    private func placeFilter() {
        let y = table.rect(ofRow: headerRow).minY - scroll.contentView.bounds.minY
        filterBar.frame = NSRect(x: 0, y: Self.topHeight + max(0, y), width: view.bounds.width - 10, height: Self.headerHeight)
        feedsCaption.frame = NSRect(x: 12, y: 8, width: 120, height: 17)
        filter.frame = NSRect(x: 10, y: 30, width: filterBar.bounds.width - 14, height: 28)
    }

    @objc private func scrolled() { placeFilter(); table.updateHover() }

    private func showProgress() {
        let p = model.progress
        status.stringValue = p.running ? "Fetching \(p.done) of \(p.total)" : ""
        stop.isHidden = !p.running
    }

    // MARK: Rows

    private func rebuild() {
        let subs = model.subs, chosen = cursor.flatMap { items.indices.contains($0) ? items[$0] : nil }
        var out: [Item] = [.today, .follow, .search, .goTo, .gap(0), .readLater, .recentlyRead, .gap(1), .header]
        if query.isEmpty {
            let feeds = subs.feeds.values.filter(\.isFavorite).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let folders = subs.folders.filter(\.isFavorite)
            if !feeds.isEmpty || !folders.isEmpty {
                out.append(.caption("Favorites"))
                out += folders.map { .folder($0.id, favorite: true) } + feeds.map { .feed($0.id, folder: nil, favorite: true) }
                out.append(.gap(2))
            }
            out.append(.all)
            for f in subs.folders {
                out.append(.folder(f.id, favorite: false))
                if f.isExpanded { out += f.feedIDs.map { .feed($0, folder: f.id, favorite: false) } }
            }
            out += subs.looseFeedIDs.map { .feed($0, folder: nil, favorite: false) }
            cursor = nil
        } else {
            // Preserve folders while filtering and show all feeds in folders whose names match.
            let hits = Set(model.index.matchingFeeds(query)), folderHits = Set(model.index.matchingFolders(query))
            for f in subs.folders {
                let members = folderHits.contains(f.id) ? f.feedIDs : f.feedIDs.filter(hits.contains)
                guard !members.isEmpty || folderHits.contains(f.id) else { continue }
                out.append(.folder(f.id, favorite: false))
                out += members.map { .feed($0, folder: f.id, favorite: false) }
            }
            out += subs.looseFeedIDs.filter(hits.contains).map { .feed($0, folder: nil, favorite: false) }
            let first = out.firstIndex(of: .header)! + 1
            if out.count == first { out += [.noMatch, .searchInstead] }
            // Select the best matching feed by default so Return opens it immediately.
            let best = model.index.matchingFeeds(query).first
            cursor = out.indices.dropFirst(first).first { if case .feed(let id, _, _) = out[$0] { id == best } else { false } }
                ?? out.indices.dropFirst(first).first
            // Fetching feeds rebuilds the list. Preserve the keyboard selection while the query stays the same.
            if query == lastQuery, let chosen, let i = out.firstIndex(of: chosen) { cursor = i }
        }
        lastQuery = query
        items = out
        table.reloadData()
        placeFilter()
        table.updateHover(force: true)
    }

    private func refreshVisible() {
        let r = table.rows(in: table.visibleRect)
        for i in r.location..<(r.location + r.length) {
            if let v = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? SidebarCell { configure(v, items[i], row: i) }
        }
        table.updateHover(force: true)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ t: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch items[row] {
        case .gap: 16
        case .header: Self.headerHeight
        case .caption: 26
        default: 32
        }
    }

    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch items[row] {
        case .gap, .header: return nil
        default: break
        }
        let id = NSUserInterfaceItemIdentifier("cell")
        let v = t.makeView(withIdentifier: id, owner: nil) as? SidebarCell ?? { let c = SidebarCell(); c.identifier = id; return c }()
        configure(v, items[row], row: row)
        return v
    }

    private func scope(_ i: Item) -> Scope? {
        switch i {
        case .today: .today
        case .readLater: .readLater
        case .recentlyRead: .recentlyRead
        case .all: .all
        case .folder(let id, _): .folder(id)
        case .feed(let id, _, _): .feed(id)
        default: nil
        }
    }

    private func configure(_ v: SidebarCell, _ i: Item, row: Int) {
        v.reset()
        var selected = false
        if let s = scope(i) {
            selected = model.page == .scope(s)
            v.exactCount = model.unreadCount(s)
            v.count = Theme.count(v.exactCount)
        }
        switch i {
        case .today: v.set("Today", symbol: "sun.max")
        case .follow: v.set("Follow sources", symbol: "dot.radiowaves.up.forward")
        case .search: v.set("Search", symbol: "magnifyingglass"); selected = model.page == .search
        case .goTo: v.set("Go to…", symbol: "arrow.up.right")
        case .readLater: v.set("Read later", symbol: "bookmark")
        case .recentlyRead: v.set("Recently read", symbol: "clock")
        case .all:
            v.set("All", symbol: "list.bullet.below.rectangle")
            v.feedCount = model.subs.feeds.count
        case .caption(let s): v.setCaption(s)
        case .noMatch: v.setCaption("No matching feeds")
        case .searchInstead: v.set("Search articles instead", symbol: "magnifyingglass")
        case .folder(let id, let favorite):
            let f = model.subs.folder(id)
            v.feedCount = f?.feedIDs.count
            let open = !query.isEmpty || f?.isExpanded == true
            v.set(f?.name ?? "", symbol: favorite ? "folder" : open ? "chevron.down" : "chevron.right", symbolSize: favorite ? 14 : 11)
            if !favorite { v.onIcon = { [weak self] in if self?.query.isEmpty == true { self?.model.setExpanded(id, !open) } } }
            v.terms = FeedMatcher.tokens(query)
            v.onMore = { [weak self] in self?.popMenu(from: $0, row: row) }
        case .feed(let id, let folder, _):
            let f = model.subs.feeds[id]
            v.set(f?.name ?? "", icon: model.icon(id), indent: folder != nil ? 28 : 0)
            v.warning = f?.needsAttention() == true ? (f?.lastError ?? "This source couldn't be refreshed.") : nil
            v.terms = FeedMatcher.tokens(query)
            v.onMore = { [weak self] in self?.popMenu(from: $0, row: row) }
        default: break
        }
        v.selected = selected
        v.cursor = !query.isEmpty && cursor == row
        v.needsLayout = true
        v.needsDisplay = true
    }

    // MARK: Actions

    @objc private func clicked() {
        let row = table.clickedRow
        guard items.indices.contains(row) else { return }
        activate(items[row])
    }

    private func activate(_ i: Item) {
        switch i {
        case .follow: actions.follow(nil)
        case .search: model.go(.search)
        case .goTo: actions.goTo()
        case .searchInstead:
            model.search.text = query
            model.search.scope = .all
            model.go(.search)
        default: if let s = scope(i) { model.go(.scope(s)) }
        }
    }

    func focusFilter() {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: headerRow).minY))
        view.window?.makeFirstResponder(filter)
    }

    func controlTextDidChange(_ n: Notification) {
        rebuild()
        // Position the first result directly below the filter.
        if !query.isEmpty {
            table.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(table.rect(ofRow: headerRow).minY, max(0, table.frame.height - scroll.contentView.bounds.height))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        placeFilter()
    }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(NSResponder.cancelOperation(_:)):
            if !filter.stringValue.isEmpty { filter.stringValue = ""; rebuild() }
            view.window?.makeFirstResponder(nil)
        case #selector(NSResponder.moveDown(_:)): moveCursor(1)
        case #selector(NSResponder.moveUp(_:)): moveCursor(-1)
        case #selector(NSResponder.insertNewline(_:)):
            if let cursor, items.indices.contains(cursor) { activate(items[cursor]) }
        default: return false
        }
        return true
    }

    private func moveCursor(_ d: Int) {
        guard let c = cursor else { return }
        var next = c + d
        while items.indices.contains(next), scope(items[next]) == nil, items[next] != .searchInstead { next += d }
        guard items.indices.contains(next), next > headerRow else { return }
        cursor = next
        table.scrollRowToVisible(next)
        // Keep the selected row visible below the pinned filter.
        let y = table.rect(ofRow: next).minY, visible = scroll.contentView.bounds.minY + Self.headerHeight
        if y < visible { scroll.contentView.scroll(to: NSPoint(x: 0, y: y - Self.headerHeight)) }
        refreshVisible()
    }

    // MARK: Menus

    private func popMenu(from v: NSView, row: Int) {
        menu(row: row)?.popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height + 4), in: v)
    }

    private func menu(row: Int) -> NSMenu? {
        guard items.indices.contains(row) else { return nil }
        switch items[row] {
        case .feed(let id, _, _): return actions.feedMenu(id)
        case .folder(let id, _): return actions.folderMenu(id)
        case .all: return actions.allMenu()
        default: return nil
        }
    }

    // MARK: Drag and drop

    func tableView(_ t: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard query.isEmpty else { return nil }
        let p = NSPasteboardItem()
        switch items[row] {
        case .feed(let id, let folder, false): p.setString("feed:\(id):\(folder ?? 0)", forType: Self.dragType)
        case .folder(let id, false): p.setString("folder:\(id):0", forType: Self.dragType)
        default: return nil
        }
        return p
    }

    private struct Drop { var kind: String; var id: Int64; var from: Int64? }
    private func drop(_ info: NSDraggingInfo) -> Drop? {
        guard let p = info.draggingPasteboard.string(forType: Self.dragType)?.split(separator: ":"), p.count == 3,
              let id = Int64(p[1]), let from = Int64(p[2]) else { return nil }
        return Drop(kind: String(p[0]), id: id, from: from == 0 ? nil : from)
    }

    func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard let d = drop(info), let all = items.firstIndex(of: .all), row > all else { return [] }
        let copy = d.kind == "feed" && NSEvent.modifierFlags.contains(.option)
        if op == .on {
            if d.kind == "feed", items.indices.contains(row), case .folder(_, false) = items[row] { return copy ? .copy : .move }
            t.setDropRow(row, dropOperation: .above)
        }
        if d.kind == "feed", let folder = collapsedFolder(above: row, info, t) {
            // Treat drops next to a collapsed folder as drops into it to avoid accidentally moving feeds out.
            if folder < 0 { return [] }
            t.setDropRow(folder, dropOperation: .on)
        }
        if d.kind == "folder" {
            // Folders can go only before another folder or at the end.
            var r = row
            while items.indices.contains(r) { if case .folder = items[r] { break }; if case .feed(_, nil, _) = items[r] { break }; r += 1 }
            t.setDropRow(r, dropOperation: .above)
        }
        return copy ? .copy : .move
    }

    /// Return the preceding row if it is a collapsed folder, -1 before the first folder (invalid drop), or nil otherwise.
    private func collapsedFolder(above row: Int, _ info: NSDraggingInfo, _ t: NSTableView) -> Int? {
        let next = items.indices.contains(row) ? items[row] : nil
        var beforeFolder = false
        if case .folder? = next { beforeFolder = true }
        if items[row - 1] == .all { return beforeFolder ? -1 : nil }
        guard case .folder(let id, _) = items[row - 1], model.subs.folder(id)?.isExpanded != true else { return nil }
        if beforeFolder { return row - 1 }
        // Dropping in the blank area at the end still moves a feed out of its folder.
        let y = t.convert(info.draggingLocation, from: nil).y
        return next == nil && y < t.rect(ofRow: row - 1).maxY + 12 ? row - 1 : nil
    }

    func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        guard let d = drop(info) else { return false }
        let target = items.indices.contains(row) ? items[row] : nil
        if d.kind == "folder" {
            let before: Int64? = if case .folder(let id, _)? = target { id } else { nil }
            guard before != d.id else { return false }
            model.edit { try await $0.move(folder: d.id, before: before) }
            return true
        }
        let copy = NSEvent.modifierFlags.contains(.option)
        var to: Int64?, before: Int64?
        if op == .on, case .folder(let id, _)? = target { to = id } else {
            // The drop belongs to the same folder as the preceding row.
            switch items[row - 1] {
            case .folder(let id, _): if model.subs.folder(id)?.isExpanded == true { to = id }
            case .feed(_, let folder, _): to = folder
            default: break
            }
            if case .feed(let id, let folder, _)? = target {
                if folder == to { before = id } else if case .folder = items[row - 1], to == nil { to = nil; before = id }
            }
        }
        if before == d.id {
            // Ignore drops at the original position. Use the following feed as the anchor when changing containers.
            if d.from == to { return false }
            if items.indices.contains(row + 1), case .feed(let id, let folder, _) = items[row + 1], folder == to { before = id } else { before = nil }
        }
        let from = d.from, id = d.id, dest = to, next = before
        model.edit { try await $0.move(feed: id, from: from, to: dest, before: next, copy: copy) }
        return true
    }
}

private final class SidebarRoot: FlatView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override var mouseDownCanMoveWindow: Bool { true }
}

final class SidebarTable: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    private var hovered = -1

    override var acceptsFirstResponder: Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?(row(at: convert(event.locationInWindow, from: nil))) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { setHover(-1) }

    /// - Parameter force: Reconfigure a potentially reused cell even if its row number hasn't changed.
    func updateHover(force: Bool = false) {
        if force { hovered = -1 }
        setHover(hoveredRow)
    }
    private func setHover(_ r: Int) {
        guard r != hovered else { return }
        for (i, on) in [(hovered, false), (r, true)] where i >= 0 && i < numberOfRows {
            (view(atColumn: 0, row: i, makeIfNecessary: false) as? SidebarCell)?.hovering = on
        }
        hovered = r
    }
}

/// Draw row text and backgrounds directly. Only icons and buttons use subviews.
final class SidebarCell: NSView {
    private let icon = NSImageView()
    private let more = IconButton("ellipsis", "More", size: 12)
    private let iconButton = IconButton("chevron.down", "Expand or Collapse", size: 11)
    private var title = "", caption = false, indent: CGFloat = 0, letter: String?
    var count = "", exactCount = 0
    var feedCount: Int?
    var warning: String?
    var terms: [String] = []
    var selected = false, cursor = false
    var hovering = false { didSet { more.isHidden = !(hovering && onMore != nil); needsDisplay = true } }
    var onMore: ((NSView) -> Void)?
    var onIcon: (() -> Void)? { didSet { iconButton.isHidden = onIcon == nil; icon.isHidden = onIcon != nil } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 3
        [icon, iconButton, more].forEach(addSubview)
        more.isHidden = true
        iconButton.isHidden = true
        more.onPress = { [weak self] in guard let self else { return }; onMore?(more) }
        iconButton.onPress = { [weak self] in self?.onIcon?() }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func reset() {
        feedCount = nil
        count = ""; exactCount = 0; warning = nil; terms = []; selected = false; cursor = false; caption = false; indent = 0; letter = nil
        onMore = nil; onIcon = nil
        hovering = false
        more.isHidden = true
    }

    func set(_ t: String, symbol: String, symbolSize: CGFloat = 15) {
        title = t
        icon.image = Theme.symbol(symbol, size: symbolSize)
        icon.contentTintColor = Theme.secondary
        iconButton.set(symbol, "Expand or Collapse", size: symbolSize)
        icon.isHidden = onIcon != nil
    }

    func set(_ t: String, icon image: NSImage?, indent: CGFloat) {
        title = t
        self.indent = indent
        icon.isHidden = image == nil
        icon.image = image
        if image == nil { letter = t.first.map { String($0).uppercased() } ?? "?" }
    }

    func setCaption(_ t: String) { title = t; caption = true; icon.isHidden = true }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 14 + indent, y: 7, width: 18, height: 18)
        iconButton.frame = NSRect(x: 11 + indent, y: 4, width: 24, height: 24)
        more.frame = NSRect(x: bounds.width - 40, y: 4, width: 24, height: 24)
        var label = title
        if let n = feedCount { label += ", \(n.formatted()) \(n == 1 ? "feed" : "feeds")" }
        if exactCount > 0 { label += ", \(exactCount.formatted()) unread" }
        toolTip = warning ?? (feedCount != nil || exactCount >= 1000 ? label : title)
        setAccessibilityLabel(label)
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 8, y: 0, width: bounds.width - 18, height: bounds.height)
        if !caption, selected || hovering || cursor {
            (selected ? Theme.sidebarSelected : Theme.sidebarHover).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        }
        if cursor {
            Theme.accent.setStroke()
            NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: 6, yRadius: 6).stroke()
        }
        let y = (bounds.height - 17) / 2
        if caption {
            draw(title, Theme.body, Theme.tertiary, NSRect(x: 14, y: y, width: bounds.width - 30, height: 17))
            return
        }
        if let letter {
            // Use the initial on a colored tile when the icon is missing.
            let r = NSRect(x: 14 + indent, y: 7, width: 18, height: 18)
            NSColor(hue: CGFloat(title.unicodeScalars.reduce(7) { ($0 &* 31 &+ $1.value) % 360 }) / 360, saturation: 0.42, brightness: 0.72, alpha: 1).setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            let s = NSAttributedString(string: letter, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white])
            s.draw(at: NSPoint(x: r.midX - s.size().width / 2, y: r.midY - s.size().height / 2))
        }
        var right = bounds.width - 20
        if !more.isHidden { right = bounds.width - 44 } else if !count.isEmpty {
            let s = NSAttributedString(string: count, attributes: [.font: Theme.count, .foregroundColor: Theme.tertiary])
            s.draw(at: NSPoint(x: right - s.size().width, y: (bounds.height - s.size().height) / 2))
            right -= s.size().width + 8
        }
        if warning != nil, let i = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular).applying(.init(paletteColors: [.systemOrange]))) {
            i.draw(in: NSRect(x: right - 14, y: (bounds.height - 12) / 2, width: 13, height: 12))
            right -= 18
        }
        let x = 44 + indent
        let font = selected ? Theme.bodyBold : Theme.body
        if let feedCount {
            // Reserve the count's width so long names truncate without hiding the total.
            let suffix = NSAttributedString(string: "(\(feedCount.formatted()))",
                                            attributes: [.font: Theme.count, .foregroundColor: Theme.secondary])
            let size = suffix.size()
            right -= ceil(size.width) + 5
            let titleWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
            let start = min(x + titleWidth, right) + 5
            suffix.draw(at: NSPoint(x: start, y: (bounds.height - size.height) / 2))
        }
        draw(title, font, Theme.text, NSRect(x: x, y: y, width: max(0, right - x), height: 17))
    }

    private func draw(_ s: String, _ font: NSFont, _ color: NSColor, _ r: NSRect) {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let a = NSMutableAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
        for t in terms {
            let found = (s as NSString).range(of: t, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
            if found.length > 0 { a.addAttribute(.backgroundColor, value: Theme.highlight, range: found) }
        }
        a.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func accessibilityPerformPress() -> Bool {
        guard let t = superview?.superview as? SidebarTable else { return false }
        return t.sendAction(t.action, to: t.target)
    }
}
