import Foundation

enum WeChatError: LocalizedError {
    case missingArticle, invalidLink, mixedAccounts

    var errorDescription: String? {
        switch self {
        case .missingArticle: "Expected a publisher and article title."
        case .invalidLink: "Expected a WeChat article link and an unambiguous account ID."
        case .mixedAccounts: "Choose articles from a single Official Account."
        }
    }
}

/// Read static metadata only. Never evaluate scripts or load embedded resources.
struct WeChatArticle {
    let accountID: String
    let publisher: String
    let item: ParsedItem

    /// Build a preview from a listing without loading the article page.
    init(publisher: String, title: String, link: String, accountID: String? = nil,
         summary: String? = nil, cover: String? = nil, published: Timestamp? = nil, guid: String? = nil) throws {
        guard let name = publisher.trimmed.nonEmpty, let title = title.trimmed.nonEmpty else {
            throw WeChatError.missingArticle
        }
        let address = try Self.address(link, accountID: accountID)
        self.accountID = address.account
        self.publisher = name
        var preview = ""
        if let cover, let url = URLComponents(string: cover),
           url.scheme?.lowercased() == "https", url.host?.lowercased() == "mmbiz.qpic.cn",
           url.user == nil, url.password == nil, url.port == nil, let src = url.string {
            preview += "<img src=\"\(HTMLText.escape(src))\" alt=\"\">"
        }
        if let text = summary?.trimmed.nonEmpty {
            let excerpt = text.count > 280 ? String(text.prefix(279)) + "…" : text
            preview += "<p>\(HTMLText.escape(excerpt))</p>"
        }
        item = ParsedItem(guid: guid ?? address.guid, link: address.link, title: title, html: preview, published: published)
    }

    init(html: String) throws {
        guard let document = HTMLDocument(html) else { throw WeChatError.missingArticle }
        var metadata = [String: String]()
        var name: String?, heading: String?, date: String?
        document.walk { node in
            guard node.isElement else { return false }
            switch node.name.lowercased() {
            case "script", "style", "template": return false
            case "meta":
                if let key = (node.attr("property") ?? node.attr("name"))?.lowercased(),
                   let value = node.attr("content")?.trimmed.nonEmpty {
                    metadata[key] = value
                }
            default: break
            }
            switch node.attr("id") {
            case "js_name": name = node.text.trimmed.nonEmpty
            case "activity-name": heading = node.text.trimmed.nonEmpty
            case "publish_time": date = node.text.trimmed.nonEmpty
            case "js_content": return false
            default: break
            }
            return true
        }
        guard let name, let title = heading ?? metadata["og:title"] else { throw WeChatError.missingArticle }
        let rawDate = metadata["article:published_time"] ?? date
        try self.init(publisher: name, title: title, link: metadata["og:url"] ?? "",
                      summary: metadata["og:description"], cover: metadata["og:image"],
                      published: rawDate.flatMap { FeedDate.parse($0, defaultOffset: 480) })
    }

    /// Sharing parameters may contain personal information. Keep only the public article fields.
    private static func address(_ raw: String, accountID: String?) throws -> (account: String, guid: String, link: String) {
        guard var url = URLComponents(string: raw), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.lowercased() == "mp.weixin.qq.com",
              url.user == nil, url.password == nil, url.port == nil else { throw WeChatError.invalidLink }
        url.scheme = "https"
        url.fragment = nil
        if url.percentEncodedPath.hasPrefix("/s/") {
            guard let accountID, accountID.firstMatch(#"\A[A-Za-z0-9_+/=-]{1,256}\z"#) != nil,
                  url.percentEncodedPath.firstMatch(#"\A/s/[A-Za-z0-9_-]{1,128}\z"#) != nil else {
                throw WeChatError.invalidLink
            }
            url.query = nil
            guard let link = url.string, let guid = Identity.normalize(link) else { throw WeChatError.invalidLink }
            return (accountID, guid, link)
        }
        guard url.percentEncodedPath == "/s" else { throw WeChatError.invalidLink }
        // chksm is part of the public link; WeChat sends links without it to a verification page.
        let fields = ["__biz", "mid", "idx", "sn", "chksm"]
        var values = [String: String]()
        for part in url.queryItems ?? [] where fields.contains(part.name) {
            guard values[part.name] == nil, let value = part.value, value.utf8.count <= 256,
                  value.firstMatch(#"\A[A-Za-z0-9_+/=-]+\z"#) != nil else { throw WeChatError.invalidLink }
            values[part.name] = value
        }
        guard let account = values["__biz"], let mid = values["mid"], let index = values["idx"],
              [mid, index].allSatisfy({ $0.firstMatch(#"\A[1-9][0-9]*\z"#) != nil }) else {
            throw WeChatError.invalidLink
        }
        if let accountID, accountID != account { throw WeChatError.mixedAccounts }
        url.queryItems = fields.compactMap { key in values[key].map { URLQueryItem(name: key, value: $0) } }
        guard let link = url.string, let guid = Identity.normalize(link) else { throw WeChatError.invalidLink }
        return (account, guid, link)
    }
}

struct WeChatSnapshot {
    let accountID: String
    let feed: ParsedFeed

    /// Input is newest first. Keep the first copy when two files describe the same post.
    init(_ articles: [WeChatArticle]) throws {
        guard let first = articles.first else { throw WeChatError.missingArticle }
        guard articles.allSatisfy({ $0.accountID == first.accountID }) else { throw WeChatError.mixedAccounts }
        var seen = Set<String>()
        let items = articles.compactMap { article -> ParsedItem? in
            guard let id = article.item.guid, seen.insert(id).inserted else { return nil }
            return article.item
        }
        accountID = first.accountID
        feed = ParsedFeed(title: first.publisher, items: items)
    }
}


/// Static RSS export of a snapshot. Native ingestion uses `feed` directly.
extension WeChatSnapshot {
    func rss() -> Data {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"

        let root = XMLElement(name: "rss")
        root.setAttributesWith(["version": "2.0"])
        let channel = XMLElement(name: "channel")
        root.addChild(channel)
        channel.addChild(XMLElement(name: "title", stringValue: feed.title))
        channel.addChild(XMLElement(name: "link", stringValue: "https://mp.weixin.qq.com/"))
        channel.addChild(XMLElement(name: "description", stringValue: "Saved articles from \(feed.title)"))
        for post in feed.items {
            let item = XMLElement(name: "item")
            item.addChild(XMLElement(name: "title", stringValue: post.title))
            item.addChild(XMLElement(name: "link", stringValue: post.link))
            let guid = XMLElement(name: "guid", stringValue: post.guid)
            guid.setAttributesWith(["isPermaLink": "false"])
            item.addChild(guid)
            item.addChild(XMLElement(name: "description", stringValue: post.html))
            if let time = post.published {
                let value = date.string(from: Date(timeIntervalSince1970: TimeInterval(time)))
                item.addChild(XMLElement(name: "pubDate", stringValue: value))
            }
            channel.addChild(item)
        }
        return Foundation.XMLDocument(rootElement: root).xmlData(options: .nodePrettyPrint)
    }
}
