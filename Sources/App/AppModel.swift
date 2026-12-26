import AppKit
import Observation

enum Page: Hashable { case scope(Scope), search }

struct Toast: Equatable {
    var text: String
    var undo = false
}

/// Holds app state and handles all actions. The UI reads state and calls methods here.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable { case starting, ready, unavailable(path: String, volume: String?), failed(String), moving }

    enum Event {
        case phase, subscriptions, counts, page, progress, reader, selection, newArticles, toast
        /// When reset is true, the content has changed. Scroll to the top. Otherwise, preserve the scroll position.
        case list(reset: Bool)
        case rows(Set<Int64>)
    }

    private(set) var phase = Phase.starting
    private(set) var subs = Subscriptions()
    private(set) var unread: [Int64: Int] = [:]
    private(set) var progress = RefreshProgress()
    private(set) var toast: Toast?
    @ObservationIgnored private(set) var index = FeedIndex()

    // Current page
    private(set) var page = Page.scope(.all)
    private(set) var loading = false
    @ObservationIgnored private(set) var rows = ListRows()
    @ObservationIgnored private var snapshot = Snapshot()
    @ObservationIgnored private var staged: Snapshot?
    private(set) var newCount = 0
    private(set) var selected: Int64?
    private(set) var openID: Int64?
    /// Defer loading the article body until the user stops paging.
    private(set) var skimming = false
    private(set) var caughtUp = false
    var search = SearchRequest()
    private(set) var searchTerms: [String] = []
    private(set) var searchTruncated = false

    @ObservationIgnored private var views: [String: ViewState] = [:]
    @ObservationIgnored private var cache: [Int64: ArticleRow] = [:]
    /// Apply pending database changes to query results as they arrive.
    @ObservationIgnored private var pendingRead: [Int64: Bool] = [:]
    @ObservationIgnored private var pendingSaved: [Int64: Bool] = [:]
    /// Keep articles read during this session in place even in the unread view.
    @ObservationIgnored private var keep: Set<Int64> = []
    /// Keep articles hidden with “Mark as Read and Hide” off this page during automatic updates.
    @ObservationIgnored private var hidden: Set<Int64> = []
    @ObservationIgnored private var token = 0
    /// Defer new arrivals until the current list query finishes.
    @ObservationIgnored private var reloading = false
    @ObservationIgnored private var absorbLater = false
    @ObservationIgnored private var opening = false
    @ObservationIgnored private var skimTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var back: [Page] = []
    @ObservationIgnored private var forward: [Page] = []
    @ObservationIgnored private(set) var recentScopes: [Scope] = []

    @ObservationIgnored private(set) var library: Library?
    @ObservationIgnored private var mainDB: Connection?
    @ObservationIgnored private var coordinator: RefreshCoordinator?
    @ObservationIgnored let location: LibraryLocation
    @ObservationIgnored let undo = UndoManager()
    @ObservationIgnored let http = HTTPClient()
    @ObservationIgnored private var observers: [(Event) -> Void] = []
    /// The list view reports whether it is scrolled to the top.
    @ObservationIgnored var isAtTop: () -> Bool = { true }
    @ObservationIgnored let icons = NSCache<NSNumber, NSImage>()
    @ObservationIgnored let thumbs = NSCache<NSString, CGImageBox>()
    @ObservationIgnored private var iconTasks: Set<Int64> = []
    @ObservationIgnored private var iconRetry: [Int64: Date] = [:]

    init(location: LibraryLocation = LibraryLocation()) {
        self.location = location
        thumbs.totalCostLimit = 32 << 20
        undo.levelsOfUndo = 50
    }

    func observe(_ f: @escaping (Event) -> Void) { observers.append(f) }
    private func emit(_ e: Event) { observers.forEach { $0(e) } }

    // MARK: Opening and closing the library

    func start() async {
        // Mounting a drive can trigger multiple notifications. Open the library only once.
        guard library == nil, !opening else { return }
        switch location.resolve() {
        case .missing(let path, let volume): set(.unavailable(path: path, volume: volume))
        case .available(let root): await open(root)
        }
    }

    @discardableResult
    private func open(_ root: URL) async -> Bool {
        opening = true
        defer { opening = false }
        do {
            let l = try await Task.detached { try Library(root: root) }.value
            library = l
            if Settings.checkLibrary {
                guard try await l.reader.isIntact() else {
                    throw LocationProblem.unusable("It was damaged when the disk was disconnected. Restore the folder from a backup, or choose another location.")
                }
                Settings.checkLibrary = false
            }
            mainDB = try Connection(path: Library.database(root).path, queryOnly: true)
            let c = RefreshCoordinator(store: l.store, interval: Settings.interval) { [weak self] p in
                Task { @MainActor [weak self] in self?.progressed(p) }
            }
            coordinator = c
            views = try await l.reader.viewStates()
            subs = try await l.reader.subscriptions()
            unread = try await l.reader.unreadCounts()
            index = FeedIndex(subs)
            if case .scope(let s) = page, s == .all, let saved = Settings.lastScope.flatMap(Scope.init(key:)), exists(saved) { page = .scope(saved) }
            if case .scope(let s) = page, !exists(s) { page = .scope(.all) }
            set(.ready)
            emit(.subscriptions)
            emit(.page)
            await reload(reset: true)
            return true
        } catch {
            await closeLibrary()
            set(.failed(error.localizedDescription))
            return false
        }
    }

    private func set(_ p: Phase) { phase = p; emit(.phase) }

    /// Close all files before ejecting the drive, moving the library, or quitting.
    func closeLibrary() async {
        token += 1
        reloading = false
        loading = false
        absorbLater = false
        skimTask?.cancel()
        reloadTask?.cancel()
        let c = coordinator, l = library
        coordinator = nil
        library = nil
        mainDB?.close()
        mainDB = nil
        await c?.close()
        await c?.drain()
        await l?.close()
        progress = RefreshProgress()
        cache = [:]
        icons.removeAllObjects()
    }

    /// Handle drive ejection or disconnection.
    /// - Parameter unexpected: If the drive disconnected without ejecting, check the database on the next open.
    func libraryBecameUnavailable(unexpected: Bool) async {
        guard library != nil || phase == .ready else { return }
        if unexpected { Settings.checkLibrary = true }
        closeReader()
        // Save the drive name while it may still be available during ejection.
        let root = library?.root, path = root?.path ?? ""
        let name = try? root?.resourceValues(forKeys: [.volumeNameKey]).volumeName
        await closeLibrary()
        if case .missing(let p, let v) = location.resolve() { set(.unavailable(path: p, volume: v)) } else { set(.unavailable(path: path, volume: name)) }
    }

    /// Check for a disconnected drive after a database error.
    private func handle(_ error: Error) {
        guard let e = error as? SQLiteError, library != nil else { return }
        if e.isStorageFailure, case .missing = location.resolve() {
            Task { await libraryBecameUnavailable(unexpected: true) }
        } else if e.isStorageFailure {
            show(Toast(text: "MoleFeed couldn't write to the library. \(e.message)"))
        }
    }

    private func write(_ body: @escaping @Sendable (Store) async throws -> Void, then: (@MainActor () -> Void)? = nil) {
        guard let store = library?.store else { return }
        Task {
            do { try await body(store) } catch { handle(error) }
            then?()
        }
    }

    /// Move the library and return its previous location so the UI can offer to move the old copy to the Trash.
    func moveLibrary(to root: URL) async throws -> URL? {
        guard let l = library else { throw CocoaError(.fileNoSuchFile) }
        let old = l.root
        let needed = await Task.detached { LibraryMigrator.size(old) }.value
        try await Task.detached { try LibraryMigrator.check(root, current: old, needed: needed) }.value
        closeReader()
        let c = coordinator
        coordinator = nil
        await c?.close()
        await c?.drain()
        set(.moving)
        do {
            try await LibraryMigrator.copy(l, to: root)
        } catch {
            await closeLibrary()
            await start()
            throw error
        }
        await closeLibrary()
        // Save the new location only after it opens successfully. Otherwise, revert and wait for the original drive if necessary.
        guard await open(root) else {
            await start()
            throw LocationProblem.unusable("")
        }
        location.save(root)
        return old
    }

    /// Switch to an existing library without copying or merging data.
    func useLibrary(at root: URL) async throws {
        closeReader()
        await closeLibrary()
        forgetSession()
        guard await open(root) else {
            let why = if case .failed(let m) = phase { m } else { "" }
            await start()
            throw LocationProblem.unusable(why)
        }
        location.save(root)
    }

    /// IDs are local to each library. Clear undo history, browsing history, and the current list when switching.
    private func forgetSession() {
        undo.removeAllActions()
        dismissToast()
        page = .scope(.all)
        Settings.lastScope = nil
        back = []; forward = []; recentScopes = []
        keep = []; hidden = []; pendingRead = [:]; pendingSaved = [:]
        selected = nil
        search = SearchRequest()
        iconRetry = [:]
        snapshot = Snapshot()
        rows = ListRows()
    }

    func storageUsage() async -> (data: Int64, cache: Int64) {
        guard let l = library else { return (0, 0) }
        let db = Library.database(l.root).deletingLastPathComponent()
        return (await Task.detached { LibraryMigrator.size(db) }.value, await l.images.usage())
    }

    func clearCache() async {
        await library?.images.clear()
        thumbs.removeAllObjects()
        icons.removeAllObjects()
        emit(.subscriptions)
        emit(.list(reset: false))
    }

    // MARK: Names and counts

    func exists(_ s: Scope) -> Bool {
        switch s {
        case .feed(let id): subs.feeds[id] != nil
        case .folder(let id): subs.folder(id) != nil
        default: true
        }
    }

    func title(_ s: Scope) -> String {
        switch s {
        case .today: "Today"
        case .all: "All"
        case .readLater: "Read later"
        case .recentlyRead: "Recently read"
        case .folder(let id): subs.folder(id)?.name ?? ""
        case .feed(let id): subs.feeds[id]?.name ?? ""
        }
    }

    func unreadCount(_ s: Scope) -> Int {
        switch s {
        case .feed(let id): unread[id] ?? 0
        case .folder(let id): (subs.folder(id)?.feedIDs ?? []).reduce(0) { $0 + (unread[$1] ?? 0) }
        case .all: subs.feeds.keys.reduce(0) { $0 + (unread[$1] ?? 0) }
        default: 0
        }
    }

    func view(_ s: Scope) -> ViewState { views[s.key] ?? ViewState() }
    var currentScope: Scope? { if case .scope(let s) = page { s } else { nil } }
    var currentView: ViewState {
        guard let s = currentScope else { return ViewState(unreadOnly: false) }
        return view(s)
    }

    func setView(_ change: (inout ViewState) -> Void) {
        guard let s = currentScope else { return }
        var v = view(s)
        let old = v
        change(&v)
        guard v != old else { return }
        views[s.key] = v
        let new = v
        write { try await $0.setViewState(s, new) }
        resetKeep()
        if v.layout != old.layout, v.unreadOnly == old.unreadOnly, v.oldestFirst == old.oldestFirst { emit(.list(reset: false)) } else { Task { await reload(reset: true) } }
        emit(.page)
    }

    // MARK: Navigation

    func go(_ p: Page, record: Bool = true) {
        guard phase == .ready else { return }
        if case .scope(let s) = p {
            guard exists(s) else { return }
            Settings.lastScope = s.key
            recentScopes.removeAll { $0 == s }
            recentScopes.insert(s, at: 0)
            recentScopes = Array(recentScopes.prefix(8))
        }
        closeReader()
        if record, p != page { back.append(page); forward = [] }
        page = p
        keep = []
        hidden = []
        staged = nil
        newCount = 0
        selected = nil
        caughtUp = false
        emit(.page)
        emit(.newArticles)
        if p == .search { runSearch() } else { Task { await reload(reset: true) } }
    }

    /// Remove read articles except the current one so J/K navigation keeps its place.
    private func resetKeep() { keep = openID.map { [$0] } ?? [] }

    func goBack() { if let p = back.popLast() { forward.append(page); go(p, record: false) } }
    func goForward() { if let p = forward.popLast() { back.append(page); go(p, record: false) } }

    /// In the sidebar, unfiled feeds follow folders.
    private var order: [Scope] {
        [.all] + subs.folders.flatMap { f in [Scope.folder(f.id)] + (f.isExpanded ? f.feedIDs.map(Scope.feed) : []) } + subs.looseFeedIDs.map(Scope.feed)
    }

    func stepScope(_ d: Int) {
        let o = order
        let i = currentScope.flatMap { o.firstIndex(of: $0) } ?? (d > 0 ? -1 : o.count)
        if o.indices.contains(i + d) { go(.scope(o[i + d])) }
    }

    /// The next feed or folder with unread articles to suggest when the user finishes this page.
    var nextUnread: Scope? {
        guard let current = currentScope else { return nil }
        let sameKind: [Scope] = if case .folder = current { subs.folders.map { .folder($0.id) } } else {
            subs.folders.flatMap { $0.feedIDs.map(Scope.feed) } + subs.looseFeedIDs.map(Scope.feed)
        }
        let start = sameKind.firstIndex(of: current).map { $0 + 1 } ?? 0
        return (Array(sameKind[start...]) + Array(sameKind[..<start])).first { $0 != current && unreadCount($0) > 0 }
    }

    // MARK: Article list

    func reload(reset: Bool) async {
        guard let l = library, let s = currentScope else { return }
        token += 1
        let mine = token
        if reset { loading = true }
        reloading = true
        do {
            let result = try await l.reader.snapshot(s, view(s), keep: keep)
            guard mine == token else { return }
            reloading = false
            apply(visible(result), reset: reset)
        } catch { if mine == token { reloading = false; loading = false; handle(error) } }
        if mine == token, absorbLater { absorbLater = false; await absorbNew() }
    }

    private func visible(_ s: Snapshot) -> Snapshot {
        hidden.isEmpty ? s : Snapshot(entries: s.entries.filter { !hidden.contains($0.id) }, maxID: s.maxID)
    }

    private func apply(_ s: Snapshot, reset: Bool) {
        snapshot = s
        rows = ListRows(s.entries)
        staged = nil
        newCount = 0
        loading = false
        cache = [:]
        if !s.entries.isEmpty { caughtUp = false }
        if let id = selected, openID == nil, rows.index(of: id) == nil { selected = nil }
        emit(.list(reset: reset))
        emit(.newArticles)
    }

    /// Insert new arrivals at the top if the user is there. Otherwise, show a notice without shifting the view.
    private func absorbNew() async {
        guard let l = library, let s = currentScope, !s.isChronicle else { return }
        // Interrupting a feed switch could leave the list showing the previous feed.
        guard !reloading else { absorbLater = true; return }
        token += 1
        let mine = token
        guard let r = try? await l.reader.snapshot(s, view(s), keep: keep), mine == token else { return }
        let result = visible(r)
        let added = result.entries.reduce(0) { $0 + ($1.id > snapshot.maxID ? 1 : 0) }
        if (openID == nil && isAtTop()) || rows.isEmpty {
            apply(result, reset: false)
        } else if added > 0 {
            staged = result
            newCount = added
            emit(.newArticles)
        }
    }

    func showNew() {
        guard staged != nil else { return }
        selected = nil
        // Query again because the results may have changed since the notice appeared.
        Task { await reload(reset: true) }
    }

    /// Load row content in batches just before it comes into view.
    func row(at index: Int) -> ArticleRow? {
        guard rows.entries.indices.contains(index) else { return nil }
        let id = rows.entries[index].id
        if let r = cache[id] { return r }
        if cache.count > 2000 { cache = [:] }
        load(rows.entries[max(0, index - 20)..<min(rows.entries.count, index + 60)].map(\.id))
        return cache[id]
    }

    func article(_ id: Int64) -> ArticleRow? {
        if cache[id] == nil { load([id]) }
        return cache[id]
    }

    private func load(_ ids: [Int64]) {
        guard let db = mainDB else { return }
        do {
            for (id, var r) in try Queries.rows(db, ids.filter { cache[$0] == nil }) {
                if let v = pendingRead[id] { r.isRead = v }
                if let v = pendingSaved[id] { r.isSaved = v }
                cache[id] = r
            }
        } catch { handle(error) }
    }

    func feedName(_ id: Int64) -> String {
        if let f = subs.feeds[id] { return f.name }
        // Feeds the user no longer follows that still have saved articles.
        return (try? mainDB?.one("SELECT coalesce(custom_title,title) FROM feed WHERE id=?", id) { $0.text(0) }) ?? ""
    }

    // MARK: Search

    func runSearch() {
        guard page == .search, let l = library else { return }
        token += 1
        reloading = false
        let mine = token, q = search
        loading = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard mine == token else { return }
            do {
                let r = try await l.searcher.search(q)
                guard mine == token else { return }
                searchTerms = r.terms
                searchTruncated = r.truncated
                selected = nil
                apply(Snapshot(entries: r.entries, maxID: .max), reset: true)
            } catch { if mine == token { loading = false; handle(error) } }
        }
    }

    func snippet(_ id: Int64) async -> String? {
        guard page == .search, !searchTerms.isEmpty else { return nil }
        return try? await library?.searcher.snippet(id, terms: searchTerms)
    }

    // MARK: Selection and reading

    func select(_ id: Int64?) { selected = id; emit(.selection) }

    func step(_ d: Int, open: Bool, repeating: Bool = false) {
        guard !rows.isEmpty else { return }
        let i = (openID ?? selected).flatMap { rows.index(of: $0) }
        let next = i.map { $0 + d } ?? (d > 0 ? 0 : rows.entries.count - 1)
        guard rows.entries.indices.contains(next) else {
            if !repeating, openID != nil { NSSound.beep() }
            return
        }
        let id = rows.entries[next].id
        guard open else { select(id); return }
        skimTask?.cancel()
        guard repeating else { self.open(id); return }
        // While the key is held down, move only the selection. Load the body and mark it as read once navigation stops.
        selected = id
        if openID != nil { openID = id; skimming = true }
        emit(.selection)
        skimTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { self.open(id) }
        }
    }

    func open(_ id: Int64) {
        guard let a = article(id) else { return }
        skimTask?.cancel()
        skimming = false
        selected = id
        openID = id
        apply(read: true, to: [id], history: true)
        if !a.isRead { countChanged(a.feedID, -1) }
        emit(.selection)
        emit(.reader)
    }

    func closeReader() {
        guard openID != nil else { return }
        skimTask?.cancel()
        skimming = false
        openID = nil
        emit(.reader)
        if newCount > 0 { emit(.newArticles) }
    }

    func toggleOpen() { if openID != nil { closeReader() } else if let id = selected ?? rows.entries.first?.id { open(id) } }

    func content(_ id: Int64) async -> ArticleContent? {
        do { return try await library?.reader.content(id) } catch { handle(error); return nil }
    }

    /// ID of the next article to preload.
    var following: Int64? {
        guard let i = openID.flatMap({ rows.index(of: $0) }), rows.entries.indices.contains(i + 1) else { return nil }
        return rows.entries[i + 1].id
    }

    // MARK: Read status and saved articles

    private func apply(read: Bool, to ids: [Int64], history: Bool) {
        for id in ids {
            pendingRead[id] = read
            cache[id]?.isRead = read
            if read { keep.insert(id) }
        }
        let set = Set(ids)
        write({ try await $0.setRead(ids, read, history: history) }) { [self] in
            for id in ids where pendingRead[id] == read { pendingRead[id] = nil }
            scheduleCounts()
        }
        emit(.rows(set))
    }

    private func countChanged(_ feed: Int64, _ d: Int) {
        guard subs.feeds[feed] != nil else { return }
        unread[feed] = max(0, (unread[feed] ?? 0) + d)
        emit(.counts)
    }

    @ObservationIgnored private var countTask: Task<Void, Never>?
    private func scheduleCounts() {
        countTask?.cancel()
        countTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, pendingRead.isEmpty else { return }
            await reloadCounts()
        }
    }

    private func reloadCounts() async {
        guard let l = library, let u = try? await l.reader.unreadCounts(), u != unread else { return }
        unread = u
        emit(.counts)
    }

    var target: Int64? { openID ?? selected }

    func toggleRead(_ id: Int64? = nil) {
        guard let id = id ?? target, let a = article(id) else { return }
        apply(read: !a.isRead, to: [id], history: true)
        countChanged(a.feedID, a.isRead ? 1 : -1)
        if openID == id { emit(.reader) }
    }

    func toggleSaved(_ id: Int64? = nil) {
        guard let id = id ?? target, let a = article(id) else { return }
        let on = !a.isSaved
        pendingSaved[id] = on
        cache[id]?.isSaved = on
        write({ try await $0.setSaved(id, on) }) { [self] in if pendingSaved[id] == on { pendingSaved[id] = nil } }
        emit(.rows([id]))
        if openID == id { emit(.reader) }
        show(Toast(text: on ? "Saved to Read later" : "Removed from Read later"))
    }

    /// Mark the article as read and remove it from the list.
    func hide(_ id: Int64? = nil) {
        guard let id = id ?? target, let a = article(id), let i = rows.index(of: id) else { return }
        let wasRead = a.isRead
        if openID == id { closeReader() }
        apply(read: true, to: [id], history: true)
        if !wasRead { countChanged(a.feedID, -1) }
        keep.remove(id)
        hidden.insert(id)
        let entry = rows.entries[i], shown = page
        var list = rows.entries
        list.remove(at: i)
        rows = ListRows(list)
        selected = list.isEmpty ? nil : list[min(i, list.count - 1)].id
        emit(.list(reset: false))
        undo.registerUndo(withTarget: self) { m in
            MainActor.assumeIsolated {
                if !wasRead { m.apply(read: false, to: [id], history: false); m.countChanged(a.feedID, 1) }
                m.show(Toast(text: "Article restored"))
                // If the page has changed, restore only the status to avoid inserting the article into an unrelated list.
                guard m.page == shown else { return }
                m.hidden.remove(id)
                m.keep.insert(id)
                var list = m.rows.entries
                if m.rows.index(of: id) == nil { list.insert(entry, at: min(i, list.count)) }
                m.rows = ListRows(list)
                m.selected = id
                m.emit(.list(reset: false))
            }
        }
        undo.setActionName("Hide Article")
        show(Toast(text: "Article hidden", undo: true))
    }

    /// - Parameter olderThan: Mark only articles older than this many days.
    func markAllRead(_ scope: Scope? = nil, olderThan days: Int? = nil) {
        // Read later and Recently read have no option to mark all articles as read.
        guard let s = scope ?? currentScope, !s.isChronicle, let store = library?.store else { return }
        let current = s == currentScope
        // For context menu actions on other feeds, use the time of the action as the cutoff.
        let limit = current ? snapshot.maxID : Int64.max
        let before = days.map { Date().timestamp - Timestamp($0) * Tuning.day }
        Task {
            do {
                let ids = try await store.markAllRead(s, upTo: limit, olderThan: before)
                guard !ids.isEmpty else { show(Toast(text: "No unread articles to mark")); return }
                resetKeep()
                registerMarkUndo(ids)
                show(Toast(text: "Marked \(ids.count.formatted()) article\(ids.count == 1 ? "" : "s") as read", undo: true))
                caughtUp = current && days == nil
                await reloadCounts()
                await reload(reset: current)
            } catch { handle(error) }
        }
    }

    private func registerMarkUndo(_ ids: [Int64]) {
        undo.registerUndo(withTarget: self) { m in
            MainActor.assumeIsolated {
                m.write({ try await $0.setRead(ids, false, history: false) }) {
                    m.caughtUp = false
                    m.show(Toast(text: "\(ids.count.formatted()) article\(ids.count == 1 ? "" : "s") marked as unread"))
                    Task { await m.reloadCounts(); await m.reload(reset: true) }
                }
            }
        }
        undo.setActionName("Mark All as Read")
    }

    // MARK: Refresh

    func refresh(_ ids: [Int64]? = nil) {
        guard let c = coordinator else { return }
        let all = ids ?? Array(subs.feeds.keys)
        run { await c.refresh(all) } report: { [self] s in
            if s.offline { show(Toast(text: "Couldn't connect. Check your network or proxy.")) }
        }
    }

    func refreshCurrent() {
        resetKeep()
        hidden = []
        switch page {
        case .scope(.feed(let id)): refresh([id])
        case .scope(.folder(let id)): refresh(subs.folder(id)?.feedIDs ?? [])
        case .search: runSearch(); return
        default: refresh()
        }
        // Also remove read articles when refreshing.
        Task { await reload(reset: false) }
    }

    /// Automatic refresh does nothing in manual mode.
    func autoRefresh() async { if Settings.refreshMinutes > 0 { await refreshDue() } }

    func refreshDue() async {
        guard let c = coordinator, await c.isDue() else { return }
        await perform { await c.refreshDue() }
    }

    func cancelRefresh() { Task { await coordinator?.cancel() } }

    private func run(_ body: @escaping () async -> RefreshSummary, report: @escaping (RefreshSummary) -> Void) {
        Task { report(await perform(body)) }
    }

    @discardableResult
    private func perform(_ body: () async -> RefreshSummary) async -> RefreshSummary {
        // Declare an activity to prevent throttling while the window is closed. Allow system sleep.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Refreshing feeds")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let s = await body()
        guard let l = library else { return s }
        do { try await l.store.maintain(now: Date().timestamp, autoRead: Settings.autoReadOld) } catch { handle(error) }
        await refreshed()
        await findIcons()
        await l.images.trim()
        return s
    }

    private func progressed(_ p: RefreshProgress) {
        progress = p
        emit(.progress)
        // Update the UI at most once per second while fetching feeds.
        guard p.running, reloadTask == nil else { return }
        reloadTask = Task {
            try? await Task.sleep(for: .seconds(1))
            reloadTask = nil
            if !Task.isCancelled { await refreshed() }
        }
    }

    private func refreshed() async {
        await reloadSubscriptions()
        await reloadCounts()
        await absorbNew()
    }

    func reloadSubscriptions() async {
        guard let l = library, let s = try? await l.reader.subscriptions() else { return }
        subs = s
        index = FeedIndex(s)
        if case .scope(let c) = page, !exists(c) { go(.scope(.all), record: false) }
        emit(.subscriptions)
    }

    // MARK: Icons and thumbnails

    func icon(_ id: Int64) -> NSImage? {
        if let i = icons.object(forKey: id as NSNumber) { return i }
        guard let url = subs.feeds[id]?.iconURL?.nonEmpty, let images = library?.images, iconTasks.insert(id).inserted else { return nil }
        Task {
            let image = await images.image([url], .icon)
            iconTasks.remove(id)
            if let image {
                icons.setObject(NSImage(cgImage: image, size: NSSize(width: 18, height: 18)), forKey: id as NSNumber)
                emit(.counts)
            }
        }
        return nil
    }

    private func findIcons() async {
        guard let l = library else { return }
        let missing = subs.feeds.values.filter { $0.iconURL == nil && $0.lastSuccessAt != nil && (iconRetry[$0.id] ?? .distantPast) < Date() }
        guard !missing.isEmpty else { return }
        var unreachable: [Int64] = []
        await withTaskGroup(of: Int64?.self) { group in
            var it = missing.makeIterator()
            func next() {
                guard let f = it.next() else { return }
                group.addTask {
                    do {
                        let url = try await l.images.findIcon(feedURL: f.url, siteURL: f.siteURL, imageURL: f.imageURL)
                        try await l.store.setIcon(f.id, url ?? "")
                        return nil
                    } catch { return f.id }
                }
            }
            for _ in 0..<4 { next() }
            for await failed in group {
                if let failed { unreachable.append(failed) }
                if library === l { next() }
            }
        }
        // If the site is temporarily unreachable, retry in a few hours instead of recording a missing icon.
        for id in unreachable { iconRetry[id] = Date(timeIntervalSinceNow: 6 * 3600) }
        if library === l { await reloadSubscriptions() }
    }

    func thumbnail(_ row: ArticleRow) async -> CGImage? {
        guard !row.thumbs.isEmpty, let images = library?.images else { return nil }
        let key = row.thumbs.joined() as NSString
        if let b = thumbs.object(forKey: key) { return b.image }
        guard let i = await images.image(row.thumbs, .thumbnail(width: Int(Theme.thumb.width) * 2, height: Int(Theme.thumb.height) * 2)) else { return nil }
        thumbs.setObject(CGImageBox(i), forKey: key, cost: i.bytesPerRow * i.height)
        return i
    }

    func cachedThumbnail(_ row: ArticleRow) -> CGImage? { thumbs.object(forKey: row.thumbs.joined() as NSString)?.image }

    /// Release UI memory when the window closes and keep the list position.
    func releaseMemory() {
        thumbs.removeAllObjects()
        cache = [:]
        malloc_zone_pressure_relief(nil, 0)
    }

    // MARK: Notifications

    func show(_ t: Toast) {
        toast = t
        emit(.toast)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(t.undo ? 8 : 3))
            if !Task.isCancelled { dismissToast() }
        }
    }

    func dismissToast() { toast = nil; emit(.toast) }

    // MARK: Subscriptions

    /// Apply a subscription change and refresh the sidebar.
    func edit(_ body: @escaping @Sendable (Store) async throws -> Void, then: (@MainActor () -> Void)? = nil) {
        guard let store = library?.store else { return }
        Task {
            do { try await body(store) } catch { handle(error) }
            await reloadSubscriptions()
            await reloadCounts()
            then?()
        }
    }

    func syncWeChat(_ preview: ParsedFeed, feed: Feed, url: String) async -> Bool {
        guard let l = library, let account = try? WeReadAccount(key: feed.url), (try? WeReadAccount(key: url)) == account else { return false }
        do {
            if feed.url != url {
                guard try await l.store.changeURL(feed.id, url) else { return false }
            }
            let now = Date().timestamp
            let result = try await l.store.ingest(feedID: feed.id, feed: preview, meta: FetchMetadata(),
                                                  now: now, nextFetch: now + Settings.interval)
            await reloadSubscriptions()
            await reload(reset: false)
            show(Toast(text: "Added \(result.inserted) articles from WeChat"))
            return true
        } catch { handle(error); return false }
    }

    func follow(_ f: DiscoveredFeed, folder: Int64?) async -> Store.FollowResult? {
        guard let l = library else { return nil }
        do {
            let r = try await l.store.follow(url: f.url, title: f.title, siteURL: f.siteURL, folderID: folder)
            if case .added(let id) = r {
                // Show all articles in newly followed feeds so they don't appear empty.
                let v = ViewState(unreadOnly: false)
                views[Scope.feed(id).key] = v
                try await l.store.setViewState(.feed(id), v)
            }
            if let preview = f.weChatPreview {
                let now = Date().timestamp
                _ = try await l.store.ingest(feedID: r.id, feed: preview, meta: FetchMetadata(),
                                             now: now, nextFetch: now + Settings.interval)
                await reloadSubscriptions()
                return r
            }
            await reloadSubscriptions()
            refresh([r.id])
            return r
        } catch { handle(error); return nil }
    }

    func importOPML(_ o: OPMLResult) async -> Store.ImportResult? {
        guard let l = library else { return nil }
        do {
            let r = try await l.store.importOPML(o)
            await reloadSubscriptions()
            go(.scope(.all))
            Task { await refreshDue() }
            return r
        } catch { handle(error); return nil }
    }

    func unfollow(_ ids: [Int64]) {
        let names = ids.compactMap { subs.feeds[$0]?.name }
        edit({ try await $0.unfollow(ids) }) { [self] in
            undo.registerUndo(withTarget: self) { m in
                MainActor.assumeIsolated { m.edit({ try await $0.undoUnfollow(ids) }) { m.show(Toast(text: "Following again")); Task { await m.reload(reset: false) } } }
            }
            undo.setActionName("Unfollow")
            show(Toast(text: names.count == 1 ? "Unfollowed \(names[0])" : "Unfollowed \(names.count) sources", undo: true))
            Task { await reload(reset: false) }
        }
    }

    func toggleFavorite(_ s: Scope) {
        let on = !isFavorite(s)
        edit({ try await $0.setFavorite(s, on) }) { [self] in emit(.page) }
    }

    func isFavorite(_ s: Scope) -> Bool {
        switch s {
        case .feed(let id): subs.feeds[id]?.isFavorite ?? false
        case .folder(let id): subs.folder(id)?.isFavorite ?? false
        default: false
        }
    }

    func setExpanded(_ id: Int64, _ on: Bool) {
        guard let i = subs.folders.firstIndex(where: { $0.id == id }) else { return }
        subs.folders[i].isExpanded = on
        emit(.subscriptions)
        write { try await $0.setExpanded(id, on) }
    }

    func applyInterval() {
        let c = coordinator, i = Settings.interval
        Task { await c?.setInterval(i) }
    }

    /// Update group headings and relative times when the date changes.
    func dayChanged() { rows = ListRows(rows.entries); emit(.list(reset: false)) }
}

final class CGImageBox: Sendable {
    let image: CGImage
    init(_ i: CGImage) { image = i }
}
