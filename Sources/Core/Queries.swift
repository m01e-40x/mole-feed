import Foundation

/// 只读查询。
enum Queries {
    static let active = "feed_id IN (SELECT id FROM feed WHERE unfollowed_at IS NULL)"

    static func filter(_ scope: Scope, now: Timestamp) -> (String, [SQLBindable?]) {
        switch scope {
        case .all: (active, [])
        case .feed(let id): ("feed_id=?", [id])
        case .folder(let id): ("feed_id IN (SELECT x.feed_id FROM feed_folder x JOIN feed f ON f.id=x.feed_id WHERE x.folder_id=? AND f.unfollowed_at IS NULL)", [id])
        // 近 24 小时发布的，加上刚刚才抓到的近期文章（部分公众号源会延迟提供）。
        case .today: ("(sort_date>=? OR (fetched_at>=? AND sort_date>=? AND is_initial=0)) AND \(active)",
                      [now - Tuning.day, now - Tuning.day, now - 7 * Tuning.day])
        case .readLater: ("saved_at IS NOT NULL", [])
        case .recentlyRead: ("history_at>=?", [now - Tuning.recentlyReadDays * Tuning.day])
        }
    }

    static func rows(_ db: Connection, _ ids: [Int64]) throws -> [Int64: ArticleRow] {
        let list = try db.query("""
            SELECT id, feed_id, url, title, author, summary, thumbs, sort_date, is_read, saved_at IS NOT NULL
            FROM article WHERE id IN (SELECT value FROM json_each(?))
            """, jsonIDs(ids)) { r in
            ArticleRow(id: r.int(0), feedID: r.int(1), url: r.optText(2), title: r.text(3), author: r.optText(4), summary: r.text(5),
                       thumbs: r.text(6).split(separator: "\n").map(String.init), date: r.int(7), isRead: r.bool(8), isSaved: r.bool(9))
        }
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }
}

struct SearchRequest: Equatable, Sendable {
    var text = ""
    var scope = Scope.all
    var titleOnly = false
    var since: Timestamp?
}

struct SearchResult: Sendable {
    var entries: [ListEntry] = []
    var terms: [String] = []
    var truncated = false
}

/// 在后台线程执行查询的只读连接。
actor Reader {
    private let db: Connection

    init(path: String) throws { db = try Connection(path: path, queryOnly: true) }

    func close() { db.close() }

    /// - Parameter keep: 本次浏览中刚读过的文章；“只看未读”时仍留在原位。
    func snapshot(_ scope: Scope, _ view: ViewState, keep: Set<Int64> = [], now: Timestamp = Date().timestamp) throws -> Snapshot {
        let maxID = try db.int("SELECT coalesce(max(id),0) FROM article")
        let map: (Row) -> ListEntry = { ListEntry(id: $0.int(0), date: $0.int(1)) }
        let (condition, args) = Queries.filter(scope, now: now)
        if scope.isChronicle {
            let column = scope == .readLater ? "saved_at" : "history_at"
            return Snapshot(entries: try db.query("SELECT id, \(column) FROM article WHERE \(condition) ORDER BY \(column) DESC, id DESC", args: args, map: map), maxID: maxID)
        }
        let unread = view.unreadOnly ? "is_read=0 AND " : ""
        var entries = try db.query("SELECT id, sort_date FROM article WHERE \(unread)\(condition) ORDER BY sort_date DESC, id DESC", args: args, map: map)
        if view.unreadOnly, !keep.isEmpty {
            entries += try db.query("SELECT id, sort_date FROM article WHERE is_read=1 AND id IN (SELECT value FROM json_each(?)) AND \(condition)",
                                    args: [jsonIDs(keep)] + args, map: map)
            entries.sort { $0.date != $1.date ? $0.date > $1.date : $0.id > $1.id }
        }
        if view.oldestFirst { entries.reverse() }
        return Snapshot(entries: entries, maxID: maxID)
    }

    func unreadCounts() throws -> [Int64: Int] {
        Dictionary(uniqueKeysWithValues: try db.query("SELECT feed_id, count(*) FROM article WHERE is_read=0 GROUP BY feed_id") { ($0.int(0), Int($0.int(1))) })
    }

    func subscriptions() throws -> Subscriptions {
        var out = Subscriptions()
        let feeds = try db.query("""
            SELECT id, url, site_url, title, custom_title, position, is_favorite, icon_url, image_url, last_success_at, last_error,
              error_count, first_error_at, stopped FROM feed WHERE unfollowed_at IS NULL ORDER BY position, id
            """) { r in
            Feed(id: r.int(0), url: r.text(1), siteURL: r.optText(2), title: r.text(3), customTitle: r.optText(4), position: r.double(5),
                 isFavorite: r.bool(6), iconURL: r.optText(7), imageURL: r.optText(8), lastSuccessAt: r.optInt(9), lastError: r.optText(10),
                 errorCount: Int(r.int(11)), firstErrorAt: r.optInt(12), stopped: r.bool(13))
        }
        out.feeds = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0) })
        var members: [Int64: [Int64]] = [:], filed: Set<Int64> = []
        for (folder, feed) in try db.query("SELECT folder_id, feed_id FROM feed_folder ORDER BY position, feed_id", map: { ($0.int(0), $0.int(1)) })
        where out.feeds[feed] != nil {
            members[folder, default: []].append(feed)
            filed.insert(feed)
        }
        out.folders = try db.query("SELECT id, name, position, is_expanded, is_favorite FROM folder ORDER BY position, id") { r in
            Folder(id: r.int(0), name: r.text(1), position: r.double(2), isExpanded: r.bool(3), isFavorite: r.bool(4), feedIDs: members[r.int(0)] ?? [])
        }
        out.looseFeedIDs = feeds.map(\.id).filter { !filed.contains($0) }
        return out
    }

    func viewStates() throws -> [String: ViewState] {
        Dictionary(uniqueKeysWithValues: try db.query("SELECT scope_key, layout, oldest_first, unread_only FROM view_state") {
            ($0.text(0), ViewState(layout: ListLayout(rawValue: Int($0.int(1))) ?? .magazine, oldestFirst: $0.bool(2), unreadOnly: $0.bool(3)))
        })
    }

    func content(_ id: Int64) throws -> ArticleContent? {
        try db.one("SELECT c.html, a.base_url FROM article_content c JOIN article a ON a.id=c.article_id WHERE a.id=?", id) {
            ArticleContent(html: $0.text(0), baseURL: $0.optText(1))
        }
    }

    func rows(_ ids: [Int64]) throws -> [Int64: ArticleRow] { try Queries.rows(db, ids) }

    /// 已取消关注、但仍有收藏文章的源名称。
    func feedName(_ id: Int64) throws -> String? {
        try db.one("SELECT coalesce(custom_title,title) FROM feed WHERE id=?", id) { $0.text(0) }
    }

    func search(_ q: SearchRequest, now: Timestamp = Date().timestamp) throws -> SearchResult {
        guard let parsed = SearchText.parse(q.text, titleOnly: q.titleOnly) else { return SearchResult() }
        let (condition, args) = Queries.filter(q.scope, now: now)
        // 收藏文章所在的源可能已取消关注，仍应能搜到。
        let scope = q.scope == .all ? "(\(condition) OR saved_at IS NOT NULL)" : condition
        let limit = parsed.verify.isEmpty ? Tuning.searchLimit + 1 : 20_000
        var hits = try db.query("""
            SELECT id, sort_date FROM article WHERE id IN (SELECT rowid FROM article_fts WHERE article_fts MATCH ?)
              AND sort_date>=? AND \(scope) ORDER BY sort_date DESC, id DESC LIMIT \(limit)
            """, args: [parsed.match, q.since ?? 0] + args) { ListEntry(id: $0.int(0), date: $0.int(1)) }
        if !parsed.verify.isEmpty {
            var kept: [ListEntry] = []
            for h in hits where kept.count <= Tuning.searchLimit {
                let text = SearchText.normalize(try plainText(h.id, titleOnly: q.titleOnly))
                if parsed.verify.allSatisfy({ text.contains($0) }) { kept.append(h) }
            }
            hits = kept
        }
        return SearchResult(entries: Array(hits.prefix(Tuning.searchLimit)), terms: parsed.terms, truncated: hits.count > Tuning.searchLimit)
    }

    private func plainText(_ id: Int64, titleOnly: Bool) throws -> String {
        try db.one("SELECT a.title, coalesce(a.author,''), c.html FROM article a JOIN article_content c ON c.article_id=a.id WHERE a.id=?", id) {
            titleOnly ? $0.text(0) : "\($0.text(0))\n\($0.text(1))\n\(HTMLText.extract($0.text(2)).text)"
        } ?? ""
    }

    /// 磁盘未推出就被拔掉后，重新打开时先检查数据库。
    func isIntact() throws -> Bool { try db.query("PRAGMA quick_check(1)") { $0.text(0) } == ["ok"] }

    /// 命中位置在正文深处时，返回包含命中词的片段。
    func snippet(_ id: Int64, terms: [String]) throws -> String? {
        guard let row = try Queries.rows(db, [id])[id] else { return nil }
        if SearchText.snippet(row.summary, terms: terms) != nil { return nil }
        guard let c = try content(id) else { return nil }
        return SearchText.snippet(HTMLText.extract(c.html).text, terms: terms)
    }
}
