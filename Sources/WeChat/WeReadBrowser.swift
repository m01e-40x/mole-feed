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

    private override init() {
        super.init()
        web.navigationDelegate = self
    }

    func showLogin() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 680),
                                 styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            panel.title = "WeRead — weread.qq.com"
            panel.isReleasedWhenClosed = false
            panel.contentView = web
            panel.center()
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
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

    func load(_ account: WeReadAccount, route: WeReadClient.Route) async throws -> WeReadResponse {
        guard !fetching else { throw WeReadFailure.busy }
        fetching = true
        defer { fetching = false }
        if web.url == nil { web.load(URLRequest(url: Self.home, timeoutInterval: 12)) }
        for _ in 0..<150 {
            if !web.isLoading && web.url?.host == Self.home.host { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard !web.isLoading, web.url?.host == Self.home.host else { throw WeReadFailure.unavailable }
        let delay = nextRequest.timeIntervalSinceNow
        if delay > 2 { throw WeReadFailure.limited }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        try Task.checkCancellation()
        nextRequest = Date().addingTimeInterval(1.5)
        let offset: Int
        switch route {
        case .list(let start): offset = start
        case .latest: offset = -1
        }
        // Only request first-party metadata. WebKit handles the login session.
        let script = """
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
        let response: WeReadResponse = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: [
                "book": account.bookID, "start": offset, "limit": Tuning.pageSizeLimit
            ], in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let object = value as? [String: Any],
                      let status = object["status"] as? Int, let body = object["body"] as? String else {
                    continuation.resume(throwing: WeReadFailure.unexpected)
                    return
                }
                continuation.resume(returning: WeReadResponse(status: status, data: Data(body.utf8)))
            }
        }
        if response.status == 429 { nextRequest = Date().addingTimeInterval(3600) }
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
            if let key = Identity.normalize(link), let match = try await reader?.weReadMatch(linkKey: key) {
                return match
            }
            try Task.checkCancellation()
            sourceLink = link
            (account, collection, sourceGUID) = try await WeReadAccount.resolveArticle(link, http: http)
        }
        try Task.checkCancellation()
        let useHistory = input.trimmed.hasPrefix(WeReadAccount.prefix) ? input.trimmed == account.key : history
        var feed = try await useHistory ? fetch(account) : latest(account)
        if !useHistory, let collection {
            let equivalent = feed.items.first?.link == sourceLink ? sourceGUID : nil
            feed = try await collection.supplement(feed, http: http, equivalent: equivalent)
        }
        var notes = [feed.note].compactMap { $0 }
        if feed.weChatAlbum != nil { notes.append("Latest post and collection · \(feed.items.count) articles") }
        if !useHistory && collection == nil && feed.items.count == 1 {
            notes.append("Latest post only. Try an article in a public WeChat collection for more posts.")
        }
        return DiscoveredFeed(url: useHistory ? account.key : account.latestKey, title: feed.title, siteURL: nil,
                              latest: notes + feed.items.prefix(3).map(\.title),
                              weChatPreview: feed.weChatAlbum == nil ? nil : feed)
    }
}
