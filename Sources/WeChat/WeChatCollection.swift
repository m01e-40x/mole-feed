import Foundation

/// A publisher's public topic collection, not the account's full archive.
struct WeChatCollection: Sendable {
    let account: WeReadAccount
    let id: String

    init?(account: WeReadAccount, id: String) {
        guard id.firstMatch(#"\A[1-9][0-9]{0,19}\z"#) != nil else { return nil }
        self.account = account
        self.id = id
    }

    static func discover(in html: String, account: WeReadAccount) -> Self? {
        // Only use a public collection link for this exact publisher. Never fetch a URL from the page.
        let prefix = "https://mp.weixin.qq.com/mp/appmsgalbum?__biz=" + account.biz
        let pattern = NSRegularExpression.escapedPattern(for: prefix)
            + #"(?:\\x26|&)(?:amp;)?action=getalbum(?:\\x26|&)(?:amp;)?album_id=([1-9][0-9]{0,19})(?=[#&'"\\\s])"#
        guard let id = html.firstMatch(pattern, group: 1) else { return nil }
        return Self(account: account, id: id)
    }

    func load(http: HTTPClient, publisher: String) async throws -> [ParsedItem] {
        var url = URLComponents(string: "https://mp.weixin.qq.com/mp/appmsgalbum")!
        url.queryItems = [
            URLQueryItem(name: "__biz", value: account.biz), URLQueryItem(name: "action", value: "getalbum"),
            URLQueryItem(name: "album_id", value: id), URLQueryItem(name: "count", value: "20"),
            URLQueryItem(name: "is_reverse", value: "1"), URLQueryItem(name: "f", value: "json")
        ]
        let reply = try await http.get(url.string!, headers: ["User-Agent": WeReadAccount.articleUserAgent],
                                       limit: Tuning.pageSizeLimit, timeout: 12, allowRedirect: { _ in false })
        guard reply.status == 200 else { throw WeReadFailure.articleStatus(reply.status) }
        return try parse(reply.data, publisher: publisher)
    }

    func parse(_ data: Data, publisher: String) throws -> [ParsedItem] {
        struct Response: Decodable {
            struct Status: Decodable { let ret: Int }
            struct Album: Decodable {
                struct Entry: Decodable {
                    let title, url: String
                    let create_time, cover_img_1_1: String?
                }
                let article_list: [Entry]
            }
            let base_resp: Status
            let getalbum_resp: Album
        }
        let result = try JSONDecoder().decode(Response.self, from: data)
        guard result.base_resp.ret == 0 else { throw WeReadFailure.unavailable }
        let articles = try result.getalbum_resp.article_list.prefix(20).map { entry in
            let date = entry.create_time.flatMap(Int64.init).flatMap { (1...99_999_999_999).contains($0) ? $0 : nil }
            return try WeChatArticle(publisher: publisher, title: entry.title, link: entry.url, accountID: account.biz,
                                     cover: entry.cover_img_1_1, published: date)
        }
        return try WeChatSnapshot(articles).feed.items
    }

    /// A matching title only warrants a check. Merge the two links only after confirming the post IDs.
    func merge(_ feed: ParsedFeed, history: [ParsedItem], equivalent: String?) -> ParsedFeed {
        var result = feed
        result.weChatAlbum = id
        if let equivalent, history.contains(where: { $0.guid == equivalent }) {
            result.weChatCoverAlias = equivalent
        }
        result.items += history.filter { item in
            item.guid != equivalent && !feed.items.contains { $0.guid == item.guid }
        }
        return result
    }

    func supplement(_ feed: ParsedFeed, http: HTTPClient, equivalent: String? = nil) async throws -> ParsedFeed {
        var result = feed
        do {
            let history = try await load(http: http, publisher: feed.title)
            try Task.checkCancellation()
            var canonical = equivalent
            if canonical == nil, let cover = feed.items.first, let link = cover.link,
               history.contains(where: { $0.title == cover.title && $0.guid != cover.guid }),
               case .shortLink(let clean) = try? WeReadAccount.parse(link),
               let page = try? await WeReadAccount.resolveArticle(clean, http: http), page.account == account {
                canonical = page.guid
            }
            try Task.checkCancellation()
            return merge(feed, history: history, equivalent: canonical)
        } catch {
            try Task.checkCancellation()
            result.note = "The WeChat collection is unavailable. Only the latest post was checked."
        }
        return result
    }
}
