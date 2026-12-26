import CryptoKit
import Foundation

struct FetchMetadata: Sendable {
    var etag: String?
    var lastModified: String?
    var bodyHash: Data?
    var finalURL: String?
}

/// The sole database writer.
actor Store {
    private let db: Connection

    init(path: String, backup: URL) throws {
        db = try Connection(path: path)
        try Schema.prepare(db, backupTo: backup)
        try db.exec("""
            CREATE TABLE IF NOT EXISTS wechat_collection(
                feed_id INTEGER PRIMARY KEY REFERENCES feed(id) ON DELETE CASCADE,
                account TEXT NOT NULL, album TEXT NOT NULL)
            """)
    }

    /// All operations fail after closing. Create a new Library to reopen the database.
    func close() {
        try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
    }

    // MARK: Ingestion

    struct IngestResult: Sendable { var inserted = 0; var updated = 0 }

    /// Commit articles, cache validators, and the next fetch time in one transaction.
    /// This prevents a “not modified” response from hiding a failed local write.
    func ingest(feedID: Int64, feed parsed: ParsedFeed, meta: FetchMetadata, now: Timestamp, nextFetch: Timestamp) throws -> IngestResult {
        struct Known { var title: String; var site: String?; var url: String; var first: Bool }
        guard let known = try db.one("SELECT title, site_url, url, last_parsed_at IS NULL, unfollowed_at FROM feed WHERE id=?", feedID,
                                     map: { r in r.isNull(4) ? Known(title: r.text(0), site: r.optText(1), url: r.text(2), first: r.bool(3)) : nil }) ?? nil
        else { return IngestResult() }
        let feedBase = URL(string: meta.finalURL ?? known.url)
        let site = parsed.siteURL.flatMap { URL(string: $0, relativeTo: feedBase)?.absoluteString } ?? known.site
        let siteBase = site.flatMap { URL(string: $0) } ?? feedBase

        struct Prepared { var item: ParsedItem; var link: String?; var base: URL?; var hash: Data }
        let prepared = parsed.items.map { item -> Prepared in
            let base = item.baseURL.flatMap { URL(string: $0, relativeTo: siteBase) } ?? siteBase
            let link = item.link.flatMap { resolve($0, base) }
            return Prepared(item: item, link: link, base: item.baseURL != nil ? base : link.flatMap { URL(string: $0) } ?? base,
                            hash: Identity.sha("\(item.title)\u{1}\(item.author ?? "")\u{1}\(link ?? "")\u{1}\(item.html)"))
        }
        let keys = Identity.keys(parsed.items, links: prepared.map(\.link), siteURL: site)

        return try db.transaction {
            if let album = parsed.weChatAlbum {
                let account = try WeReadAccount(key: known.url)
                try db.run("INSERT OR REPLACE INTO wechat_collection(feed_id,account,album) VALUES(?,?,?)",
                           feedID, account.bookID, album)
            }
            var result = IngestResult(), seen: Set<String> = []
            for (i, p) in prepared.enumerated() {
                let key = keys[i]
                guard seen.insert(key.identity).inserted else { continue }
                if let existing = try find(feedID, key, p.item, p.hash) {
                    try db.run("UPDATE article SET last_seen=? WHERE id=?", now, existing.id)
                    if existing.hash != p.hash {
                        try update(existing.id, p.item, p.link, p.base, p.hash)
                        result.updated += 1
                    }
                    continue
                }
                if try db.int("SELECT count(*) FROM deleted_article WHERE feed_id=? AND key IN (?,?)", feedID, key.identity,
                              key.alternate.flatMap { $0.hasPrefix("h:") ? $0 : nil }) > 0 { continue }
                try insert(feedID, p.item, key, p.link, p.base, p.hash, order: i, now: now, initial: known.first)
                result.inserted += 1
            }
            if let alias = parsed.weChatCoverAlias, let primary = keys.first?.identity {
                try db.run("""
                    INSERT OR IGNORE INTO article_alias(feed_id,key,article_id)
                    SELECT feed_id,?,id FROM article WHERE feed_id=? AND identity_key=?
                    """, "g:" + alias, feedID, primary)
            }
            let title = parsed.title.nonEmpty ?? known.title
            try db.run("""
                UPDATE feed SET title=?, site_url=?, image_url=coalesce(?, image_url), etag=?, last_modified=?,
                  validators_at=CASE WHEN ? THEN ? ELSE NULL END, body_hash=?,
                  last_attempt_at=?, last_success_at=?, last_parsed_at=?, next_fetch_at=?,
                  error_count=0, first_error_at=NULL, last_error=?, stopped=? WHERE id=?
                """, title, site, parsed.imageURL.flatMap { resolve($0, siteBase) }, meta.etag, meta.lastModified,
                meta.etag != nil || meta.lastModified != nil, now, meta.bodyHash, now, now, now, nextFetch,
                parsed.note, parsed.expired, feedID)
            return result
        }
    }

    private func resolve(_ s: String, _ base: URL?) -> String? {
        guard let u = URL(string: s.trimmed, relativeTo: base)?.absoluteURL, ["http", "https"].contains(u.scheme?.lowercased()) else { return nil }
        return u.absoluteString
    }

    private func find(_ feedID: Int64, _ key: Identity.Key, _ item: ParsedItem, _ hash: Data) throws -> (id: Int64, hash: Data?)? {
        func map(_ r: Row) -> (id: Int64, hash: Data?) { (r.int(0), r.optData(1)) }
        if let a = try db.one("SELECT id, content_hash FROM article WHERE feed_id=? AND identity_key=?", feedID, key.identity, map: map) { return a }
        if let a = try db.one("SELECT a.id, a.content_hash FROM article_alias x JOIN article a ON a.id=x.article_id WHERE x.feed_id=? AND x.key=?",
                              feedID, key.identity, map: map) { return a }
        // If only the GUID changed and the link and title still match, record the new GUID as an alias.
        // Exclude widely separated publication dates because some feeds reuse the same title and link daily.
        var same: (id: Int64, hash: Data?)?
        if let link = key.link {
            same = try db.one("""
                SELECT id, content_hash FROM article WHERE feed_id=? AND link_key=? AND title=?
                  AND (content_hash=? OR published_at IS NULL OR ? IS NULL OR abs(published_at-?)<3600)
                """, feedID, link, displayTitle(item.title, ""), hash, item.published, item.published, map: map)
        }
        if same == nil, let other = key.alternate {
            same = try db.one("SELECT id, content_hash FROM article WHERE feed_id=? AND identity_key=? AND title=?",
                              feedID, other, displayTitle(item.title, ""), map: map)
        }
        if let a = same {
            try db.run("INSERT OR IGNORE INTO article_alias(feed_id,key,article_id) VALUES(?,?,?)", feedID, key.identity, a.id)
            return a
        }
        return nil
    }

    private func displayTitle(_ title: String, _ text: String) -> String {
        title.nonEmpty ?? String(text.prefix(80)).nonEmpty ?? "Untitled"
    }

    private struct Derived { var title: String; var summary: String; var thumbs: String; var text: String }

    private func derive(_ item: ParsedItem, _ base: URL?) -> Derived {
        let e = HTMLText.extract(item.html)
        var thumbs: [String] = []
        for raw in item.images + e.images where HTMLText.isContentImage(raw) {
            if let u = resolve(raw, base), !thumbs.contains(u) { thumbs.append(u) }
            if thumbs.count == 3 { break }
        }
        return Derived(title: displayTitle(item.title, e.text), summary: HTMLText.summary(e.text), thumbs: thumbs.joined(separator: "\n"), text: e.text)
    }

    private func insert(_ feedID: Int64, _ item: ParsedItem, _ key: Identity.Key, _ link: String?, _ base: URL?, _ hash: Data,
                        order: Int, now: Timestamp, initial: Bool) throws {
        let d = derive(item, base)
        // Sort missing or future dates by fetch time, preserving the order within the feed.
        let date = item.published.flatMap { $0 > now + 600 ? nil : min($0, now) } ?? now - Timestamp(order)
        let read = initial && date < now - Tuning.initialUnreadDays * Tuning.day
        try db.run("""
            INSERT INTO article(feed_id,identity_key,link_key,url,title,author,summary,thumbs,base_url,published_at,fetched_at,last_seen,
              sort_date,is_initial,is_read,content_hash) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, feedID, key.identity, key.link, link, d.title, item.author, d.summary, d.thumbs, base?.absoluteString,
            item.published, now, now, date, initial, read, hash)
        let id = db.lastInsertID
        try db.run("INSERT INTO article_content(article_id,html) VALUES(?,?)", id, item.html)
        try index(id, d.title, item.author, d.text)
    }

    /// Apply author edits without changing read status, saved status, or sort order.
    private func update(_ id: Int64, _ item: ParsedItem, _ link: String?, _ base: URL?, _ hash: Data) throws {
        var item = item
        if item.html.trimmed.isEmpty { item.html = try db.one("SELECT html FROM article_content WHERE article_id=?", id) { $0.text(0) } ?? "" }
        let d = derive(item, base)
        try db.run("UPDATE article SET url=?, title=?, author=?, summary=?, thumbs=?, base_url=?, content_hash=? WHERE id=?",
                   link, d.title, item.author, d.summary, d.thumbs, base?.absoluteString, hash, id)
        try db.run("INSERT OR REPLACE INTO article_content(article_id,html) VALUES(?,?)", id, item.html)
        try index(id, d.title, item.author, d.text)
    }

    /// A contentless index requires replacing the entire row even when only some columns change.
    private func index(_ id: Int64, _ title: String, _ author: String?, _ text: String) throws {
        try db.run("INSERT OR REPLACE INTO article_fts(rowid,title,author,body) VALUES(?,?,?,?)",
                   id, SearchText.index(title), SearchText.index(author ?? ""), SearchText.index(text))
    }

    /// All deletions go through here. Remove the index entry, retain the identifiers, then delete the article.
    private func deleteArticles(_ ids: [Int64], keepTombstones: Bool) throws {
        let json = jsonIDs(ids)
        try db.run("DELETE FROM article_fts WHERE rowid IN (SELECT value FROM json_each(?))", json)
        if keepTombstones {
            try db.run("INSERT OR IGNORE INTO deleted_article SELECT feed_id, identity_key FROM article WHERE id IN (SELECT value FROM json_each(?))", json)
            try db.run("INSERT OR IGNORE INTO deleted_article SELECT feed_id, key FROM article_alias WHERE article_id IN (SELECT value FROM json_each(?))", json)
        }
        try db.run("DELETE FROM article WHERE id IN (SELECT value FROM json_each(?))", json)
    }

    // MARK: Fetch status

    func collectionAlias(_ feedID: Int64, cover: String?) throws -> String? {
        guard let cover else { return nil }
        return try db.one("""
            SELECT substr(x.key,3) FROM article_alias x JOIN article a ON a.id=x.article_id
            WHERE a.feed_id=? AND a.identity_key=? AND x.key LIKE 'g://mp.weixin.qq.com/s?%'
            """, feedID, "g:" + cover) { $0.text(0) }
    }

    func collection(for feedID: Int64, account: WeReadAccount) throws -> WeChatCollection? {
        let id = try db.one("SELECT album FROM wechat_collection WHERE feed_id=? AND account=?",
                            feedID, account.bookID) { $0.text(0) }
        return id.flatMap { WeChatCollection(account: account, id: $0) }
    }

    /// Recent articles keyed by identity, with their stored URLs so history refreshes can reuse links.
    func recentWeChatArticles(_ feedID: Int64) throws -> [String: String] {
        let rows = try db.query("SELECT identity_key, url FROM article WHERE feed_id=? ORDER BY id DESC LIMIT 100", feedID) { ($0.text(0), $0.optText(1)) }
        var out = [String: String]()
        for (key, url) in rows where key.hasPrefix("g:") { out[String(key.dropFirst(2))] = url ?? "" }
        return out
    }

    struct FetchTarget: Sendable {
        var id: Int64
        var url: String
        var etag: String?
        var lastModified: String?
        var bodyHash: Data?
        var errorCount: Int
        var pendingRedirect: String?
        var lastAttempt: Timestamp?
    }

    func fetchTargets(due now: Timestamp) throws -> [FetchTarget] {
        try targets("next_fetch_at<=? AND stopped=0", [now], now)
    }

    func fetchTargets(ids: [Int64], now: Timestamp) throws -> [FetchTarget] {
        try targets("id IN (SELECT value FROM json_each(?))", [jsonIDs(ids)], now)
    }

    private func targets(_ condition: String, _ args: [SQLBindable?], _ now: Timestamp) throws -> [FetchTarget] {
        // Skip validators every eight days in case a server always returns “not modified”.
        let fresh = now - 8 * Tuning.day
        return try db.query("""
            SELECT id, url, iif(validators_at>?,etag,NULL), iif(validators_at>?,last_modified,NULL),
              iif(validators_at>? OR etag IS NULL AND last_modified IS NULL,body_hash,NULL), error_count, pending_redirect, last_attempt_at
            FROM feed WHERE unfollowed_at IS NULL AND \(condition) ORDER BY next_fetch_at
            """, args: [fresh, fresh, fresh] + args) {
            FetchTarget(id: $0.int(0), url: $0.text(1), etag: $0.optText(2), lastModified: $0.optText(3), bodyHash: $0.optData(4),
                        errorCount: Int($0.int(5)), pendingRedirect: $0.optText(6), lastAttempt: $0.optInt(7))
        }
    }

    func markUnchanged(_ id: Int64, now: Timestamp, nextFetch: Timestamp) throws {
        // Resume automatic refresh for recovered HTTP 410 feeds. Leave self-declared inactive feeds (no errors) alone.
        try db.run("""
            UPDATE feed SET last_attempt_at=?, last_success_at=?, next_fetch_at=?, stopped=iif(error_count>0,0,stopped),
              error_count=0, first_error_at=NULL, last_error=NULL WHERE id=?
            """, now, now, nextFetch, id)
    }

    func markFailed(_ id: Int64, message: String, now: Timestamp, nextFetch: Timestamp, stop: Bool) throws {
        try db.run("""
            UPDATE feed SET last_attempt_at=?, next_fetch_at=?, error_count=error_count+1, first_error_at=coalesce(first_error_at,?),
              last_error=?, stopped=max(stopped,?) WHERE id=?
            """, now, nextFetch, now, message, stop, id)
    }

    /// Retry feeds that received no request this round without counting a failure.
    func postpone(_ ids: [Int64], until: Timestamp) throws {
        try db.run("UPDATE feed SET next_fetch_at=? WHERE id IN (SELECT value FROM json_each(?))", until, jsonIDs(ids))
    }

    func setPendingRedirect(_ id: Int64, _ url: String?) throws { try db.run("UPDATE feed SET pending_redirect=? WHERE id=?", url, id) }

    func pauseHost(_ host: String, until: Timestamp) throws { try db.run("INSERT OR REPLACE INTO host_pause(host,until) VALUES(?,?)", host, until) }

    func hostPauses(now: Timestamp) throws -> [String: Timestamp] {
        try db.run("DELETE FROM host_pause WHERE until<=?", now)
        return Dictionary(uniqueKeysWithValues: try db.query("SELECT host, until FROM host_pause") { ($0.text(0), $0.int(1)) })
    }

    func setIcon(_ id: Int64, _ url: String?) throws { try db.run("UPDATE feed SET icon_url=? WHERE id=?", url, id) }

    /// Recalculate pending refresh times as soon as the user changes the interval.
    func reschedule(interval: Timestamp) throws {
        try db.run("UPDATE feed SET next_fetch_at=min(next_fetch_at, last_success_at+?) WHERE error_count=0 AND last_success_at IS NOT NULL", interval)
    }

    // MARK: Reading status

    /// - Parameter history: Whether to include this in “Recently read”. Bulk actions are excluded.
    func setRead(_ ids: [Int64], _ read: Bool, history: Bool, now: Timestamp = Date().timestamp) throws {
        let json = jsonIDs(ids)
        if read {
            try db.run("UPDATE article SET is_read=1, history_at=CASE WHEN ? THEN ? ELSE history_at END WHERE id IN (SELECT value FROM json_each(?))", history, now, json)
        } else {
            try db.run("UPDATE article SET is_read=0, history_at=NULL WHERE id IN (SELECT value FROM json_each(?))", json)
        }
    }

    func setSaved(_ id: Int64, _ saved: Bool, now: Timestamp = Date().timestamp) throws {
        try db.run("UPDATE article SET saved_at=? WHERE id=?", saved ? now : nil, id)
    }

    /// Return the articles that actually changed so the action can be undone.
    func markAllRead(_ scope: Scope, upTo maxID: Int64, olderThan: Timestamp?, now: Timestamp = Date().timestamp) throws -> [Int64] {
        let (condition, args) = Queries.filter(scope, now: now)
        return try db.query("UPDATE article SET is_read=1 WHERE is_read=0 AND id<=? AND sort_date<? AND \(condition) RETURNING id",
                            args: [maxID, olderThan ?? Int64.max] + args) { $0.int(0) }
    }

    func setViewState(_ scope: Scope, _ v: ViewState) throws {
        try db.run("INSERT OR REPLACE INTO view_state(scope_key,layout,oldest_first,unread_only) VALUES(?,?,?,?)",
                   scope.key, v.layout.rawValue, v.oldestFirst, v.unreadOnly)
    }

    // MARK: Daily cleanup

    func maintain(now: Timestamp, autoRead: Bool) throws {
        let last = try db.int("SELECT value FROM meta WHERE key='maintained_at'")
        guard now - last > 20 * 3600 else { return }
        try db.transaction {
            if autoRead { try db.run("UPDATE article SET is_read=1 WHERE is_read=0 AND fetched_at<?", now - Tuning.autoReadDays * Tuning.day) }
            // Only clean up articles absent from the most recent complete parse of the feed.
            let old = try db.query("""
                SELECT a.id FROM article a JOIN feed f ON f.id=a.feed_id
                WHERE a.is_read=1 AND a.saved_at IS NULL AND a.sort_date<? AND a.last_seen<? AND a.last_seen<f.last_parsed_at
                """, now - Tuning.purgeDays * Tuning.day, now - 7 * Tuning.day) { $0.int(0) }
            try deleteArticles(old, keepTombstones: true)
            // A day after unfollowing, keep only saved articles and delete the feed if none remain.
            for id in try db.query("SELECT id FROM feed WHERE unfollowed_at<?", now - Tuning.day, map: { $0.int(0) }) {
                try deleteArticles(try db.query("SELECT id FROM article WHERE feed_id=? AND saved_at IS NULL", id) { $0.int(0) }, keepTombstones: false)
                if try db.int("SELECT count(*) FROM article WHERE feed_id=?", id) == 0 { try db.run("DELETE FROM feed WHERE id=?", id) } else {
                    // Treat a later subscription as a first fetch.
                    try db.run("UPDATE feed SET etag=NULL, last_modified=NULL, validators_at=NULL, body_hash=NULL, last_parsed_at=NULL WHERE id=?", id)
                }
            }
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('maintained_at',?)", now)
        }
        try db.exec("PRAGMA optimize")
    }

    // MARK: Subscriptions

    enum FollowResult: Sendable, Equatable { case added(Int64), restored(Int64), existing(Int64)
        var id: Int64 { switch self { case .added(let i), .restored(let i), .existing(let i): i } }
    }

    func follow(url: String, title: String, siteURL: String?, folderID: Int64?, now: Timestamp = Date().timestamp) throws -> FollowResult {
        try db.transaction { try add(url: url, title: title, custom: nil, siteURL: siteURL, folders: folderID.map { [$0] } ?? [], now: now) }
    }

    private func existingFeed(_ url: String) throws -> (Int64, Bool)? {
        let key = FeedURL.key(url)
        return try db.query("SELECT id, url, unfollowed_at IS NOT NULL FROM feed") { ($0.int(0), $0.text(1), $0.bool(2)) }
            .first { FeedURL.key($0.1) == key }.map { ($0.0, $0.2) }
    }

    private func add(url: String, title: String, custom: String?, siteURL: String?, folders: [Int64], now: Timestamp) throws -> FollowResult {
        if let (id, unfollowed) = try existingFeed(url) {
            guard unfollowed else { return .existing(id) }
            try db.run("UPDATE feed SET unfollowed_at=NULL, next_fetch_at=0, last_attempt_at=NULL, stopped=0 WHERE id=?", id)
            if !folders.isEmpty { try setFolders(id, folders) }
            return .restored(id)
        }
        try db.run("INSERT INTO feed(url,site_url,title,custom_title,position,added_at) VALUES(?,?,?,?,(SELECT coalesce(max(position),0)+1 FROM feed),?)",
                   url, siteURL, title, custom, now)
        let id = db.lastInsertID
        try setFolders(id, folders)
        return .added(id)
    }

    struct ImportResult: Sendable { var added: [Int64] = []; var existing = 0 }

    /// Add new feeds only. Leave existing feeds unchanged.
    func importOPML(_ opml: OPMLResult, now: Timestamp = Date().timestamp) throws -> ImportResult {
        try db.transaction {
            var out = ImportResult(), folderIDs: [String: Int64] = [:]
            for name in opml.folderNames { folderIDs[name] = try folder(named: name) }
            for f in opml.feeds {
                let r = try add(url: f.url, title: f.title, custom: f.title, siteURL: f.siteURL, folders: f.folders.compactMap { folderIDs[$0] }, now: now)
                if case .existing = r { out.existing += 1 } else { out.added.append(r.id) }
            }
            return out
        }
    }

    func unfollow(_ ids: [Int64], now: Timestamp = Date().timestamp) throws {
        try db.run("UPDATE feed SET unfollowed_at=? WHERE id IN (SELECT value FROM json_each(?))", now, jsonIDs(ids))
    }

    func undoUnfollow(_ ids: [Int64]) throws {
        try db.run("UPDATE feed SET unfollowed_at=NULL WHERE id IN (SELECT value FROM json_each(?))", jsonIDs(ids))
    }

    func rename(feed id: Int64, _ name: String?) throws { try db.run("UPDATE feed SET custom_title=? WHERE id=?", name?.trimmed.nonEmpty, id) }

    /// Change the URL while preserving articles and read status. Return false if another feed uses that URL.
    @discardableResult
    func changeURL(_ id: Int64, _ url: String) throws -> Bool {
        if let (other, _) = try existingFeed(url), other != id { return false }
        try db.run("""
            UPDATE feed SET url=?, etag=NULL, last_modified=NULL, validators_at=NULL, body_hash=NULL, pending_redirect=NULL,
              next_fetch_at=0, last_attempt_at=NULL, error_count=0, first_error_at=NULL, last_error=NULL, stopped=0 WHERE id=?
            """, url, id)
        return true
    }

    /// Keep validators after a permanent redirect. Update the URL only if the destination isn't already followed.
    func replaceURL(_ id: Int64, _ url: String) throws {
        if let (other, _) = try existingFeed(url), other != id { return }
        try db.run("UPDATE feed SET url=?, pending_redirect=NULL WHERE id=?", url, id)
    }

    func setFavorite(_ scope: Scope, _ on: Bool) throws {
        switch scope {
        case .feed(let id): try db.run("UPDATE feed SET is_favorite=? WHERE id=?", on, id)
        case .folder(let id): try db.run("UPDATE folder SET is_favorite=? WHERE id=?", on, id)
        default: break
        }
    }

    @discardableResult
    func folder(named name: String) throws -> Int64 {
        if let id = try db.one("SELECT id FROM folder WHERE name=?", name, map: { $0.int(0) }) { return id }
        try db.run("INSERT INTO folder(name,position) VALUES(?,(SELECT coalesce(max(position),0)+1 FROM folder))", name)
        return db.lastInsertID
    }

    /// Return false if the name is already taken.
    func rename(folder id: Int64, _ name: String) throws -> Bool {
        if try db.int("SELECT count(*) FROM folder WHERE name=? AND id<>?", name, id) > 0 { return false }
        try db.run("UPDATE folder SET name=? WHERE id=?", name, id)
        return true
    }

    func deleteFolder(_ id: Int64) throws { try db.run("DELETE FROM folder WHERE id=?", id) }
    func setExpanded(_ id: Int64, _ on: Bool) throws { try db.run("UPDATE folder SET is_expanded=? WHERE id=?", on, id) }

    func setFolders(_ feedID: Int64, _ folderIDs: [Int64]) throws {
        try db.run("DELETE FROM feed_folder WHERE feed_id=? AND folder_id NOT IN (SELECT value FROM json_each(?))", feedID, jsonIDs(folderIDs))
        for f in folderIDs {
            try db.run("INSERT OR IGNORE INTO feed_folder(folder_id,feed_id,position) VALUES(?,?,(SELECT coalesce(max(position),0)+1 FROM feed_folder WHERE folder_id=?))", f, feedID, f)
        }
    }

    /// Drop a feed at the specified position in a folder (nil for unfiled). With `copy`, retain its original membership.
    func move(feed id: Int64, from: Int64?, to: Int64?, before: Int64?, copy: Bool) throws {
        try db.transaction {
            if let from, !copy, from != to { try db.run("DELETE FROM feed_folder WHERE folder_id=? AND feed_id=?", from, id) }
            if let to {
                try db.run("INSERT OR IGNORE INTO feed_folder(folder_id,feed_id,position) VALUES(?,?,0)", to, id)
                var order = try db.query("SELECT feed_id FROM feed_folder WHERE folder_id=? AND feed_id<>? ORDER BY position", to, id) { $0.int(0) }
                order.insert(id, at: before.flatMap { order.firstIndex(of: $0) } ?? order.count)
                for (i, f) in order.enumerated() { try db.run("UPDATE feed_folder SET position=? WHERE folder_id=? AND feed_id=?", i, to, f) }
            } else {
                var order = try db.query("SELECT id FROM feed WHERE id<>? ORDER BY position", id) { $0.int(0) }
                order.insert(id, at: before.flatMap { order.firstIndex(of: $0) } ?? order.count)
                for (i, f) in order.enumerated() { try db.run("UPDATE feed SET position=? WHERE id=?", i, f) }
            }
        }
    }

    func move(folder id: Int64, before: Int64?) throws {
        try db.transaction {
            var order = try db.query("SELECT id FROM folder WHERE id<>? ORDER BY position", id) { $0.int(0) }
            order.insert(id, at: before.flatMap { order.firstIndex(of: $0) } ?? order.count)
            for (i, f) in order.enumerated() { try db.run("UPDATE folder SET position=? WHERE id=?", i, f) }
        }
    }

    /// Create a complete, consistent copy of the database.
    func copy(to path: String) throws { try db.run("VACUUM INTO ?", path) }

    /// Check internal consistency in tests only.
    func inspect(_ sql: String) throws -> Int64 { try db.int(sql) }
    func execute(_ sql: String) throws { try db.exec(sql) }
}
