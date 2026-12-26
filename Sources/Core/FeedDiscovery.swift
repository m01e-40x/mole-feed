import Foundation

struct DiscoveredFeed: Identifiable, Hashable, Sendable {
    var id: String { url }
    var url: String
    var title: String
    var siteURL: String?
    var latest: [String]
    var foundViaDirectory = false
    var weChatPreview: ParsedFeed?
    var localWeChatMatch = false
}

enum DiscoveryError: Error, LocalizedError {
    case badAddress, unreachable(String), noFeed, needsLogin, directoryUnavailable
    case directoryRateLimited(Date)
    var errorDescription: String? {
        switch self {
        case .badAddress: "Enter a website or feed address, such as example.com."
        case .unreachable(let why): "MoleFeed couldn't open this address. \(why)"
        case .noFeed: "Couldn’t find a feed automatically. Try pasting a direct feed URL."
        case .needsLogin: "This website requires a login or blocks feed readers."
        case .directoryUnavailable: "No feed found on the page. Feedly search is unavailable. Try a direct feed URL."
        case .directoryRateLimited(let until):
            "Feedly has limited searches. Try again after \(until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .standard)) or paste a direct feed URL."
        }
    }
}

/// Discover feeds from a website URL.
struct FeedDiscovery: Sendable {
    let http: HTTPClient
    var cooldown: FeedDirectory.Cooldown = .shared

    func find(_ input: String, useDirectory: Bool = true) async throws -> [DiscoveredFeed] {
        try Task.checkCancellation()
        guard let url = FeedURL.clean(input) else { throw DiscoveryError.badAddress }
        let reply: HTTPReply
        do { reply = try await load(url) } catch {
            try Task.checkCancellation()
            // If the user omits the scheme, try HTTPS first and fall back to HTTP.
            guard !input.contains("://"), url.hasPrefix("https://"), let r = try? await load("http://" + url.dropFirst(8)) else {
                throw DiscoveryError.unreachable(error.localizedDescription)
            }
            reply = r
        }
        try Task.checkCancellation()
        if [401, 403].contains(reply.status) { throw DiscoveryError.needsLogin }
        guard reply.status < 400 else { throw DiscoveryError.unreachable("The server returned an error (\(reply.status)).") }
        if let f = preview(reply, url) { return [f] }

        let html = TextDecoding.decode(reply.data, httpCharset: reply.charset)
        let page = reply.finalURL
        let advertised = Self.links(html, base: page, linkHeader: reply.header("link"))
        var tried: Set<String> = [url, page.absoluteString]
        let candidates = advertised.filter { tried.insert($0).inserted }
        let feeds = try await validate(candidates, firstOnly: false)
        if !feeds.isEmpty { return feeds }

        // A page may advertise a broken feed. Still try the blog directory before the site root.
        for directory in Self.directories(page) {
            let guesses = Self.commonPaths.map { directory.appendingPathComponent($0).absoluteString }
            let matches = try await validate(guesses.filter { tried.insert($0).inserted }, firstOnly: true)
            if !matches.isEmpty { return matches }
        }
        if useDirectory, let original = URL(string: url), FeedDirectory.accepts(original),
           let feed = try await searchDirectory(page: page, excluding: tried, fetch: loadDirectoryURL) {
            return [feed]
        }
        throw DiscoveryError.noFeed
    }

    private func loadDirectoryURL(_ url: String) async throws -> HTTPReply {
        try await http.get(url, limit: Tuning.pageSizeLimit * 4, timeout: 10,
                           allowRedirect: { FeedDirectory.accepts($0) })
    }

    func searchDirectory(page: URL, excluding tried: Set<String>,
                         fetch: (String) async throws -> HTTPReply) async throws -> DiscoveredFeed? {
        guard let query = FeedDirectory.query(for: page) else { return nil }
        try await cooldown.check()
        try Task.checkCancellation()
        let candidates: [String]
        do {
            let response = try await fetch(query)
            if response.status == 429 {
                let until = await cooldown.pause(retryAfter: response.header("retry-after"))
                throw DiscoveryError.directoryRateLimited(until)
            }
            guard response.status == 200 else { throw DiscoveryError.directoryUnavailable }
            candidates = try FeedDirectory.candidates(response.data, page: page)
        } catch let error as DiscoveryError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw DiscoveryError.directoryUnavailable
        }
        for url in candidates where !tried.contains(url) {
            try Task.checkCancellation()
            guard let response = try? await fetch(url),
                  response.status == 200, var feed = preview(response, url),
                  FeedDirectory.matches(feed.siteURL, page: page) else { continue }
            feed.foundViaDirectory = true
            return feed
        }
        try Task.checkCancellation()
        return nil
    }

    static let commonPaths = ["feed", "rss", "rss.xml", "atom.xml", "feed.xml", "index.xml", "feed.json"]

    private static func directories(_ page: URL) -> [URL] {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: true) else { return [] }
        parts.query = nil
        parts.fragment = nil
        guard var directory = parts.url else { return [] }
        if !directory.hasDirectoryPath && !directory.pathExtension.isEmpty {
            directory.deleteLastPathComponent()
        }
        parts.path = "/"
        guard let root = parts.url, !directory.path.isEmpty, directory.path != "/" else { return [directory] }
        return [directory, root]
    }

    // Probe two URLs at a time, keeping the page's priority order regardless of response times.
    private func validate(_ urls: [String], firstOnly: Bool) async throws -> [DiscoveredFeed] {
        var found: [DiscoveredFeed] = []
        for i in stride(from: 0, to: urls.count, by: 2) {
            try Task.checkCancellation()
            async let second = probe(i + 1 < urls.count ? urls[i + 1] : nil)
            let first = await probe(urls[i])
            try Task.checkCancellation()
            if firstOnly, let first { return [first] }
            let other = await second
            try Task.checkCancellation()
            for case let feed? in [first, other] where !found.contains(where: { $0.url == feed.url }) {
                found.append(feed)
            }
            if firstOnly && !found.isEmpty { return found }
        }
        return found
    }

    private func probe(_ url: String?) async -> DiscoveredFeed? {
        guard let url, let r = try? await http.get(url, limit: Tuning.pageSizeLimit * 4, timeout: 6),
              r.status == 200 else { return nil }
        return preview(r, url)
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
