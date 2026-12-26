import Foundation

func item(_ title: String, guid: String? = nil, link: String? = nil, html: String = "<p>body</p>", at: Timestamp? = nil) -> ParsedItem {
    ParsedItem(guid: guid, link: link, title: title, html: html, published: at)
}

func storeChecks() async {
    let now = Date().timestamp, day = Tuning.day

    func open() throws -> Library { try Library(root: temporary().appending(path: Library.folderName)) }
    @Sendable func ingest(_ l: Library, _ id: Int64, _ items: [ParsedItem], at: Timestamp) async throws -> Store.IngestResult {
        try await l.store.ingest(feedID: id, feed: ParsedFeed(title: "F", siteURL: "https://f.example", items: items), meta: FetchMetadata(), now: at, nextFetch: at + 1800)
    }
    func follow(_ l: Library, _ host: String, folder: Int64? = nil) async throws -> Int64 {
        try await l.store.follow(url: "https://\(host)/feed", title: host, siteURL: nil, folderID: folder).id
    }
    func consistent(_ l: Library, _ name: String) async throws {
        equal(try await l.store.inspect("SELECT count(*) FROM article_fts"), try await l.store.inspect("SELECT count(*) FROM article"), "index matches articles: \(name)")
    }
    func ids(_ l: Library, _ s: Scope, unread: Bool = false, keep: Set<Int64> = []) async throws -> [Int64] {
        try await l.reader.snapshot(s, ViewState(unreadOnly: unread), keep: keep).entries.map(\.id)
    }

    await section("Ingest and identity") {
        let l = try open(), f = try await follow(l, "f.example")
        let first = [item("new", guid: "1", link: "https://f.example/1", at: now - day), item("old", guid: "2", link: "https://f.example/2", at: now - 10 * day),
                     item("future", guid: "3", at: now + 90 * day), item("undated", guid: "4")]
        equal(try await ingest(l, f, first, at: now - 60).inserted, 4, "first fetch")
        equal(try await l.reader.unreadCounts()[f], 3, "only the last 7 days are unread")
        equal(try await ingest(l, f, first, at: now).inserted, 0, "same items again")
        equal(try await l.store.inspect("SELECT count(*) FROM article WHERE sort_date>\(now)"), 0, "future dates are not kept at the top")
        // Edits preserve read status and sort order.
        let one = try await l.store.inspect("SELECT id FROM article WHERE identity_key='g:1'")
        try await l.store.setRead([one], true, history: true)
        let edited = item("new title", guid: "1", link: "https://f.example/1", html: "<p>完全不同的内容</p>", at: now)
        equal(try await ingest(l, f, [edited], at: now).updated, 1, "edited article updates")
        equal(try await l.reader.rows([one])[one].map { [$0.title, "\($0.isRead)", "\($0.date)"] }, ["new title", "true", "\(now - day)"], "stays read and in place")
        equal(try await l.searcher.search(SearchRequest(text: "不同")).entries.map(\.id), [one], "index follows the edit")
        equal(try await ingest(l, f, [item("new title", guid: "changed", link: "http://f.example/1?utm_source=rss")], at: now).inserted, 0, "changed guid, same link and title")
        equal(try await ingest(l, f, [item("new title 2", guid: "changed", link: "https://f.example/1")], at: now).inserted, 0, "alias is remembered")
        // Daily posts with identical titles and links but different GUIDs and dates are separate articles.
        equal(try await ingest(l, f, [item("Daily", guid: "d1", link: "https://f.example/daily", html: "one", at: now - day)], at: now).inserted, 1, "daily report")
        equal(try await ingest(l, f, [item("Daily", guid: "d2", link: "https://f.example/daily", html: "two", at: now)], at: now).inserted, 1, "next day's report is a new article")
        // For items without GUIDs, link uniqueness can vary across fetches.
        let x = item("X", link: "https://f.example/shared", at: now), y = item("Y", link: "https://f.example/shared", at: now)
        equal(try await ingest(l, f, [x], at: now).inserted, 1, "link seen once")
        equal(try await ingest(l, f, [y, x], at: now).inserted, 1, "link shared later: only the other article is new")
        equal(try await ingest(l, f, [y], at: now).inserted, 0, "and unique again")
        equal(try await ingest(l, f, [item("a", link: "https://f.example/"), item("b", link: "https://f.example/")], at: now).inserted, 2, "home page links do not merge articles")
        equal(try await ingest(l, f, [item("p", guid: "dup", link: "https://f.example/p"), item("q", guid: "dup", link: "https://f.example/q")], at: now).inserted, 2, "repeated guid")
        let wx = "https://mp.weixin.qq.com/s?__biz=A&mid=1&idx="
        equal(try await ingest(l, f, [item("w1", link: wx + "1&sn=x"), item("w2", link: wx + "2&sn=x")], at: now).inserted, 2, "WeChat links differ by idx")
        try await consistent(l, "ingest")
        await l.close()
    }

    await section("Reading state") {
        let l = try open(), f = try await follow(l, "f.example")
        _ = try await ingest(l, f, (1...5).map { item("a\($0)", guid: "\($0)", at: now - Timestamp($0) * 60) }, at: now)
        let view = try await l.reader.snapshot(.all, ViewState())
        _ = try await ingest(l, f, [item("late", guid: "late", at: now)], at: now)
        let changed = try await l.store.markAllRead(.all, upTo: view.maxID, olderThan: nil)
        equal(changed.count, 5, "mark all read")
        equal(try await l.reader.unreadCounts()[f], 1, "articles that arrived later stay unread")
        equal(try await ids(l, .recentlyRead).count, 0, "bulk marking is not reading history")
        try await l.store.setRead(changed, false, history: false)
        equal(try await l.reader.unreadCounts()[f], 6, "undo")
        let a = view.entries[2].id
        try await l.store.setRead([a], true, history: true)
        equal(try await ids(l, .recentlyRead), [a], "recently read")
        check(try await !ids(l, .all, unread: true).contains(a), "read article leaves the unread list")
        equal(try await ids(l, .all, unread: true, keep: [a]).firstIndex(of: a), 3, "but keeps its place while browsing")
        equal(try await l.store.markAllRead(.feed(f), upTo: .max, olderThan: now - 200).count, 2, "older than")
        await l.close()
    }

    await section("Today") {
        let l = try open(), f = try await follow(l, "f.example")
        _ = try await ingest(l, f, [item("initial-3d", guid: "0", at: now - 3 * day), item("fresh", guid: "1", at: now - 3600)], at: now - 100)
        _ = try await ingest(l, f, [item("late-3d", guid: "2", at: now - 3 * day), item("late-9d", guid: "3", at: now - 9 * day)], at: now)
        let titles = try await l.reader.rows(try await ids(l, .today)).values.map(\.title).sorted()
        equal(titles, ["fresh", "late-3d"], "recent and late-arriving articles, not the initial backlog")
        await l.close()
    }

    await section("Folders, unfollow and cleanup") {
        let l = try open()
        let a = try await l.store.folder(named: "A"), b = try await l.store.folder(named: "B")
        let f = try await follow(l, "f.example", folder: a), g = try await follow(l, "g.example", folder: a)
        try await l.store.move(feed: f, from: a, to: b, before: nil, copy: true)
        var s = try await l.reader.subscriptions()
        equal(s.folders.map(\.feedIDs), [[f, g], [f]], "copy into a second folder")
        equal(s.feeds.count, 2, "All counts a shared feed only once")
        equal(s.folders.map { $0.feedIDs.count }, [2, 1], "each folder counts its own subscriptions")
        try await l.store.move(feed: g, from: a, to: a, before: f, copy: false)
        try await l.store.move(feed: f, from: b, to: nil, before: nil, copy: false)
        s = try await l.reader.subscriptions()
        equal(s.folders.map(\.feedIDs), [[g, f], []], "moving out of one folder keeps the other")
        try await l.store.move(feed: f, from: a, to: nil, before: nil, copy: false)
        s = try await l.reader.subscriptions()
        equal(s.folders.map(\.feedIDs), [[g], []], "reorder and move out")
        equal(s.looseFeedIDs, [f], "loose feed")
        equal(s.feeds.count, 2, "All includes unfiled subscriptions")
        try await l.store.unfollow([g])
        s = try await l.reader.subscriptions()
        equal(s.feeds.count, 1, "unfollowing reduces the total")
        equal(s.folders.map { $0.feedIDs.count }, [0, 0], "empty folders exclude unfollowed feeds")
        try await l.store.undoUnfollow([g])
        s = try await l.reader.subscriptions()
        equal(s.feeds.count, 2, "undo restores the total")
        equal(s.folders.map { $0.feedIDs.count }, [1, 0], "undo restores folder counts")

        _ = try await ingest(l, f, [item("漏洞 keep", guid: "1", at: now - day), item("drop", guid: "2", at: now - day)], at: now - 100 * day)
        let keep = try await l.searcher.search(SearchRequest(text: "漏洞")).entries[0].id
        try await l.store.setSaved(keep, true)
        try await l.store.unfollow([f], now: now - 2 * day)
        equal(try await ids(l, .all).count, 0, "unfollowed feed disappears")
        equal(try await ids(l, .readLater), [keep], "saved article remains")
        try await l.store.undoUnfollow([f])
        equal(try await ids(l, .all).count, 2, "undo unfollow")
        try await l.store.unfollow([f], now: now - 2 * day)
        try await l.store.maintain(now: now, autoRead: true)
        equal(try await l.store.inspect("SELECT count(*) FROM article"), 1, "cleanup keeps only the saved article")
        equal(try await l.searcher.search(SearchRequest(text: "漏洞")).entries.map(\.id), [keep], "saved article still searchable")
        equal(try await l.store.follow(url: "http://f.example/feed", title: "x", siteURL: nil, folderID: nil), .restored(f), "following again restores the feed")
        equal(try await l.store.fetchTargets(ids: [f], now: now).map(\.bodyHash), [nil], "restored feed is fetched in full")
        equal(try await ingest(l, f, [item("back", guid: "5", at: now - 40 * day)], at: now).inserted, 1, "restored feed gets its articles back")
        equal(try await l.reader.unreadCounts()[f] ?? 0, 0, "old articles are read after restoring")
        try await consistent(l, "cleanup")

        // Purged articles stay read if they reappear.
        _ = try await ingest(l, g, [item("ancient", guid: "z", at: now - 200 * day),
                                    item("recent old", guid: "w", at: now - 120 * day)], at: now - 100 * day)
        _ = try await ingest(l, g, [item("other", guid: "y", at: now)], at: now)
        try await l.store.execute("DELETE FROM meta WHERE key='maintained_at'")
        try await l.store.maintain(now: now, autoRead: true)
        equal(try await l.store.inspect("SELECT count(*) FROM article WHERE title='ancient'"), 0, "old read article is purged")
        equal(try await l.store.inspect("SELECT count(*) FROM article WHERE title='recent old'"), 1, "articles younger than 180 days are kept")
        equal(try await ingest(l, g, [item("ancient", guid: "z", at: now - 200 * day)], at: now).inserted, 0, "and does not come back")
        try await consistent(l, "purge")
        await l.close()
    }

    await section("OPML round trip") {
        let a = try open(), b = try open()
        let source = "<opml><body><outline text='S &amp; T'><outline text='甲' xmlUrl='https://a/f?x=1&amp;y=2'/><outline text='B' xmlUrl='https://b/f'/></outline><outline text='N'><outline text='甲' xmlUrl='https://a/f?x=1&amp;y=2'/></outline><outline text='C' xmlUrl='https://c/f'/></body></opml>"
        _ = try await a.store.importOPML(OPML.parse(Data(source.utf8)))
        let again = try await a.store.importOPML(OPML.parse(Data(source.utf8)))
        equal(again.existing, 3, "importing twice adds nothing")
        let first = OPML.export(try await a.reader.subscriptions())
        _ = try await b.store.importOPML(OPML.parse(Data(first.utf8)))
        equal(OPML.export(try await b.reader.subscriptions()), first, "export, import and export again are identical")
        await a.close(); await b.close()
    }

    await section("Search") {
        let l = try open(), f = try await follow(l, "f.example")
        let texts = ["0day漏洞分析", "发现 0day 与安全漏洞", "CVE-2024-1234 details", "CVE-2024-9999", "Modern C++ tips", "C is old", "Learn C# and .NET", "ＳＱＬ注入", "malware kernel", "漏 洞 分开写", "安全 \"漏洞\" 100%"]
        _ = try await ingest(l, f, texts.enumerated().map { item("t\($0.offset)", guid: "\($0.offset)", html: "<p>\(HTMLText.escape($0.element))</p>", at: now) }, at: now)
        func find(_ q: String) async throws -> [Int] {
            let ids = try await l.searcher.search(SearchRequest(text: q)).entries.map(\.id)
            return try await l.reader.rows(ids).values.map { Int($0.title.dropFirst())! }.sorted()
        }
        equal(try await find("漏洞"), [0, 1, 9, 10], "two characters")
        equal(try await find("漏"), [0, 1, 9, 10], "one character")
        equal(try await find("0day漏洞"), [0], "mixed term")
        equal(try await find("0day 漏洞"), [0, 1], "two terms")
        equal(try await find("CVE-2024-12"), [2], "prefix with hyphens")
        equal(try await find("c++"), [4], "C++")
        equal(try await find("C#"), [6], "C#")
        equal(try await find(".net"), [6], ".NET")
        equal(try await find("sql注入"), [7], "full-width text")
        equal(try await find("kern"), [8], "prefix")
        equal(try await find("\"安全漏洞\""), [1, 10], "phrase")
        for q in ["\"", "*", "AND", "(", "' OR 1=1 --", "%", "NEAR(", "title:"] { _ = try await find(q) }
        check(true, "special input does not fail")
        equal(try await l.searcher.search(SearchRequest(text: "漏洞", scope: .feed(999))).entries.count, 0, "scope")
        equal(try await l.searcher.search(SearchRequest(text: "漏洞", titleOnly: true)).entries.count, 0, "title only")
        await l.close()
    }

    await section("Moving the library") {
        let l = try open(), f = try await follow(l, "f.example"), root = l.root, other = try temporary()
        _ = try await ingest(l, f, [item("漏洞", guid: "1", at: now)], at: now)
        let target = LibraryLocation.root(for: other)
        do { try LibraryMigrator.check(root, current: root, needed: 0); check(false, "same place") } catch { equal(error as? LocationProblem, .same, "same place") }
        do { try LibraryMigrator.check(root.appending(path: "x"), current: root, needed: 0); check(false, "inside") } catch { equal(error as? LocationProblem, .insideCurrent, "inside the current library") }
        do { try LibraryMigrator.check(target, current: root, needed: 1 << 60); check(false, "space") } catch { if case .noSpace = error as? LocationProblem { check(true, "space") } else { check(false, "space \(error)") } }
        do { try LibraryMigrator.check(URL(filePath: "/System/MoleFeed Library"), current: root, needed: 0); check(false, "read-only") } catch { equal(error as? LocationProblem, .readOnly, "read-only") }
        try LibraryMigrator.check(target, current: root, needed: 1000)
        do { try await LibraryMigrator.copy(l, to: target, failAfterCopy: true); check(false, "failure") } catch { check(true, "failure") }
        equal(try FileManager.default.contentsOfDirectory(atPath: other.path), [], "a failed move leaves nothing behind")
        equal(try await ids(l, .all).count, 1, "and the original still works")
        try await LibraryMigrator.copy(l, to: target)
        do { _ = try Library(root: root); check(false, "lock") } catch { check(error is FileLock.InUse, "a library cannot be opened twice") }
        await l.close()
        let moved = try Library(root: target)
        equal(try await moved.searcher.search(SearchRequest(text: "漏洞")).entries.count, 1, "search works after moving")
        do { try await LibraryMigrator.copy(moved, to: root); check(false, "overwrite") } catch { check(true, "never overwrites another library") }
        await moved.close()

        // Use an absolute path for the preferences file to avoid writing to the user's preferences directory.
        let defaults = UserDefaults(suiteName: try temporary().appending(path: "preferences").path)!
        let loc = LibraryLocation(defaults: defaults, support: other, bundleID: "x")
        equal(loc.resolve(), .available(loc.defaultRoot), "default location")
        loc.save(target)
        if case .available(let u) = loc.resolve() { equal(u.path, target.path, "saved location") } else { check(false, "saved location") }
        let renamed = other.appending(path: "Renamed", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: target, to: renamed)
        if case .available(let u) = loc.resolve() { equal(u.lastPathComponent, "Renamed", "renamed folder is found") } else { check(false, "renamed folder is found") }
        try FileManager.default.removeItem(at: renamed)
        if case .missing = loc.resolve() { check(true, "missing location is reported") } else { check(false, "missing location is reported") }
        check(!FileManager.default.fileExists(atPath: loc.defaultRoot.path), "no empty library is created elsewhere")
    }

}

func benchmark(_ now: Timestamp) async {
    await section("Benchmark: 200,000 articles in 100 feeds") {
        let l = try Library(root: temporary().appending(path: Library.folderName))
        let folder = try await l.store.folder(named: "Big")
        for i in 0..<100 { _ = try await l.store.follow(url: "https://h\(i).example/feed", title: "Feed \(i)", siteURL: nil, folderID: i < 80 ? folder : nil) }
        try await l.store.execute("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<200000)
            INSERT INTO article(feed_id,identity_key,title,summary,fetched_at,last_seen,sort_date,is_read)
            SELECT 1+(i*7919)%100, 'g:'||i, '安全漏洞分析 article '||i, '摘要文字 summary text '||i, \(now), \(now), \(now)-i*97, i%5<>0 FROM n;
            """)
        try await l.store.execute("INSERT INTO article_fts(rowid,title,author,body) SELECT id, ' 安  全  漏  洞 article '||id, '', iif(id%50=0,'kernel exploit','plain body') FROM article")
        try await l.store.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        func time(_ name: String, limit: Double, _ body: () async throws -> Void) async throws {
            try await body()
            var best = Double.infinity
            for _ in 0..<3 { let s = Date(); try await body(); best = min(best, -s.timeIntervalSinceNow * 1000) }
            print(String(format: "    %6.1f ms  %@", best, name))
            check(best <= limit, "\(name) within \(limit) ms")
        }
        try await time("folder of 80 feeds, unread only", limit: 50) { _ = try await l.reader.snapshot(.folder(folder), ViewState()) }
        try await time("one feed, all", limit: 50) { _ = try await l.reader.snapshot(.feed(5), ViewState(unreadOnly: false)) }
        try await time("folder of 80 feeds, all 160,000", limit: 250) { _ = try await l.reader.snapshot(.folder(folder), ViewState(unreadOnly: false)) }
        try await time("unread counts", limit: 20) { _ = try await l.reader.unreadCounts() }
        let ids = try await l.reader.snapshot(.all, ViewState()).entries.prefix(100).map(\.id)
        try await time("100 rows", limit: 8) { _ = try await l.reader.rows(ids) }
        try await time("search, 4,000 hits", limit: 100) { _ = try await l.searcher.search(SearchRequest(text: "kernel")) }
        try await time("search, every article matches", limit: 400) { _ = try await l.searcher.search(SearchRequest(text: "漏洞")) }
        await l.close()
        try? FileManager.default.removeItem(at: l.root)
    }
}
