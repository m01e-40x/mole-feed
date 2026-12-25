import Foundation

// Usage: molefeed-cli <library-directory> import <file.opml> | refresh | stats | search <term>
let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: molefeed-cli <library> import <opml> | refresh | stats | search <text>"); exit(2) }
do {
    let library = try Library(root: URL(filePath: args[1], directoryHint: .isDirectory))
    func refresh() async throws {
        let c = RefreshCoordinator(store: library.store, interval: 1800) { p in FileHandle.standardError.write(Data("\r\(p.done)/\(p.total)  ".utf8)) }
        let start = Date(), s = await c.refreshDue()
        print("\nnew articles: \(s.inserted), ok: \(s.succeeded), failed: \(s.failed.count), offline: \(s.offline), \(String(format: "%.1f", -start.timeIntervalSinceNow))s")
        let subs = try await library.reader.subscriptions()
        for (id, why) in s.failed { print("  ✗ \(subs.feeds[id]?.name ?? "?"): \(why)") }
    }
    switch args[2] {
    case "import":
        let opml = try OPML.parse(Data(contentsOf: URL(filePath: args[3])))
        let r = try await library.store.importOPML(opml)
        print("feeds: \(opml.feeds.count), folders: \(opml.folderNames.count), invalid: \(opml.invalid.count), added: \(r.added.count), existing: \(r.existing)")
        try await refresh()
    case "refresh": try await refresh()
    case "search":
        let start = Date(), r = try await library.searcher.search(SearchRequest(text: args[3]))
        print("\(r.entries.count) results in \(Int(-start.timeIntervalSinceNow * 1000)) ms")
        let rows = try await library.reader.rows(r.entries.prefix(10).map(\.id))
        for e in r.entries.prefix(10) { print("  \(rows[e.id]?.title ?? "")") }
    default:
        let subs = try await library.reader.subscriptions(), unread = try await library.reader.unreadCounts()
        print("feeds: \(subs.feeds.count), folders: \(subs.folders.count), articles: \(try await library.store.inspect("SELECT count(*) FROM article")), unread: \(unread.values.reduce(0, +))")
    }
    await library.close()
} catch { print("error: \(error.localizedDescription)"); exit(1) }
