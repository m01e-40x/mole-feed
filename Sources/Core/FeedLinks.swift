import Foundation

extension FeedDiscovery {
    private static let feedTypes: Set<String> = [
        "application/rss+xml", "application/atom+xml", "application/feed+json", "application/rdf+xml"
    ]

    private enum Priority: CaseIterable {
        case declared, labeled, path, comments
    }

    /// Prefer explicit feed types over button labels and path guesses. Validate every candidate before showing it.
    static func links(_ html: String, base: URL, linkHeader: String? = nil) -> [String] {
        var buckets: [Priority: [String]] = [:]
        let limit = 6
        func add(_ url: URL, type: String?, label: String, anchor: Bool) {
            let mime = type?.components(separatedBy: ";").first?.trimmed.lowercased() ?? ""
            var rank: Priority
            if feedTypes.contains(mime) { rank = .declared }
            else if anchor && isFeedLabel(label) { rank = .labeled }
            else if anchor && looksLikeFeedURL(url, page: base) { rank = .path }
            else { return }
            if label.lowercased().contains("comment") || url.path.lowercased().contains("comment") {
                rank = .comments
            }
            guard let clean = candidate(url, page: base), buckets[rank, default: []].count < limit,
                  !buckets[rank, default: []].contains(clean) else { return }
            buckets[rank, default: []].append(clean)
        }

        // HTTP Link targets resolve against the response URL, independently of the HTML base.
        if let linkHeader {
            for field in linkHeader.split(separator: "<").dropFirst() {
                guard let end = field.firstIndex(of: ">"),
                      let url = URL(string: String(field[..<end]), relativeTo: base)?.absoluteURL else { continue }
                let params = String(field[field.index(after: end)...])
                let type = params.firstMatch(#";\s*type\s*=\s*["']?([^;,'"\s]+)"#, group: 1)
                add(url, type: type, label: params, anchor: false)
            }
        }

        if let doc = HTMLDocument(html) {
            var documentBase: URL?
            doc.walk { node in
                guard node.isElement else { return false }
                let name = node.name.lowercased()
                guard ["base", "link", "a"].contains(name), let href = node.attr("href")?.trimmed.nonEmpty,
                      !href.hasPrefix("#"), let url = URL(string: href, relativeTo: documentBase ?? base)?.absoluteURL else { return true }
                if name == "base" {
                    if documentBase == nil { documentBase = url }
                    return true
                }
                var hints = [node.attr("title"), node.attr("aria-label")]
                if name == "a" {
                    hints += [node.attr("class"), node.attr("id"), String(node.text.prefix(120))]
                    for child in node.elements.prefix(3) {
                        hints += [child.attr("alt"), child.attr("aria-label"), child.attr("class")]
                    }
                }
                add(url, type: node.attr("type"), label: hints.compactMap { $0 }.joined(separator: " "), anchor: name == "a")
                return true
            }
        }
        var seen: Set<String> = []
        let ranked = Priority.allCases.flatMap { buckets[$0] ?? [] }
        return Array(ranked.filter { seen.insert($0).inserted }.prefix(limit))
    }

    private static func looksLikeFeedURL(_ url: URL, page: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if ["rss.xml", "atom.xml", "feed.xml", "feed.json"].contains(name) ||
            name.hasSuffix(".rss") || name.hasSuffix(".atom") { return true }
        // Bare names such as "feed" are ambiguous on external sites.
        guard url.host() == page.host() else { return false }
        if commonPaths.contains(name) || name == "atom" { return true }
        guard url.query != nil, let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems else { return false }
        return items.contains { ["feed", "format", "output"].contains($0.name.lowercased()) &&
            ["rss", "rss2", "atom"].contains($0.value?.lowercased() ?? "") }
    }

    private static func isFeedLabel(_ label: String) -> Bool {
        let words = label.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.contains("rss") || words.contains("rss2") || words.contains("atom") ||
            (words.contains("json") && words.contains("feed"))
    }

    private static func candidate(_ url: URL, page: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.user == nil, parts.password == nil, let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        // Allow a local feed server entered by the user, but avoid following hints to unrelated local addresses.
        if host != page.host()?.lowercased() {
            let domain = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard domain.contains("."), !domain.hasSuffix(".local"), !domain.hasSuffix(".localhost"),
                  !domain.contains(":"), domain.last?.isLetter == true else { return nil }
        }
        parts.fragment = nil
        return parts.string
    }
}
