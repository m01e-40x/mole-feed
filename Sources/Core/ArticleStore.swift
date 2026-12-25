import CryptoKit
import Foundation

struct FetchMetadata: Sendable {
    var etag: String?
    var lastModified: String?
    var bodyHash: Data?
    var finalURL: String?
}

/// 唯一的数据库写入者。
actor Store {
    private let db: Connection

    init(path: String, backup: URL) throws {
        db = try Connection(path: path)
        try Schema.prepare(db, backupTo: backup)
    }

    /// 关闭后所有操作都会报错；重新打开需要新建 Library。
    func close() {
        try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
    }

    // MARK: 入库

    struct IngestResult: Sendable { var inserted = 0; var updated = 0 }

    /// 一次抓取的文章、缓存校验值和下次抓取时间在同一事务中写入，
    /// 不会出现“服务器说没有变化，但本地其实没存成功”的情况。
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
        // guid 变了但链接和标题都没变：视为同一篇，记下别名。
        // 发布时间明显不同的除外：有的源每天用同样的标题和链接发布新内容。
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
        // 没有日期或日期在未来时，按抓取时间排列，并保持源内的先后顺序。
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

    /// 文章被作者修改：更新内容，但不改变已读、收藏和排序位置。
    private func update(_ id: Int64, _ item: ParsedItem, _ link: String?, _ base: URL?, _ hash: Data) throws {
        var item = item
        if item.html.trimmed.isEmpty { item.html = try db.one("SELECT html FROM article_content WHERE article_id=?", id) { $0.text(0) } ?? "" }
        let d = derive(item, base)
        try db.run("UPDATE article SET url=?, title=?, author=?, summary=?, thumbs=?, base_url=?, content_hash=? WHERE id=?",
                   link, d.title, item.author, d.summary, d.thumbs, base?.absoluteString, hash, id)
        try db.run("INSERT OR REPLACE INTO article_content(article_id,html) VALUES(?,?)", id, item.html)
        try index(id, d.title, item.author, d.text)
    }

    /// contentless 索引不能只更新部分列，必须整行替换。
    private func index(_ id: Int64, _ title: String, _ author: String?, _ text: String) throws {
        try db.run("INSERT OR REPLACE INTO article_fts(rowid,title,author,body) VALUES(?,?,?,?)",
                   id, SearchText.index(title), SearchText.index(author ?? ""), SearchText.index(text))
    }

    /// 删除文章的唯一入口：先删索引，再留下标识，最后删除文章。
    private func deleteArticles(_ ids: [Int64], keepTombstones: Bool) throws {
        let json = jsonIDs(ids)
        try db.run("DELETE FROM article_fts WHERE rowid IN (SELECT value FROM json_each(?))", json)
        if keepTombstones {
            try db.run("INSERT OR IGNORE INTO deleted_article SELECT feed_id, identity_key FROM article WHERE id IN (SELECT value FROM json_each(?))", json)
            try db.run("INSERT OR IGNORE INTO deleted_article SELECT feed_id, key FROM article_alias WHERE article_id IN (SELECT value FROM json_each(?))", json)
        }
        try db.run("DELETE FROM article WHERE id IN (SELECT value FROM json_each(?))", json)
    }

    // MARK: 抓取状态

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
        // 每 8 天忽略一次校验值，防止有的服务器永远回答“没有变化”。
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
        // 因 410 停止的源恢复后继续自动刷新；源自己声明停更的（没有错误计数）保持不变。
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

    /// 本轮没有真正请求的源：不计错误，稍后再试。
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

    /// 用户改变刷新间隔后，让等待中的源立即按新间隔计算。
    func reschedule(interval: Timestamp) throws {
        try db.run("UPDATE feed SET next_fetch_at=min(next_fetch_at, last_success_at+?) WHERE error_count=0 AND last_success_at IS NOT NULL", interval)
    }

    // MARK: 阅读状态

    /// - Parameter history: 是否计入 “Recently read”。批量操作不计入。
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

    /// 返回实际被改动的文章，供撤销使用。
    func markAllRead(_ scope: Scope, upTo maxID: Int64, olderThan: Timestamp?, now: Timestamp = Date().timestamp) throws -> [Int64] {
        let (condition, args) = Queries.filter(scope, now: now)
        return try db.query("UPDATE article SET is_read=1 WHERE is_read=0 AND id<=? AND sort_date<? AND \(condition) RETURNING id",
                            args: [maxID, olderThan ?? Int64.max] + args) { $0.int(0) }
    }

    func setViewState(_ scope: Scope, _ v: ViewState) throws {
        try db.run("INSERT OR REPLACE INTO view_state(scope_key,layout,oldest_first,unread_only) VALUES(?,?,?,?)",
                   scope.key, v.layout.rawValue, v.oldestFirst, v.unreadOnly)
    }

    // MARK: 每日清理

    func maintain(now: Timestamp, autoRead: Bool) throws {
        let last = try db.int("SELECT value FROM meta WHERE key='maintained_at'")
        guard now - last > 20 * 3600 else { return }
        try db.transaction {
            if autoRead { try db.run("UPDATE article SET is_read=1 WHERE is_read=0 AND fetched_at<?", now - Tuning.autoReadDays * Tuning.day) }
            // 只清理已不在源当前内容中的文章；以最近一次完整解析为准。
            let old = try db.query("""
                SELECT a.id FROM article a JOIN feed f ON f.id=a.feed_id
                WHERE a.is_read=1 AND a.saved_at IS NULL AND a.sort_date<? AND a.last_seen<? AND a.last_seen<f.last_parsed_at
                """, now - Tuning.purgeDays * Tuning.day, now - 7 * Tuning.day) { $0.int(0) }
            try deleteArticles(old, keepTombstones: true)
            // 取消关注超过一天的源：没有收藏文章就彻底删除，否则只保留收藏。
            for id in try db.query("SELECT id FROM feed WHERE unfollowed_at<?", now - Tuning.day, map: { $0.int(0) }) {
                try deleteArticles(try db.query("SELECT id FROM article WHERE feed_id=? AND saved_at IS NULL", id) { $0.int(0) }, keepTombstones: false)
                if try db.int("SELECT count(*) FROM article WHERE feed_id=?", id) == 0 { try db.run("DELETE FROM feed WHERE id=?", id) } else {
                    // 以后重新关注时按首次抓取处理。
                    try db.run("UPDATE feed SET etag=NULL, last_modified=NULL, validators_at=NULL, body_hash=NULL, last_parsed_at=NULL WHERE id=?", id)
                }
            }
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('maintained_at',?)", now)
        }
        try db.exec("PRAGMA optimize")
    }

    // MARK: 订阅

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

    /// 只新增，不改动已有的源。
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

    /// 更换地址；保留文章和已读状态。地址已被其他源使用时返回 false。
    @discardableResult
    func changeURL(_ id: Int64, _ url: String) throws -> Bool {
        if let (other, _) = try existingFeed(url), other != id { return false }
        try db.run("""
            UPDATE feed SET url=?, etag=NULL, last_modified=NULL, validators_at=NULL, body_hash=NULL, pending_redirect=NULL,
              next_fetch_at=0, last_attempt_at=NULL, error_count=0, first_error_at=NULL, last_error=NULL, stopped=0 WHERE id=?
            """, url, id)
        return true
    }

    /// 服务器永久迁移后更新地址；校验值仍然有效。新地址已订阅时保持不变。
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

    /// 重名时返回 false。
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

    /// 拖动：把源放到目标文件夹（nil 为不归类）的指定位置。`copy` 时保留原来的归属。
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

    /// 生成一份完整且一致的数据库副本。
    func copy(to path: String) throws { try db.run("VACUUM INTO ?", path) }

    /// 仅供测试检查内部一致性。
    func inspect(_ sql: String) throws -> Int64 { try db.int(sql) }
    func execute(_ sql: String) throws { try db.exec(sql) }
}
