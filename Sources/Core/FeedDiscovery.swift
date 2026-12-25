import Foundation

struct DiscoveredFeed: Identifiable, Hashable, Sendable {
    var id: String { url }
    var url: String
    var title: String
    var siteURL: String?
    var latest: [String]
}

enum DiscoveryError: Error, LocalizedError {
    case badAddress, unreachable(String), noFeed, needsLogin
    var errorDescription: String? {
        switch self {
        case .badAddress: "Enter a website or feed address, such as example.com."
        case .unreachable(let why): "MoleFeed couldn't open this address. \(why)"
        case .noFeed: "No feed was found on this website."
        case .needsLogin: "This website requires a login or blocks feed readers."
        }
    }
}

/// Discover feeds from a website URL.
struct FeedDiscovery: Sendable {
    let http: HTTPClient

    func find(_ input: String) async throws -> [DiscoveredFeed] {
        guard let url = FeedURL.clean(input) else { throw DiscoveryError.badAddress }
        let reply: HTTPReply
        do { reply = try await load(url) } catch {
            // If the user omits the scheme, try HTTPS first and fall back to HTTP.
            guard !input.contains("://"), url.hasPrefix("https://"), let r = try? await load("http://" + url.dropFirst(8)) else {
                throw DiscoveryError.unreachable(error.localizedDescription)
            }
            reply = r
        }
        if [401, 403].contains(reply.status) { throw DiscoveryError.needsLogin }
        guard reply.status < 400 else { throw DiscoveryError.unreachable("The server returned an error (\(reply.status)).") }
        if let f = preview(reply, url) { return [f] }

        let html = TextDecoding.decode(reply.data, httpCharset: reply.charset)
        var candidates = Self.links(html, base: reply.finalURL)
        if candidates.isEmpty {
            candidates = ["/feed", "/rss", "/rss.xml", "/atom.xml", "/feed.xml", "/index.xml"].compactMap { URL(string: $0, relativeTo: reply.finalURL)?.absoluteString }
            for c in candidates { if let r = try? await load(c), r.status == 200, let f = preview(r, c) { return [f] } }
            throw DiscoveryError.noFeed
        }
        var found: [DiscoveredFeed] = []
        for c in candidates.prefix(6) {
            if let r = try? await load(c), r.status == 200, let f = preview(r, c), !found.contains(where: { $0.url == f.url }) { found.append(f) }
        }
        if found.isEmpty { throw DiscoveryError.noFeed }
        return found
    }

    private func load(_ url: String) async throws -> HTTPReply { try await http.get(url, limit: Tuning.pageSizeLimit * 4) }

    private func preview(_ r: HTTPReply, _ requested: String) -> DiscoveredFeed? {
        guard let p = try? FeedParser.parse(r.data, charset: r.charset), !p.items.isEmpty || !p.title.isEmpty else { return nil }
        // Temporary redirect targets can expire. Update the URL only for permanent redirects.
        let url = r.redirects.allSatisfy { $0 == 301 || $0 == 308 } ? r.finalURL.absoluteString : requested
        return DiscoveredFeed(url: url, title: p.title.nonEmpty ?? r.finalURL.host() ?? url,
                              siteURL: p.siteURL.flatMap { URL(string: $0, relativeTo: r.finalURL)?.absoluteString },
                              latest: p.items.prefix(3).map { $0.title.nonEmpty ?? "Untitled" })
    }

    /// Feeds advertised by the page, with comment feeds last.
    static func links(_ html: String, base: URL) -> [String] {
        guard let doc = HTMLDocument(html) else { return [] }
        var declared: [(String, Bool)] = [], anchors: [String] = []
        doc.walk { n in
            guard n.isElement else { return false }
            let name = n.name.lowercased()
            guard name == "link" || name == "a", let href = n.attr("href")?.trimmed.nonEmpty,
                  let u = URL(string: href, relativeTo: base)?.absoluteURL, ["http", "https"].contains(u.scheme?.lowercased()) else { return true }
            if name == "link" {
                let type = n.attr("type")?.lowercased() ?? ""
                if ["application/rss+xml", "application/atom+xml", "application/feed+json", "application/rdf+xml"].contains(where: type.hasPrefix) {
                    declared.append((u.absoluteString, ("\(n.attr("title") ?? "") \(href)").lowercased().contains("comment")))
                }
            } else if u.host() == base.host(), anchors.count < 6,
                      ["rss", "feed", "atom", "rss.xml", "atom.xml", "feed.xml", "index.xml"].contains(u.lastPathComponent.lowercased()) {
                if !anchors.contains(u.absoluteString) { anchors.append(u.absoluteString) }
            }
            return true
        }
        let list = declared.filter { !$0.1 }.map(\.0) + declared.filter(\.1).map(\.0)
        return list.isEmpty ? anchors : list
    }

    /// Site icon URLs in priority order.
    static func icons(_ html: String, base: URL) -> [String] {
        guard let doc = HTMLDocument(html) else { return [] }
        var out: [(String, Int)] = []
        doc.walk { n in
            guard n.isElement else { return false }
            if n.name.lowercased() == "body" { return false }
            if n.name.lowercased() == "link", let rel = n.attr("rel")?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
               let href = n.attr("href")?.trimmed.nonEmpty, !href.hasPrefix("data:"), !href.lowercased().hasSuffix(".svg"),
               let u = URL(string: href, relativeTo: base)?.absoluteURL {
                out.append((u.absoluteString, rel.contains("apple") ? 2 : 1))
            }
            return true
        }
        return out.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
