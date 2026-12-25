import AppKit

/// Manages the header, grouped article list, empty state, and new article notice.
@MainActor
final class ArticleListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let model: AppModel
    private let actions: Actions
    private let table = ArticleTable()
    private let scroll = NSScrollView()
    private let header: ListHeaderView
    private let empty = EmptyStateView()
    private let pill = PillButton()
    private let hoverBar = HoverBar()
    private var headerHeight: CGFloat { header.preferredHeight }

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        header = ListHeaderView(model: model, actions: actions)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = LayoutView(Theme.page)
        root.onLayout = { [weak self] in self?.layout() }
        view = root
        let column = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.onClick = { [weak self] in self?.click($0, $1) }
        table.menuProvider = { [weak self] i in self?.articleID(i).flatMap { self?.actions.articleMenu($0) } }
        table.onHover = { [weak self] in self?.hover($0) }
        table.setAccessibilityLabel("Articles")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets.bottom = 40
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        [scroll, empty, header, pill].forEach(view.addSubview)
        pill.isHidden = true
        pill.onPress = { [weak self] in self?.model.showNew() }
        hoverBar.model = model
        model.isAtTop = { [weak self] in (self?.scroll.contentView.bounds.minY ?? 0) < 8 }
        model.observe { [weak self] in self?.handle($0) }
        reload(reset: true)
    }

    private func handle(_ e: AppModel.Event) {
        switch e {
        case .list(let reset): reload(reset: reset)
        case .rows(let ids): updateRows(ids)
        case .page:
            header.update()
            layout()
            showEmpty()
        case .counts:
            header.update()
            if model.rows.isEmpty { showEmpty() }
            refreshIcons()
        case .subscriptions: header.update(); showEmpty()
        case .selection: showSelection(scrollTo: true)
        case .reader: showSelection(scrollTo: true)
        case .progress: showEmpty()
        case .newArticles:
            pill.title = "\(model.newCount.formatted()) new article\(model.newCount == 1 ? "" : "s")"
            pill.isHidden = model.newCount == 0
            layout()
        default: break
        }
    }

    private func layout() {
        let b = view.bounds
        header.frame = NSRect(x: 0, y: 0, width: b.width, height: headerHeight)
        scroll.frame = NSRect(x: 0, y: headerHeight, width: b.width, height: max(0, b.height - headerHeight))
        empty.frame = scroll.frame
        let s = pill.fittingSize
        pill.frame = NSRect(x: (b.width - s.width - 28) / 2, y: headerHeight + 8, width: s.width + 28, height: 30)
    }

    /// Center the content column in the available space.
    static func column(in width: CGFloat, layout: ListLayout) -> NSRect {
        let w = min(width - 32, layout == .titleOnly ? 900 : Theme.columnWidth)
        return NSRect(x: max(16, (width - w) / 2), y: 0, width: max(120, w), height: 0)
    }

    // MARK: Data

    private func reload(reset: Bool) {
        let y = scroll.contentView.bounds.minY
        hoverBar.removeFromSuperview()
        // Scroll to the top before replacing the list. Reapplying the old offset to a shorter list can leave a large gap.
        if reset { scroll.contentView.scroll(to: .zero) }
        table.reloadData()
        table.layoutSubtreeIfNeeded()
        if reset {
            scroll.contentView.scroll(to: .zero)
        } else {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, max(0, table.frame.height - scroll.contentView.bounds.height))))
        }
        scroll.reflectScrolledClipView(scroll.contentView)
        header.update()
        showEmpty()
        layout()
        // Reposition hover buttons in case a different article is now under the pointer.
        table.updateHover(force: true)
    }

    private func showEmpty() {
        let show = model.rows.isEmpty && !model.loading || model.caughtUp && model.currentView.unreadOnly
        scroll.isHidden = show
        empty.isHidden = !show
        if show { empty.configure(model, actions) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    func tableView(_ t: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = model.rows.kind(row) { return row == 0 ? 40 : 56 }
        return model.currentView.layout == .titleOnly ? Theme.titleRow : Theme.magazineRow
    }

    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let layout = model.currentView.layout
        let holder: HolderView
        switch model.rows.kind(row) {
        case .group(let title):
            holder = reuse("group") { GroupCell() }
            (holder.content as! GroupCell).title = title
        case .article(let i):
            holder = reuse("article") { ArticleCell() }
            configure(holder.content as! ArticleCell, i)
        }
        holder.layoutKind = layout
        return holder
    }

    private func reuse(_ id: String, _ make: () -> NSView) -> HolderView {
        let key = NSUserInterfaceItemIdentifier(id)
        if let v = table.makeView(withIdentifier: key, owner: nil) as? HolderView { return v }
        let v = HolderView(make())
        v.identifier = key
        return v
    }

    private var showsSource: Bool { if case .feed? = model.currentScope { false } else { true } }

    private func configure(_ c: ArticleCell, _ i: Int) {
        guard let r = model.row(at: i) else { return }
        let thumb = model.cachedThumbnail(r)
        c.set(r, layout: model.currentView.layout, source: model.feedName(r.feedID), showsSource: showsSource,
              terms: model.page == .search ? model.searchTerms : [], icon: model.icon(r.feedID), thumb: thumb)
        c.isSelected = r.id == (model.openID ?? model.selected)
        if thumb == nil, !r.thumbs.isEmpty, model.currentView.layout == .magazine {
            Task { [weak self, weak c] in
                // Skip image downloads for rows that scroll by quickly.
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, c?.row?.id == r.id, c?.window != nil, let image = await model.thumbnail(r), c?.row?.id == r.id else { return }
                c?.setThumb(image)
            }
        }
        if model.page == .search {
            Task { [weak self, weak c] in
                guard let s = await self?.model.snippet(r.id), c?.row?.id == r.id else { return }
                c?.setSummary(s)
            }
        }
    }

    private func forVisible(_ f: (ArticleCell, Int) -> Void) {
        let r = table.rows(in: table.visibleRect)
        for i in max(0, r.location)..<max(0, r.location + r.length) {
            guard i < model.rows.count, case .article(let n) = model.rows.kind(i),
                  let c = (table.view(atColumn: 0, row: i, makeIfNecessary: false) as? HolderView)?.content as? ArticleCell else { continue }
            f(c, n)
        }
    }

    private func updateRows(_ ids: Set<Int64>) {
        forVisible { c, i in if let id = c.row?.id, ids.contains(id) { configure(c, i) } }
        header.update()
        table.updateHover(force: true)
    }

    private func refreshIcons() {
        guard model.currentView.layout == .magazine else { return }
        forVisible { c, i in if let r = c.row, r.thumbs.isEmpty { configure(c, i) } }
    }

    private func showSelection(scrollTo: Bool) {
        let id = model.openID ?? model.selected
        forVisible { c, _ in c.isSelected = c.row?.id == id }
        guard scrollTo, let id, let i = model.rows.index(of: id) else { return }
        let row = model.rows.row(ofEntry: i), r = table.rect(ofRow: row), clip = scroll.contentView.bounds
        if r.minY < clip.minY || r.maxY > clip.maxY {
            // Include the group heading and leave an extra row visible when moving down.
            let top = i > 0 ? r.minY - 8 : 0
            let y = r.minY < clip.minY ? top : min(r.maxY - clip.height + Theme.magazineRow, table.frame.height - clip.height + 40)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y)))
            scroll.reflectScrolledClipView(scroll.contentView)
            forVisible { c, _ in c.isSelected = c.row?.id == id }
        }
    }

    // MARK: Mouse handling

    private func articleID(_ row: Int) -> Int64? {
        guard row >= 0, row < model.rows.count, case .article(let i) = model.rows.kind(row) else { return nil }
        return model.rows.entries[i].id
    }

    private func click(_ row: Int, _ event: NSEvent) {
        view.window?.makeFirstResponder(nil)
        guard let id = articleID(row), let cell = (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HolderView)?.content,
              cell.bounds.contains(cell.convert(event.locationInWindow, from: nil)) else { return }
        if event.modifierFlags.contains(.command) || event.type == .otherMouseUp { actions.openInBrowser(id, background: true) } else { model.open(id) }
    }

    private func hover(_ row: Int) {
        forVisible { c, _ in c.isHovered = false }
        hoverBar.removeFromSuperview()
        guard let id = articleID(row), let c = (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HolderView)?.content as? ArticleCell,
              let r = c.row, r.id == id else { return }
        c.isHovered = true
        let compact = model.currentView.layout == .titleOnly
        hoverBar.configure(r)
        hoverBar.frame = NSRect(x: c.bounds.width - 88, y: compact ? 5 : 8, width: 80, height: 26)
        c.addSubview(hoverBar)
    }

    @objc private func scrolled() { table.updateHover() }

    func scrollPage(_ d: CGFloat) {
        let c = scroll.contentView
        let y = min(max(0, c.bounds.minY + d * (c.bounds.height - 60)), max(0, table.frame.height - c.bounds.height + 40))
        c.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(c)
    }

    func focusSearch() { header.focusSearch() }
}

final class LayoutView: FlatView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
}

/// The table fills the available space so blank areas scroll too. Center the content within it.
final class HolderView: NSView {
    let content: NSView
    var layoutKind = ListLayout.magazine { didSet { if oldValue != layoutKind { needsLayout = true } } }
    init(_ v: NSView) { content = v; super.init(frame: .zero); addSubview(v) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let c = ArticleListViewController.column(in: bounds.width, layout: layoutKind)
        content.frame = NSRect(x: c.minX, y: 0, width: c.width, height: bounds.height)
    }
}

extension NSTableView {
    /// The row under the pointer, or -1 if the reader or another view covers it.
    var hoveredRow: Int {
        guard let w = window, w.isKeyWindow else { return -1 }
        let location = w.mouseLocationOutsideOfEventStream, p = convert(location, from: nil)
        guard visibleRect.contains(p), w.contentView?.hitTest(location)?.isDescendant(of: self) == true else { return -1 }
        return row(at: p)
    }
}

final class ArticleTable: NSTableView {
    var onClick: ((Int, NSEvent) -> Void)?
    var onHover: ((Int) -> Void)?
    var menuProvider: ((Int) -> NSMenu?)?
    private var hovered = -1

    override var acceptsFirstResponder: Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?(row(at: convert(event.locationInWindow, from: nil))) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick?(row(at: convert(event.locationInWindow, from: nil)), event) }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { onClick?(row(at: convert(event.locationInWindow, from: nil)), event) } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { if hovered != -1 { hovered = -1; onHover?(-1) } }

    func updateHover(force: Bool = false) {
        let r = hoveredRow
        if r != hovered || force { hovered = r; onHover?(r) }
    }
}

/// Hover buttons in the upper-right corner of a row.
final class HoverBar: FlatView {
    weak var model: AppModel?
    private var id: Int64 = 0
    private let save = IconButton("bookmark", "Read later (S)", size: 13)
    private let read = IconButton("circle", "Mark as Read (M)", size: 13)
    private let hideButton = IconButton("checkmark", "Mark as Read and Hide (X)", size: 13)

    init() {
        super.init(Theme.rowSelected)
        layer?.cornerRadius = 6
        for (i, b) in [save, read, hideButton].enumerated() {
            b.frame = NSRect(x: 4 + CGFloat(i) * 24, y: 1, width: 24, height: 24)
            addSubview(b)
        }
        save.onPress = { [weak self] in guard let self else { return }; MainActor.assumeIsolated { self.model?.toggleSaved(self.id) } }
        read.onPress = { [weak self] in guard let self else { return }; MainActor.assumeIsolated { self.model?.toggleRead(self.id) } }
        hideButton.onPress = { [weak self] in guard let self else { return }; MainActor.assumeIsolated { self.model?.hide(self.id) } }
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ r: ArticleRow) {
        id = r.id
        save.set(r.isSaved ? "bookmark.fill" : "bookmark", r.isSaved ? "Remove from Read later (S)" : "Read later (S)", size: 13, tint: r.isSaved ? Theme.accent : Theme.secondary)
        read.set(r.isRead ? "circle" : "circle.inset.filled", r.isRead ? "Mark as Unread (M)" : "Mark as Read (M)", size: 13)
    }
}

/// The “N new articles” notice.
final class PillButton: NSButton {
    var onPress: (() -> Void)?
    init() {
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 15
        refusesFirstResponder = true
        target = self
        action = #selector(press)
        shadow = NSShadow()
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var title: String { didSet { attributedTitle = NSAttributedString(string: title, attributes: [.font: Theme.bodyBold, .foregroundColor: NSColor.white]) } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Theme.accent.cgColor }
    @objc private func press() { onPress?() }
}
