import Foundation

/// Search by hostname only. Match paths locally, both in the index and in the downloaded feed.
enum FeedDirectory {
    /// Follow Sources creates a new finder for each search. Share only the retry deadline.
    actor Cooldown {
        static let shared = Cooldown()
        private var until: Date?

        func check(now: Date = Date()) throws {
            if let until, until > now { throw DiscoveryError.directoryRateLimited(until) }
            until = nil
        }

        func pause(retryAfter: String?, now: Date = Date()) -> Date {
            let value = retryAfter?.trimmed ?? ""
            let deadline: Date
            if let seconds = UInt32(value) {
                deadline = now.addingTimeInterval(TimeInterval(seconds))
            } else if let timestamp = FeedDate.parse(value) {
                deadline = Date(timeIntervalSince1970: TimeInterval(timestamp))
            } else {
                deadline = now.addingTimeInterval(60)
            }
            // A late response must never shorten a pause set by another request.
            let resume = max(until ?? now, deadline)
            until = resume
            return resume
        }
    }

    private struct Response: Decodable {
        struct Entry: Decodable {
            let website: String?
            let feedId: String?
        }
        let results: [Entry]
    }

    static func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.user == nil, url.password == nil, url.port == nil || url.port == (scheme == "https" ? 443 : 80),
              let host = url.host()?.lowercased(), host.contains("."), !host.contains(":"),
              let suffix = host.split(separator: ".").last, suffix.first?.isLetter == true else { return false }
        return !["localhost", "local", "lan", "internal", "intranet", "home", "corp", "arpa",
                 "test", "invalid", "example", "onion"].contains(String(suffix))
    }

    static func query(for page: URL) -> String? {
        guard accepts(page), let host = page.host(),
              var parts = URLComponents(string: "https://cloud.feedly.com/v3/search/feeds") else { return nil }
        parts.queryItems = [URLQueryItem(name: "query", value: host), URLQueryItem(name: "count", value: "20")]
        return parts.string
    }

    static func matches(_ website: String?, page: URL) -> Bool {
        guard let website, let site = URL(string: website), accepts(site),
              site.host()?.lowercased() == page.host()?.lowercased() else { return false }
        func path(_ url: URL) -> String {
            let value = url.path(percentEncoded: true)
            return value.hasSuffix("/") ? String(value.dropLast()) : value
        }
        return path(site) == path(page)
    }

    static func candidates(_ data: Data, page: URL) throws -> [String] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        var urls: [String] = []
        for entry in response.results {
            guard matches(entry.website, page: page), let id = entry.feedId, id.hasPrefix("feed/"),
                  let url = URL(string: String(id.dropFirst(5))), accepts(url),
                  url.fragment == nil, !urls.contains(url.absoluteString) else { continue }
            urls.append(url.absoluteString)
            if urls.count == 3 { break }
        }
        return urls
    }
}
