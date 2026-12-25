import CryptoKit
import Foundation

/// 判断两次抓取到的是不是同一篇文章。很多源没有 guid，因此链接兜底是常见情况。
enum Identity {
    struct Key {
        var identity: String
        var link: String?
        /// 没有 guid 时的另一种标识：同一链接在两次抓取中可能一次唯一、一次不唯一。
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
            // 多篇文章共用一个链接，或链接就是首页时，链接不能区分文章。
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

    /// 仅用于比较。除跟踪参数外，其余查询参数全部保留。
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
