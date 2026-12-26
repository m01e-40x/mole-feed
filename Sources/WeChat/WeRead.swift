import Foundation

enum WeReadFailure: LocalizedError, Equatable {
    case account, login, limited, verification, unavailable, incomplete, unexpected, empty, blocked, busy
    case articleStatus(Int), missingPublisher
    var errorDescription: String? {
        switch self {
        case .account: "Paste a WeChat article link or an MP_WXS_ account ID."
        case .login: "Sign in to WeRead in Follow Sources, then try again."
        case .limited: "WeRead has limited requests (429). Please wait before trying again."
        case .verification: "WeRead requires verification (−2041). Complete it in the WeRead window, then try again."
        case .unavailable: "WeRead did not return an article list for this account."
        case .incomplete: "WeRead returned an incomplete article list. Existing articles were kept."
        case .unexpected: "Unexpected response from WeRead. No articles were changed."
        case .empty: "WeRead returned no articles. Check the account or try again later."
        case .blocked: "WeChat requested verification. Try a long article link containing __biz or a WeRead account ID (MP_WXS_…)."
        case .articleStatus(let status): "WeChat returned HTTP \(status). Check the article link or try another post from this account."
        case .missingPublisher: "Couldn’t identify the publisher. Try a long link containing __biz or a WeRead account ID (MP_WXS_…)."
        case .busy: "WeRead is loading. Try again shortly."
        }
    }
}

struct WeReadAccount: Sendable, Hashable {
    /// WeChat answers the app's default user agent with a verification page instead of the public article.
    static let articleUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    static let prefix = "wechat://weread.qq.com/"
    static let latestPrefix = prefix + "latest/"
    let number: String
    var bookID: String { "MP_WXS_" + number }
    var key: String { Self.prefix + bookID }
    var latestKey: String { Self.latestPrefix + bookID }
    var biz: String { Data(number.utf8).base64EncodedString() }

    init(id: String) throws {
        guard let digits = id.firstMatch(#"\AMP_WXS_([1-9][0-9]{0,19})\z"#, group: 1), id == "MP_WXS_" + digits
        else { throw WeReadFailure.account }
        number = digits
    }

    init(key: String) throws {
        guard key.hasPrefix(Self.prefix) else { throw WeReadFailure.account }
        let prefix = key.hasPrefix(Self.latestPrefix) ? Self.latestPrefix : Self.prefix
        try self.init(id: String(key.dropFirst(prefix.count)))
    }

    init(biz: String) throws {
        guard biz.utf8.count <= 32 else { throw WeReadFailure.account }
        let padded = biz + String(repeating: "=", count: (4 - biz.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), let digits = String(data: bytes, encoding: .ascii)
        else { throw WeReadFailure.account }
        try self.init(id: "MP_WXS_" + digits)
    }

    static func matches(_ value: String) -> Bool {
        let input = value.trimmed
        return input.hasPrefix(prefix) || input.hasPrefix("MP_WXS_") ||
            FeedURL.clean(input).flatMap { URL(string: $0)?.host?.lowercased() } == "mp.weixin.qq.com"
    }

    enum Input: Equatable {
        case account(WeReadAccount)
        case shortLink(String)
    }

    static func parse(_ value: String) throws -> Input {
        let input = value.trimmed
        if input.hasPrefix(prefix) { return .account(try Self(key: input)) }
        if input.hasPrefix("MP_WXS_") { return .account(try Self(id: input)) }
        guard let raw = FeedURL.clean(input), let url = URLComponents(string: raw),
              url.host?.lowercased() == "mp.weixin.qq.com", url.user == nil, url.password == nil, url.port == nil
        else { throw WeReadFailure.account }
        let ids = (url.queryItems ?? []).filter { $0.name == "__biz" }
        if url.percentEncodedPath == "/s", ids.count == 1, let id = ids.first?.value {
            return .account(try Self(biz: id))
        }
        // Preserve the case of the article token. Sharing parameters are not part of its identity.
        guard url.percentEncodedPath.hasPrefix("/s/"),
              let token = url.percentEncodedPath.firstMatch(#"\A/s/([A-Za-z0-9_-]{1,128})/?\z"#, group: 1)
        else { throw WeReadFailure.account }
        return .shortLink("https://mp.weixin.qq.com/s/" + token)
    }

    /// Request a public article page to identify its publisher.
    static func fromArticleLink(_ link: String, http: HTTPClient) async throws -> Self {
        try await resolveArticle(link, http: http).account
    }

    static func resolveArticle(_ link: String, http: HTTPClient) async throws -> (account: Self, collection: WeChatCollection?, guid: String?) {
        let reply = try await http.get(link, headers: ["User-Agent": articleUserAgent],
                                       limit: Tuning.pageSizeLimit * 4, timeout: 12, allowRedirect: { _ in false })
        guard reply.status == 200 else { return (try fromArticleResponse(reply), nil, nil) }
        let html = TextDecoding.decode(reply.data, httpCharset: reply.charset)
        let account = try fromArticlePage(html)
        return (account, WeChatCollection.discover(in: html, account: account), account.articleGUID(in: html))
    }

    func articleGUID(in html: String) -> String? {
        guard let mid = html.firstMatch(#"(?m)^\s*var mid\s*=\s*['"]([1-9][0-9]{0,19})['"]"#, group: 1),
              let idx = html.firstMatch(#"(?m)^\s*var idx\s*=\s*['"]([1-9][0-9]{0,9})['"]"#, group: 1)
        else { return nil }
        return Identity.normalize("https://mp.weixin.qq.com/s?__biz=\(biz)&mid=\(mid)&idx=\(idx)")
    }

    static func fromArticleResponse(_ reply: HTTPReply) throws -> Self {
        if (300..<400).contains(reply.status), let location = reply.header("location"),
           let target = URL(string: location, relativeTo: reply.finalURL)?.absoluteURL,
           target.host?.lowercased() == "mp.weixin.qq.com" {
            if target.path.contains("captcha") { throw WeReadFailure.blocked }
            // A same-site redirect can already contain the publisher ID. Never follow it automatically.
            if case .account(let account) = try? parse(target.absoluteString) { return account }
        }
        guard reply.status == 200 else { throw WeReadFailure.articleStatus(reply.status) }
        return try fromArticlePage(TextDecoding.decode(reply.data, httpCharset: reply.charset))
    }

    static func fromArticlePage(_ html: String) throws -> Self {
        guard let doc = HTMLDocument(html) else { throw WeReadFailure.missingPublisher }
        var accounts = Set<Self>()
        var challenge = false
        doc.walk { node in
            guard node.isElement, node.attr("id") != "js_content" else { return false }
            if ["captcha", "js_verify", "js_verifycode"].contains(node.attr("id")) { challenge = true }
            let canonical: String?
            switch node.name {
            case "meta" where ["og:url", "twitter:url"].contains(node.attr("property") ?? node.attr("name")):
                canonical = node.attr("content")
            case "link" where node.attr("rel") == "canonical":
                canonical = node.attr("href")
            default: canonical = nil
            }
            if let canonical, FeedParser.isHTTP(canonical), case .account(let account) = try? parse(canonical) {
                accounts.insert(account)
            }
            if node.name == "script", let id = node.text.firstMatch(#"(?:window\.|var\s+)(?:__)?biz\s*=\s*['"]([A-Za-z0-9+/=]{4,32})['"]"#, group: 1) {
                if let account = try? Self(biz: id) { accounts.insert(account) }
            }
            return true
        }
        if challenge { throw WeReadFailure.blocked }
        guard accounts.count == 1, let account = accounts.first else { throw WeReadFailure.missingPublisher }
        return account
    }
}

struct WeReadResponse: Sendable {
    let status: Int
    let data: Data
}

struct WeReadClient: Sendable {
    enum Route: Equatable, Sendable { case list(Int), latest, content(String) }
    typealias Request = @Sendable (WeReadAccount, Route) async throws -> WeReadResponse
    let request: Request

    private struct Page: Decodable {
        struct Group: Decodable {
            struct Entry: Decodable {
                struct Post: Decodable {
                    struct Info: Decodable {
                        var title, mp_name, mpName, content, originalId, doc_url, docUrl, url, pic_url, picUrl: String?
                        var time: Int64?
                    }
                    var mpInfo: Info?
                    var title, reviewId, url: String?
                    var createTime: Int64?
                }
                var review: Post?
                var reviewId: String?
            }
            var createTime: Int64?
            var subReviews: [Entry]?
        }
        var reviews: [Group]?
    }

    /// Decode service errors before interpreting any articles, including errors returned with HTTP 200.
    private func validate(_ reply: WeReadResponse) throws -> [String: Any] {
        switch reply.status {
        case 401, 403: throw WeReadFailure.login
        case 429: throw WeReadFailure.limited
        case 200: break
        default: throw WeReadFailure.unavailable
        }
        guard reply.data.count <= Tuning.pageSizeLimit,
              let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any] else { throw WeReadFailure.unexpected }
        if let value = json["errCode"] ?? json["errcode"] {
            guard let code = Int(String(describing: value)) else { throw WeReadFailure.unexpected }
            switch code {
            case 0: break
            case -2010, -2012: throw WeReadFailure.login
            case 429: throw WeReadFailure.limited
            case -2041: throw WeReadFailure.verification
            default: throw WeReadFailure.unavailable
            }
        }
        return json
    }

    /// Sites with no list may expose just the newest post. Never try this after an access or rate-limit error.
    func latest(_ account: WeReadAccount) async throws -> ParsedFeed {
        try Task.checkCancellation()
        let json = try validate(await request(account, .latest))
        try Task.checkCancellation()
        let prefix = account.bookID + "_"
        guard let id = json["reviewId"] as? String, id.hasPrefix(prefix),
              let title = json["title"] as? String else { throw WeReadFailure.empty }
        let token = String(id.dropFirst(prefix.count)).replacingOccurrences(of: "~", with: "_")
        let doc = (json["doc_url"] as? String)?.trimmed.nonEmpty
        let original: String
        let guid: String?
        if token.firstMatch(#"\A[A-Za-z0-9_-]{22}\z"#) != nil {
            original = doc ?? "https://mp.weixin.qq.com/s/" + token
            guid = nil
        } else {
            // Newer WeRead IDs do not form public links. Read the article head to get its canonical link.
            if let doc {
                original = doc
            } else if let link = try await resolveLink(reviewId: id, account: account) {
                original = link
            } else {
                throw WeReadFailure.incomplete
            }
            guid = "weread:" + id
        }
        let article = try WeChatArticle(publisher: json["name"] as? String ?? account.bookID, title: title,
                                        link: original, accountID: account.biz,
                                        summary: json["digest"] as? String, cover: json["pic"] as? String, guid: guid)
        return try WeChatSnapshot([article]).feed
    }

    private struct Candidate {
        let reviewId: String
        let publisher: String
        let title: String
        let summary: String?
        let cover: String?
        let published: Timestamp?
    }

    private enum Slot {
        case ready(WeChatArticle)
        case opaque(Candidate)
    }

    /// WeRead's newer article IDs do not form public links. Read the article head to get its canonical link.
    /// Articles whose WeRead page has no usable link (for example a removed post) return nil after one retry.
    private func resolveLink(reviewId: String, account: WeReadAccount) async throws -> String? {
        for attempt in 0..<2 {
            let reply = try await request(account, .content(reviewId))
            switch reply.status {
            case 401, 403: throw WeReadFailure.login
            case 429: throw WeReadFailure.limited
            case 200: break
            default:
                if attempt == 0 { continue }
                throw WeReadFailure.unavailable
            }
            if let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any] {
                let value = json["errCode"] ?? json["errcode"]
                if Int(String(describing: value ?? "")) == -2041 { throw WeReadFailure.verification }
                if attempt == 0 { continue }
                return nil
            }
            let text = String(decoding: reply.data, as: UTF8.self).trimmed
            if let link = text.firstMatch(#"\Ahttps://mp\.weixin\.qq\.com/s\?[^\s]{1,2048}\z"#),
               case .account(let resolved) = try? WeReadAccount.parse(link), resolved == account {
                return link
            }
            if attempt == 0 { continue }
        }
        return nil
    }

    private func entry(_ entry: Page.Group.Entry, date: Int64?, account: WeReadAccount) throws -> (slot: Slot, guid: String) {
        guard let post = entry.review, let info = post.mpInfo, let title = info.title ?? post.title,
              let review = post.reviewId ?? entry.reviewId, !review.isEmpty else { throw WeReadFailure.incomplete }
        if review.hasPrefix("MP_WXS_"), !review.hasPrefix(account.bookID + "_") { throw WeChatError.mixedAccounts }
        guard let raw = [info.doc_url, info.docUrl, info.url, post.url, info.originalId].compactMap({ $0?.trimmed.nonEmpty }).first
        else { throw WeReadFailure.incomplete }
        let time = [info.time, post.createTime, date].compactMap { $0 }.first { $0 > 0 && $0 < 100_000_000_000 }
        let name = info.mp_name?.trimmed.nonEmpty ?? info.mpName?.trimmed.nonEmpty ?? account.bookID
        let link: String?
        if raw.hasPrefix("/s") { link = "https://mp.weixin.qq.com" + raw }
        else if raw.hasPrefix("__biz=") { link = "https://mp.weixin.qq.com/s?" + raw }
        else if raw.firstMatch(#"\A[A-Za-z0-9_~-]{22}\z"#) != nil {
            link = "https://mp.weixin.qq.com/s/" + raw.replacingOccurrences(of: "~", with: "_")
        } else if FeedParser.isHTTP(raw) { link = raw }
        else { link = nil }
        if let link {
            let post = try WeChatArticle(publisher: name, title: title, link: link, accountID: account.biz,
                                         summary: info.content, cover: info.pic_url ?? info.picUrl, published: time)
            guard let guid = post.item.guid else { throw WeReadFailure.incomplete }
            return (.ready(post), guid)
        }
        let reviewId = review.hasPrefix(account.bookID + "_") ? review : account.bookID + "_" + raw
        let candidate = Candidate(reviewId: reviewId, publisher: name, title: title, summary: info.content,
                                  cover: info.pic_url ?? info.picUrl, published: time)
        return (.opaque(candidate), "weread:" + reviewId)
    }

    /// Offset counts publication groups. A single group can contain multiple articles.
    /// - Parameter known: Identities already stored for this feed with their URLs. Scanning stops at an overlap.
    /// - Parameter links: Stored URLs to reuse for opaque articles without treating them as an overlap.
    func fetch(_ account: WeReadAccount, known: [String: String] = [:], links: [String: String] = [:]) async throws -> ParsedFeed {
        var slots: [(slot: Slot, guid: String)] = []
        var offset = 0
        var seen = Set<String>()
        for page in 0..<5 {
            try Task.checkCancellation()
            let reply = try await request(account, .list(offset))
            try Task.checkCancellation()
            if page == 0 && [404, 410].contains(reply.status) { return try await fallback(account) }
            let json = try validate(reply)
            guard let batch = try? JSONDecoder().decode(Page.self, from: reply.data).reviews else { throw WeReadFailure.unexpected }
            if page == 0 && batch.isEmpty { return try await fallback(account) }
            if batch.isEmpty { break }
            let previousCount = seen.count
            var overlap = false
            for group in batch {
                // The first-sync limit is a soft boundary between pushes, never inside one.
                if known.isEmpty && slots.count >= 20 { break }
                guard let entries = group.subReviews, !entries.isEmpty else { throw WeReadFailure.incomplete }
                for entry in entries {
                    let (slot, guid) = try self.entry(entry, date: group.createTime, account: account)
                    guard seen.insert(guid).inserted else { continue }
                    overlap = overlap || known[guid] != nil
                    slots.append((slot, guid))
                }
            }
            if overlap || (known.isEmpty && slots.count >= 20) || (json["hasMore"] as? NSNumber)?.intValue == 0 { break }
            guard seen.count > previousCount, page < 4 else { throw WeReadFailure.incomplete }
            offset += batch.count
        }
        guard !slots.isEmpty else { throw WeReadFailure.empty }
        var articles = [WeChatArticle]()
        articles.reserveCapacity(slots.count)
        for (slot, guid) in slots {
            try Task.checkCancellation()
            switch slot {
            case .ready(let post):
                articles.append(post)
            case .opaque(let candidate):
                if let stored = (known[guid] ?? links[guid])?.trimmed.nonEmpty,
                   let post = try? WeChatArticle(publisher: candidate.publisher, title: candidate.title, link: stored,
                                                 accountID: account.biz, summary: candidate.summary, cover: candidate.cover,
                                                 published: candidate.published, guid: guid) {
                    articles.append(post)
                } else if let link = try await resolveLink(reviewId: candidate.reviewId, account: account) {
                    articles.append(try WeChatArticle(publisher: candidate.publisher, title: candidate.title, link: link,
                                                      accountID: account.biz, summary: candidate.summary, cover: candidate.cover,
                                                      published: candidate.published, guid: guid))
                }
            }
        }
        guard !articles.isEmpty else { throw WeReadFailure.incomplete }
        return try WeChatSnapshot(articles).feed
    }

    private func fallback(_ account: WeReadAccount) async throws -> ParsedFeed {
        var feed = try await latest(account)
        feed.note = "WeRead only returned the latest article. Earlier posts may be missing."
        return feed
    }
}
