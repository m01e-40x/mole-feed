import AppKit

/// Use Cmd+K to jump to a feed, folder, or page.
@MainActor
final class GoToPanel: FlatView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry { var title: String; var symbol: String; var scope: Scope?; var action: (() -> Void)? }
    private let model: AppModel
    private let actions: Actions
    private let box = FlatView(Theme.page)
    private let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var entries: [Entry] = []
    private var index = 0
    var onClose: (() -> Void)?

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        super.init(NSColor.black.withAlphaComponent(0.18))
        box.layer?.cornerRadius = 10
        box.shadow = NSShadow()
        box.layer?.shadowOpacity = 0.3
        box.layer?.shadowRadius = 24
        addSubview(box)
        field.placeholderString = "Go to a source, folder or page"
        field.font = .systemFont(ofSize: 18)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        table.addTableColumn(NSTableColumn(identifier: .init("c")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowHeight = 36
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        box.addSubview(field)
        box.addSubview(scroll)
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    func focus() { window?.makeFirstResponder(field) }

    override func layout() {
        super.layout()
        let w = min(560, bounds.width - 60), rows = CGFloat(min(entries.count, 9))
        box.frame = NSRect(x: (bounds.width - w) / 2, y: min(110, bounds.height * 0.16), width: w, height: 64 + rows * 36 + 10)
        field.frame = NSRect(x: 20, y: 20, width: w - 40, height: 26)
        scroll.frame = NSRect(x: 0, y: 60, width: w, height: rows * 36 + 6)
    }

    override func mouseDown(with event: NSEvent) { if !box.frame.contains(convert(event.locationInWindow, from: nil)) { onClose?() } }

    private func entry(_ s: Scope) -> Entry {
        let symbol = switch s {
        case .today: "sun.max"
        case .all: "list.bullet.below.rectangle"
        case .readLater: "bookmark"
        case .recentlyRead: "clock"
        case .folder: "folder"
        case .feed: ""
        }
        return Entry(title: model.title(s), symbol: symbol, scope: s)
    }

    private func update() {
        let q = field.stringValue.trimmed
        if q.isEmpty {
            // Show recent destinations first and omit the current page.
            let recent = model.recentScopes.filter { model.exists($0) && $0 != model.currentScope }
            entries = (recent + [.today, .all, .readLater, .recentlyRead].filter { !recent.contains($0) && $0 != model.currentScope }).map(entry)
        } else {
            let tokens = FeedMatcher.tokens(q)
            let pages: [Entry] = [Scope.today, .all, .readLater, .recentlyRead].map(entry) + [
                Entry(title: "Search", symbol: "magnifyingglass", action: { [model] in model.go(.search) }),
                Entry(title: "Follow Sources", symbol: "dot.radiowaves.up.forward", action: { [actions] in actions.follow(nil) }),
                Entry(title: "Organize Sources", symbol: "slider.horizontal.3", action: { [actions] in actions.organize() }),
            ]
            // Rank pages, folders, and feeds together by relevance, with exact name matches first.
            var ranked = pages.map { ($0, FeedMatcher.score(FeedMatcher.entry(name: $0.title, others: []), tokens)) }.filter { $0.1 >= 80 * tokens.count }
            ranked += model.index.matches(q).map { (entry($0.scope), $0.score) }
            let exact = FeedMatcher.fold(q)
            entries = ranked.enumerated().map { i, e in (e.0, FeedMatcher.fold(e.0.title) == exact ? 10_000 : e.1, i) }
                .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }.map(\.0)
            // Offer article search when there are no matches.
            if entries.isEmpty {
                entries = [Entry(title: "Search articles for “\(q)”", symbol: "magnifyingglass", action: { [model] in model.search.text = q; model.search.scope = .all; model.go(.search) })]
            }
        }
        index = 0
        table.reloadData()
        table.scrollRowToVisible(0)
        needsLayout = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let e = entries[row], v = SidebarCell()
        v.reset()
        if case .feed(let id)? = e.scope { v.set(e.title, icon: model.icon(id), indent: 0) } else { v.set(e.title, symbol: e.symbol) }
        if let s = e.scope { v.count = Theme.count(model.unreadCount(s)) }
        v.terms = FeedMatcher.tokens(field.stringValue)
        v.selected = row == index
        return v
    }

    func controlTextDidChange(_ n: Notification) { update() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(NSResponder.cancelOperation(_:)): onClose?()
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertNewline(_:)): choose(index)
        default: return false
        }
        return true
    }

    private func move(_ d: Int) {
        guard !entries.isEmpty else { return }
        let old = index
        index = min(max(0, index + d), entries.count - 1)
        table.reloadData(forRowIndexes: [old, index], columnIndexes: [0])
        table.scrollRowToVisible(index)
    }

    @objc private func clicked() { choose(table.clickedRow) }

    private func choose(_ i: Int) {
        guard entries.indices.contains(i) else { return }
        let e = entries[i]
        onClose?()
        if let s = e.scope { model.go(.scope(s)) } else { e.action?() }
    }
}
