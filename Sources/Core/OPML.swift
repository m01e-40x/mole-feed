import Foundation

struct OPMLFeed: Hashable, Sendable {
    var url: String
    var title: String
    var siteURL: String?
    var folders: [String] = []
}

struct OPMLResult: Sendable {
    var feeds: [OPMLFeed] = []
    var folderNames: [String] = []
    var invalid: [String] = []
}

enum OPML {
    enum Failure: Error, LocalizedError {
        case notOPML
        var errorDescription: String? { "This file is not a valid OPML file." }
    }

    static func parse(_ data: Data) throws -> OPMLResult {
        guard let doc = XMLDocument(TextDecoding.decode(data, httpCharset: nil)), doc.root.name.lowercased() == "opml",
              let body = doc.root.elements.first(where: { $0.name.lowercased() == "body" }) else { throw Failure.notOPML }
        var out = OPMLResult(), index: [String: Int] = [:]
        func visit(_ n: XNode, _ path: [String]) {
            guard n.name.lowercased() == "outline" else { return }
            let name = (n.attr("title")?.trimmed.nonEmpty ?? n.attr("text")?.trimmed.nonEmpty) ?? ""
            if let raw = n.attr("xmlUrl")?.trimmed {
                guard let url = FeedURL.clean(raw) else { out.invalid.append(name.nonEmpty ?? raw); return }
                // 多层文件夹合并为一层：“父 / 子”。
                let folder = path.joined(separator: " / ").nonEmpty
                if let i = index[FeedURL.key(url)] {
                    // 同一个源出现在多个文件夹：保留一个订阅和全部归属。
                    if let folder, !out.feeds[i].folders.contains(folder) { out.feeds[i].folders.append(folder) }
                } else {
                    index[FeedURL.key(url)] = out.feeds.count
                    out.feeds.append(OPMLFeed(url: url, title: name.nonEmpty ?? URL(string: url)?.host() ?? url,
                                              siteURL: n.attr("htmlUrl")?.trimmed.nonEmpty, folders: folder.map { [$0] } ?? []))
                }
                if let folder, !out.folderNames.contains(folder) { out.folderNames.append(folder) }
            } else {
                let next = path.count < 8 && !name.isEmpty ? path + [name] : path
                n.elements.forEach { visit($0, next) }
            }
        }
        body.elements.forEach { visit($0, []) }
        return out
    }

    static func export(_ subs: Subscriptions) -> String {
        func line(_ f: Feed, _ indent: String) -> String {
            let name = HTMLText.escape(f.name)
            let site = f.siteURL.map { " htmlUrl=\"\(HTMLText.escape($0))\"" } ?? ""
            return "\(indent)<outline type=\"rss\" text=\"\(name)\" title=\"\(name)\" xmlUrl=\"\(HTMLText.escape(f.url))\"\(site)/>\n"
        }
        var s = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head><title>MoleFeed Subscriptions</title></head>\n  <body>\n"
        for folder in subs.folders {
            let name = HTMLText.escape(folder.name)
            s += "    <outline text=\"\(name)\" title=\"\(name)\">\n"
            s += folder.feedIDs.compactMap { subs.feeds[$0] }.map { line($0, "      ") }.joined()
            s += "    </outline>\n"
        }
        s += subs.looseFeedIDs.compactMap { subs.feeds[$0] }.map { line($0, "    ") }.joined()
        return s + "  </body>\n</opml>\n"
    }
}

enum FeedURL {
    /// 整理用户输入或文件中的地址；不是 http(s) 时返回 nil。
    static func clean(_ input: String) -> String? {
        var s = input.trimmed
        for p in ["feed://", "feed:"] where s.lowercased().hasPrefix(p) {
            s = String(s.dropFirst(p.count))
            if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        }
        if !s.contains("://") { s = "https://" + s }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = u.host(), !host.isEmpty else { return nil }
        return u.absoluteString
    }

    /// 只用于判断两个地址是否相同。
    static func key(_ url: String) -> String {
        guard var c = URLComponents(string: url) else { return url }
        c.scheme = nil
        c.host = c.host?.lowercased()
        c.fragment = nil
        if c.port == 80 || c.port == 443 { c.port = nil }
        if c.path.hasSuffix("/") { c.path.removeLast() }
        return c.string ?? url
    }
}
