import CryptoKit
import Foundation

/// Match articles across fetches. Many feeds omit GUIDs, so links are a common fallback.
enum Identity {
    struct Key {
        var identity: String
        var link: String?
        /// An alternate identifier for missing GUIDs. A link may be unique in one fetch and shared in the next.
        var alternate: String?
    }

    static func sha(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }

    static func keys(_ items: [ParsedItem], links: [String?], siteURL: String?) -> [Key] {
        var guidLinks: [String: Set<String>] = [:], linkCount: [String: Int] = [:]
        let normalized = links.map { $0.flatMap(normalize) }
        for (item, link) in zip(items, normalized) {
            if let g = item.guid { guidLinks[g, default: []].insert(link ?? "") }
            if let link { linkCount[link, default: 0] += 1 }
        }
        let home = siteURL.flatMap(normalize)
        return zip(items, normalized).map { item, link in
            // Shared links and home page URLs cannot distinguish articles.
            let usable = link.flatMap { linkCount[$0]! == 1 && $0 != home ? $0 : nil }
            if let g = item.guid {
                let shared = guidLinks[g]!.count > 1
                return Key(identity: shared ? "g:\(g)|\(link ?? "")" : "g:\(g)", link: usable)
            }
            let digest = "h:" + sha("\(item.title)\u{1}\(item.rawDate ?? "")\u{1}\(item.html.prefix(1000))").map { String(format: "%02x", $0) }.joined()
            if let usable { return Key(identity: "l:\(usable)", link: usable, alternate: digest) }
            return Key(identity: digest, link: nil, alternate: link.flatMap { $0 != home ? "l:\($0)" : nil })
        }
    }

    /// For comparison only. Preserve all query parameters except tracking parameters.
    static func normalize(_ url: String) -> String? {
        guard var c = URLComponents(string: url), let host = c.host?.lowercased() else { return nil }
        c.scheme = nil
        c.host = host
        if c.port == 80 || c.port == 443 { c.port = nil }
        if let f = c.fragment, !f.hasPrefix("!"), !f.hasPrefix("/") { c.fragment = nil }
        if let q = c.queryItems {
            var kept = q.filter { !$0.name.lowercased().hasPrefix("utm_") }
            if host == "mp.weixin.qq.com", c.path == "/s" {
                let ids = kept.filter { ["__biz", "mid", "idx"].contains($0.name) }
                if ids.count == 3 { kept = ids.sorted { $0.name < $1.name } }
            }
            c.queryItems = kept.isEmpty ? nil : kept
        }
        if c.path.count > 1, c.path.hasSuffix("/") { c.path.removeLast() }
        return c.string
    }
}
