import Foundation

enum FeedParseError: Error, LocalizedError {
    case html, unknown, empty
    var errorDescription: String? {
        switch self {
        case .html: "The address returned a web page instead of a feed."
        case .unknown: "The content is not a feed MoleFeed can read."
        case .empty: "The address returned no content."
        }
    }
}

/// Parse RSS 0.9x/1.0/2.0, Atom, and JSON Feed.
enum FeedParser {
    static func parse(_ data: Data, charset: String?) throws -> ParsedFeed {
        guard !data.isEmpty else { throw FeedParseError.empty }
        return try parse(TextDecoding.decode(data, httpCharset: charset))
    }

    static func parse(_ text: String) throws -> ParsedFeed {
        let head = text.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        guard let first = head.first else { throw FeedParseError.empty }
        if first == "{" { return try parseJSON(String(head)) }
        guard let doc = XMLDocument(text) else { throw looksLikeHTML(head) ? FeedParseError.html : .unknown }
        var feed: ParsedFeed
        switch doc.root.name.lowercased() {
        case "rss", "rdf": feed = parseRSS(doc.root)
        case "feed": feed = parseAtom(doc.root)
        case "html": throw FeedParseError.html
        default: throw looksLikeHTML(head) ? FeedParseError.html : .unknown
        }
        if doc.recovered {
            let expected = text.components(separatedBy: "<item").count + text.components(separatedBy: "<entry").count - 2
            feed.note = feed.items.count < expected ? "Malformed XML: read \(feed.items.count) of about \(expected) items." : nil
        }
        return feed
    }

    private static func looksLikeHTML(_ s: Substring) -> Bool {
        let head = s.prefix(2000).lowercased()
        return head.contains("<!doctype html") || head.contains("<html")
    }

    // MARK: Namespaces

    private enum NS { case none, content, dc, media, atom, itunes, feedburner, other }

    private static func ns(_ n: XNode) -> NS {
        // For undeclared prefixes, libxml2 treats the entire string “dc:creator” as the name.
        if let uri = n.namespace?.lowercased() {
            if uri.contains("purl.org/rss/1.0/modules/content") { return .content }
            if uri.contains("purl.org/dc/") { return .dc }
            if uri.contains("search.yahoo.com/mrss") { return .media }
            if uri.contains("w3.org/2005/atom") || uri.contains("purl.org/atom") { return .atom }
            if uri.contains("itunes.com/dtds") { return .itunes }
            if uri.contains("feedburner") { return .feedburner }
            if n.prefix == nil || uri.contains("purl.org/rss/1.0") || uri.contains("netscape.com/rdf") { return .none }
        }
        switch n.prefix?.lowercased() ?? n.name.split(separator: ":").dropLast().first.map({ $0.lowercased() }) {
        case nil: return .none
        case "content": return .content
        case "dc", "dcterms": return .dc
        case "media": return .media
        case "atom", "atom10", "a10": return .atom
        case "itunes": return .itunes
        case "feedburner": return .feedburner
        default: return .other
        }
    }

    private static func local(_ n: XNode) -> String { n.name.split(separator: ":").last.map { $0.lowercased() } ?? "" }

    // MARK: RSS

    private static func parseRSS(_ root: XNode) -> ParsedFeed {
        var feed = ParsedFeed()
        guard let channel = root.elements.first(where: { local($0) == "channel" }) else { return feed }
        var language = "", nodes: [XNode] = []
        for n in channel.elements {
            switch (ns(n), local(n)) {
            case (.none, "title"): feed.title = plain(n.text)
            case (.none, "link"): if feed.siteURL == nil { feed.siteURL = n.text.trimmed.nonEmpty }
            case (.none, "language"), (.dc, "language"): language = n.text.trimmed.lowercased()
            case (.none, "image"): feed.imageURL = n.elements.first { local($0) == "url" }?.text.trimmed.nonEmpty
            case (.itunes, "image"): if feed.imageURL == nil { feed.imageURL = n.attr("href")?.nonEmpty }
            case (_, "item"): nodes.append(n)
            default: break
            }
        }
        // RSS 1.0 places item and image outside channel.
        for n in root.elements {
            if local(n) == "item" { nodes.append(n) }
            if local(n) == "image", feed.imageURL == nil { feed.imageURL = n.elements.first { local($0) == "url" }?.text.trimmed.nonEmpty }
        }
        let offset = language.hasPrefix("zh") ? 480 : 0
        feed.items = nodes.map { rssItem($0, offset) }
        return feed
    }

    private static func rssItem(_ item: XNode, _ offset: Int) -> ParsedItem {
        var out = ParsedItem()
        var link: String?, orig: String?, permalink = true, encoded = "", description = "", atomContent = ""
        var date: String?, dcDate: String?, updated: String?, creator: String?, author: String?
        var thumbs: [(String, Int)] = [], extra: [String] = []
        out.guid = item.attr("about")?.trimmed.nonEmpty
        for n in item.elements {
            switch (ns(n), local(n)) {
            case (.none, "title"): out.title = plain(n.text)
            case (.none, "link"): link = n.text.trimmed.nonEmpty ?? n.attr("href")?.trimmed.nonEmpty ?? link
            case (.atom, "link"): if link == nil, n.attr("rel") ?? "alternate" == "alternate" { link = n.attr("href")?.trimmed.nonEmpty }
            case (.feedburner, "origlink"): orig = n.text.trimmed.nonEmpty
            case (.none, "guid"):
                out.guid = n.text.trimmed.nonEmpty
                permalink = n.attr("isPermaLink")?.lowercased() != "false"
            case (.content, "encoded"): encoded = n.text
            case (.atom, "content"): atomContent = atomText(n)
            // Some feeds put unescaped HTML directly in description.
            case (.none, "description"): description = n.elements.isEmpty ? n.text : n.innerXML
            case (.none, "pubdate"): date = n.text.trimmed.nonEmpty
            case (.dc, "date"), (.dc, "created"): dcDate = n.text.trimmed.nonEmpty
            case (.atom, "updated"), (.atom, "published"): updated = n.text.trimmed.nonEmpty
            case (.dc, "creator"): creator = creator ?? plain(n.text).nonEmpty
            case (.none, "author"), (.itunes, "author"): author = author ?? plain(n.text).nonEmpty
            case (.media, "thumbnail"): if let u = n.attr("url")?.nonEmpty { thumbs.append((u, Int(n.attr("width") ?? "") ?? 0)) }
            case (.media, "content"): if isImage(n) { extra.append(n.attr("url")!) } else { collectMedia(n, &thumbs, &extra) }
            case (.media, "group"): collectMedia(n, &thumbs, &extra)
            case (.none, "enclosure"): if isImage(n) { extra.append(n.attr("url")!) }
            case (.itunes, "image"): if let u = n.attr("href")?.nonEmpty { extra.append(u) }
            default: break
            }
        }
        out.link = orig ?? link ?? (permalink ? out.guid.flatMap { isHTTP($0) ? $0 : nil } : nil)
        out.html = bodyHTML([encoded, atomContent, description])
        out.author = creator ?? author.map(cleanAuthor)
        out.rawDate = date ?? dcDate ?? updated
        out.published = [date, dcDate, updated].compactMap { $0 }.lazy.compactMap { FeedDate.parse($0, defaultOffset: offset) }.first
        out.images = thumbs.sorted { $0.1 > $1.1 }.map(\.0) + extra
        // The summary may contain images even when the body has none.
        if !encoded.trimmed.isEmpty, description.contains("<img"), !encoded.contains("<img") {
            out.images += HTMLText.extract(description).images
        }
        return out
    }

    private static func collectMedia(_ n: XNode, _ thumbs: inout [(String, Int)], _ extra: inout [String]) {
        for c in n.elements {
            if local(c) == "thumbnail", let u = c.attr("url")?.nonEmpty { thumbs.append((u, Int(c.attr("width") ?? "") ?? 0)) }
            if local(c) == "content", isImage(c) { extra.append(c.attr("url")!) }
        }
    }

    private static func isImage(_ n: XNode) -> Bool {
        guard let url = n.attr("url")?.nonEmpty else { return false }
        if n.attr("medium")?.lowercased() == "image" { return true }
        if let type = n.attr("type")?.lowercased().nonEmpty { return type.hasPrefix("image/") }
        let path = url.lowercased().split(separator: "?").first ?? ""
        return n.attr("medium") == nil && [".jpg", ".jpeg", ".png", ".gif", ".webp"].contains { path.hasSuffix($0) }
    }

    /// For “info@x.com (The Hacker News)”, keep only the name in parentheses.
    private static func cleanAuthor(_ s: String) -> String {
        s.contains("@") ? s.firstMatch(#"\(([^)]+)\)"#, group: 1) ?? s : s
    }

    // MARK: Atom

    private static func parseAtom(_ root: XNode) -> ParsedFeed {
        var feed = ParsedFeed(), feedAuthor: String?
        let zh = root.attr("lang")?.lowercased().hasPrefix("zh") ?? false
        let rootBase = root.attr("base")
        var entries: [XNode] = []
        for n in root.elements {
            switch local(n) {
            case "title": feed.title = atomTitle(n)
            case "link": if n.attr("rel") ?? "alternate" == "alternate", feed.siteURL == nil { feed.siteURL = n.attr("href")?.trimmed.nonEmpty }
            case "logo": feed.imageURL = n.text.trimmed.nonEmpty
            case "icon": if feed.imageURL == nil { feed.imageURL = n.text.trimmed.nonEmpty }
            case "author": feedAuthor = feedAuthor ?? personName(n)
            case "entry": entries.append(n)
            default: break
            }
        }
        feed.items = entries.map { e in
            var out = ParsedItem(), content = "", summary = "", updated: String?, published: String?, thumbs: [(String, Int)] = [], extra: [String] = []
            out.baseURL = e.attr("base") ?? rootBase
            for n in e.elements {
                switch (ns(n), local(n)) {
                case (.media, "thumbnail"): if let u = n.attr("url")?.nonEmpty { thumbs.append((u, Int(n.attr("width") ?? "") ?? 0)) }
                case (.media, "content"): if isImage(n) { extra.append(n.attr("url")!) } else { collectMedia(n, &thumbs, &extra) }
                case (.media, "group"):
                    collectMedia(n, &thumbs, &extra)
                    if summary.isEmpty { summary = n.elements.first { local($0) == "description" }?.text ?? "" }
                case (.media, _): break
                case (_, "id"): out.guid = n.text.trimmed.nonEmpty
                case (_, "title"): out.title = atomTitle(n)
                case (.feedburner, "origlink"): out.link = n.text.trimmed.nonEmpty
                case (_, "link"):
                    let rel = n.attr("rel") ?? "alternate"
                    if rel == "alternate", out.link == nil { out.link = n.attr("href")?.trimmed.nonEmpty }
                    if rel == "enclosure", n.attr("type")?.hasPrefix("image/") == true, let u = n.attr("href") { extra.append(u) }
                case (_, "content"):
                    content = atomText(n)
                    out.baseURL = n.attr("base") ?? out.baseURL
                case (_, "summary"): summary = atomText(n)
                case (_, "published"), (_, "issued"), (_, "created"): published = n.text.trimmed.nonEmpty
                case (_, "updated"), (_, "modified"): updated = n.text.trimmed.nonEmpty
                case (_, "author"): out.author = out.author ?? personName(n)
                case (_, "source"): out.author = out.author ?? n.elements.first { local($0) == "author" }.flatMap(personName)
                default: break
                }
            }
            out.author = out.author ?? feedAuthor
            out.html = bodyHTML([content, summary])
            out.rawDate = published ?? updated
            out.published = [published, updated].compactMap { $0 }.lazy.compactMap { FeedDate.parse($0, defaultOffset: zh ? 480 : 0) }.first
            out.images = thumbs.sorted { $0.1 > $1.1 }.map(\.0) + extra
            return out
        }
        return feed
    }

    private static func personName(_ n: XNode) -> String? {
        n.elements.first { local($0) == "name" }.flatMap { plain($0.text).nonEmpty }
    }

    /// Convert all Atom content to HTML.
    private static func atomText(_ n: XNode) -> String {
        switch n.attr("type")?.lowercased() ?? "text" {
        case "xhtml": n.elements.first.map(\.innerXML) ?? n.text
        case "text", "text/plain": n.elements.isEmpty ? HTMLText.escape(n.text) : n.innerXML
        default: n.elements.isEmpty ? n.text : n.innerXML
        }
    }

    /// Atom specifies the title type, so there's no need to guess whether “<” starts a tag.
    private static func atomTitle(_ n: XNode) -> String {
        switch n.attr("type")?.lowercased() {
        case "html", "text/html": HTMLText.extract(n.text).text
        default: HTMLText.collapse(n.text)
        }
    }

    // MARK: Shared helpers

    private static let inlineTag = try! NSRegularExpression(
        pattern: #"</?(?:b|i|em|strong|span|a|br|code|sub|sup|font|wbr|u|mark|small)(?:\s[^<>]*)?/?>"#, options: .caseInsensitive)

    /// Strip only inline formatting from titles. Security articles often use literal “<script>” in their titles.
    private static func plain(_ s: String) -> String {
        var t = s
        if t.contains("<") { t = inlineTag.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "") }
        if t.contains("&") { t = decodeEntities(t) }
        return HTMLText.collapse(t)
    }

    private static let entity = try! NSRegularExpression(pattern: "&(?:#[0-9]+|#x[0-9a-f]+|[a-z][a-z0-9]*);", options: .caseInsensitive)

    static func decodeEntities(_ s: String) -> String {
        var out = "", last = s.startIndex
        for m in entity.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            let r = Range(m.range, in: s)!
            out += s[last..<r.lowerBound]
            last = r.upperBound
            out += HTMLEntity.decode(String(s[r])) ?? String(s[r])
        }
        return out + s[last...]
    }

    private static func bodyHTML(_ candidates: [String]) -> String {
        guard let s = candidates.first(where: { !$0.trimmed.isEmpty }) else { return "" }
        if s.range(of: #"<[a-zA-Z!/][^>]*>"#, options: .regularExpression) != nil { return s }
        // Preserve plain-text line breaks with one paragraph per line. Avoid escaping existing entities twice.
        let hasEntities = entity.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        return s.split(whereSeparator: \.isNewline).map { String($0).trimmed }.filter { !$0.isEmpty }
            .map { "<p>\(hasEntities ? $0.replacingOccurrences(of: "<", with: "&lt;") : HTMLText.escape($0))</p>" }.joined()
    }

    static func isHTTP(_ s: String) -> Bool {
        let l = s.prefix(8).lowercased()
        return l.hasPrefix("http://") || l.hasPrefix("https://")
    }

    // MARK: JSON Feed

    private static func parseJSON(_ text: String) throws -> ParsedFeed {
        guard let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              (o["version"] as? String)?.contains("jsonfeed.org") == true || o["items"] is [Any] else { throw FeedParseError.unknown }
        func author(_ d: [String: Any]) -> String? {
            let list = d["authors"] as? [[String: Any]] ?? [d["author"] as? [String: Any]].compactMap { $0 }
            return list.compactMap { ($0["name"] as? String)?.trimmed.nonEmpty }.joined(separator: ", ").nonEmpty
        }
        var feed = ParsedFeed()
        feed.title = plain(o["title"] as? String ?? "")
        feed.siteURL = (o["home_page_url"] as? String)?.nonEmpty
        feed.imageURL = (o["icon"] as? String ?? o["favicon"] as? String)?.nonEmpty
        feed.expired = o["expired"] as? Bool ?? false
        let shared = author(o), zh = (o["language"] as? String)?.lowercased().hasPrefix("zh") ?? false
        feed.items = (o["items"] as? [[String: Any]] ?? []).compactMap { d in
            // The specification requires discarding entries without an ID.
            guard let id = (d["id"] as? String)?.nonEmpty ?? (d["id"] as? NSNumber)?.stringValue else { return nil }
            var out = ParsedItem()
            out.guid = id
            out.link = (d["url"] as? String ?? d["external_url"] as? String)?.nonEmpty
            out.title = plain(d["title"] as? String ?? "")
            out.author = author(d) ?? shared
            let text = (d["content_text"] as? String ?? d["summary"] as? String).map(HTMLText.escape) ?? ""
            out.html = (d["content_html"] as? String)?.nonEmpty ?? bodyHTML([text])
            out.rawDate = d["date_published"] as? String ?? d["date_modified"] as? String
            out.published = out.rawDate.flatMap { FeedDate.parse($0, defaultOffset: zh ? 480 : 0) }
            out.images = [d["image"], d["banner_image"]].compactMap { ($0 as? String)?.nonEmpty }
            return out
        }
        return feed
    }
}
