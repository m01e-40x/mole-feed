import WebKit

/// The app has its own WebKit data store. The browser manages sign-in and cookies.
@MainActor
final class WeReadBrowser: NSObject, WKNavigationDelegate {
    static let shared = WeReadBrowser()
    private static let home = URL(string: "https://weread.qq.com/")!
    private let web = WKWebView()
    private var window: NSWindow?
    private var fetching = false
    private var nextRequest = Date.distantPast
    private var readerLinks: [String: URL] = [:]

    private override init() {
        super.init()
        web.navigationDelegate = self
    }

    private func panel() -> NSWindow {
        if let window { return window }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 680),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "WeRead — weread.qq.com"
        panel.isReleasedWhenClosed = false
        panel.contentView = web
        panel.center()
        window = panel
        return panel
    }

    /// Bring the WeRead window forward without leaving the current page.
    func showWindow() { panel().makeKeyAndOrderFront(nil) }

    func showLogin() {
        panel().makeKeyAndOrderFront(nil)
        readerLinks.removeAll()
        web.load(URLRequest(url: Self.home))
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                             decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else { return decisionHandler(.allow) }
        guard let url = action.request.url, url.scheme == "https", url.host == "weread.qq.com",
              url.port == nil, url.user == nil, url.password == nil else { return decisionHandler(.cancel) }
        decisionHandler(.allow)
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { _ = webView.reload() }
    }

    /// WeRead gives each WeChat Official Account a reader page whose path ends with a per-session hash.
    nonisolated static func readerLink(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme == "https", url.host?.lowercased() == "weread.qq.com",
              url.port == nil, url.user == nil, url.password == nil,
              url.path.firstMatch(#"\A/web/mp/reader/[A-Za-z0-9_-]{8,128}\z"#) != nil else { return nil }
        return url
    }

    private func waitForLoad(prefix: String) async throws {
        for _ in 0..<150 {
            if !web.isLoading, let url = web.url, url.host == Self.home.host, url.absoluteString.hasPrefix(prefix) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw WeReadFailure.unavailable
    }

    private func openReaderPage(_ link: URL) async throws {
        web.load(URLRequest(url: link, timeoutInterval: 12))
        for _ in 0..<150 {
            if !web.isLoading, web.url?.path == link.path { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard web.url?.path == link.path else { throw WeReadFailure.unavailable }
        // Let the reader page's own scripts initialize before asking for its article list.
        try await Task.sleep(for: .milliseconds(600))
    }

    private func callAsync(_ script: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    /// WeRead's homepage scripts set the session cookie `wr_gid`. Wait briefly for them to run.
    private func waitForSession() async {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let value = try? await callAsync("return document.cookie;"),
               let cookie = value as? String, cookie.contains("wr_gid=") { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private func readerLink(for account: WeReadAccount) async -> URL? {
        if let cached = readerLinks[account.bookID] { return cached }
        let script = """
        if (location.origin !== 'https://weread.qq.com') return null;
        const r = await fetch('/web/book/info?bookId=' + encodeURIComponent(book), {credentials:'same-origin',
            cache:'no-store', signal:AbortSignal.timeout(15000)});
        if (!r.ok) return null;
        const j = await r.json();
        return j && typeof j.readerLink === 'string' ? j.readerLink : null;
        """
        guard let value = try? await callAsync(script, ["book": account.bookID]),
              let raw = value as? String, let link = Self.readerLink(raw) else { return nil }
        readerLinks[account.bookID] = link
        return link
    }

    private func isVerification(_ reply: WeReadResponse) -> Bool {
        guard reply.status == 200,
              let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any] else { return false }
        let value = json["errCode"] ?? json["errcode"]
        return Int(String(describing: value ?? "")) == -2041
    }

    func load(_ account: WeReadAccount, route: WeReadClient.Route) async throws -> WeReadResponse {
        guard !fetching else { throw WeReadFailure.busy }
        fetching = true
        defer { fetching = false }
        if web.url == nil { web.load(URLRequest(url: Self.home, timeoutInterval: 12)) }
        try await waitForLoad(prefix: "https://weread.qq.com/")
        await waitForSession()
        let delay = nextRequest.timeIntervalSinceNow
        if delay > 5 { throw WeReadFailure.limited }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        try Task.checkCancellation()
        // WeRead only serves article lists and article pages from the account's reader page.
        switch route {
        case .list, .content:
            if let link = await readerLink(for: account), web.url?.path != link.path { try await openReaderPage(link) }
        case .latest:
            break
        }
        // Only request first-party metadata. WebKit handles the login session.
        let script: String
        let arguments: [String: Any]
        switch route {
        case .latest, .list:
            let offset: Int
            if case .list(let start) = route { offset = start } else { offset = -1 }
            script = """
            if (location.origin !== 'https://weread.qq.com') return null;
            const url = new URL(start < 0 ? '/api/mp/cover' : '/web/mp/articles', location.origin);
            url.searchParams.set('bookId', book);
            if (start >= 0) url.searchParams.set('offset', start);
            const response = await fetch(url, {credentials:'same-origin', redirect:'error',
                cache:'no-store', signal:AbortSignal.timeout(15000)});
            if (!response.ok) return {status:response.status, body:''};
            if (!response.body) return null;
            const reader = response.body.getReader(), decoder = new TextDecoder();
            let size = 0, body = '';
            while (true) {
                const {done, value} = await reader.read();
                if (done) break;
                size += value.byteLength;
                if (size > limit) { await reader.cancel(); return null; }
                body += decoder.decode(value, {stream:true});
            }
            return {status:response.status, body:body + decoder.decode()};
            """
            arguments = ["book": account.bookID, "start": offset, "limit": Tuning.pageSizeLimit]
        case .content(let reviewId):
            script = """
            if (location.origin !== 'https://weread.qq.com') return null;
            const response = await fetch('/web/mp/content?reviewId=' + encodeURIComponent(review), {credentials:'same-origin',
                redirect:'error', cache:'no-store', signal:AbortSignal.timeout(15000)});
            if (!response.ok || !response.body) return {status:response.status, body:''};
            const reader = response.body.getReader(), decoder = new TextDecoder();
            const pattern = /property="og:url"\\s+content="([^"]+)"/;
            let text = '', size = 0, link = '';
            while (size < limit) {
                const {done, value} = await reader.read();
                if (done) break;
                size += value.byteLength;
                text += decoder.decode(value, {stream:true});
                const match = text.match(pattern);
                if (match) { link = match[1].replace(/&amp;/g, '&'); await reader.cancel(); break; }
            }
            if (!link) text += decoder.decode();
            return {status:response.status, body: link || text.slice(0, 300)};
            """
            arguments = ["review": reviewId, "limit": 256 * 1024]
        }
        let response: WeReadResponse = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let object = value as? [String: Any],
                      let status = object["status"] as? Int, let body = object["body"] as? String else {
                    continuation.resume(throwing: WeReadFailure.unexpected)
                    return
                }
                continuation.resume(returning: WeReadResponse(status: status, data: Data(body.utf8)))
            }
        }
        switch route {
        case .list, .content:
            if isVerification(response) {
                // The reader page shows WeRead's captcha. Let the user finish it there.
                showWindow()
                throw WeReadFailure.verification
            }
        case .latest:
            break
        }
        if response.status == 429 {
            nextRequest = Date().addingTimeInterval(3600)
        } else {
            // Article pages are more heavily rate-limited than metadata requests.
            if case .content = route { nextRequest = Date().addingTimeInterval(2) } else { nextRequest = Date().addingTimeInterval(1.5) }
        }
        return response
    }
}

extension WeReadClient {
    static let live = WeReadClient { account, route in
        try await WeReadBrowser.shared.load(account, route: route)
    }

    func discover(_ input: String, http: HTTPClient, history: Bool, reader: Reader? = nil) async throws -> DiscoveredFeed {
        try Task.checkCancellation()
        let account: WeReadAccount
        var collection: WeChatCollection?
        var sourceLink: String?, sourceGUID: String?
        switch try WeReadAccount.parse(input) {
        case .account(let identified):
            account = identified
            // Drop sharing parameters before looking for a collection on a signed public long link.
            if !history, let article = try? WeChatArticle(publisher: identified.bookID, title: "Post",
                                                         link: input.trimmed, accountID: identified.biz),
               let link = article.item.link, link.contains("&sn="),
               let page = try? await WeReadAccount.resolveArticle(link, http: http), page.account == account {
                collection = page.collection
            }
        case .shortLink(let link):
            if !history, let key = Identity.normalize(link), let match = try await reader?.weReadMatch(linkKey: key) {
                return match
            }
            try Task.checkCancellation()
            sourceLink = link
            (account, collection, sourceGUID) = try await WeReadAccount.resolveArticle(link, http: http)
        }
        try Task.checkCancellation()
        let useHistory = input.trimmed.hasPrefix(WeReadAccount.prefix) ? input.trimmed == account.key : history
        var storedLinks: [String: String] = [:]
        if useHistory, let reader, let stored = try? await reader.recentWeChatLinks(account) { storedLinks = stored }
        var feed = try await useHistory ? fetch(account, links: storedLinks) : latest(account)
        if !useHistory, let collection {
            let equivalent = feed.items.first?.link == sourceLink ? sourceGUID : nil
            feed = try await collection.supplement(feed, http: http, equivalent: equivalent)
        }
        var notes = [feed.note].compactMap { $0 }
        if useHistory { notes.append("WeRead history · \(feed.items.count) articles") }
        if feed.weChatAlbum != nil { notes.append("Latest post and collection · \(feed.items.count) articles") }
        if !useHistory && collection == nil && feed.items.count == 1 {
            notes.append("Latest post only. Try WeRead history or an article in a public collection.")
        }
        return DiscoveredFeed(url: useHistory ? account.key : account.latestKey, title: feed.title, siteURL: nil,
                              latest: notes + feed.items.prefix(3).map(\.title),
                              weChatPreview: (useHistory || feed.weChatAlbum != nil) ? feed : nil)
    }
}
