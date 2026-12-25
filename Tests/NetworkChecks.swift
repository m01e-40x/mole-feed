import Foundation

func networkChecks() async {
    func feed(_ n: Int) -> Data { Data("<rss><channel><title>F</title><item><guid>\(n)</guid><title>a\(n)</title></item></channel></rss>".utf8) }

    final class Flag: @unchecked Sendable { var on = true }
    let revived = Flag()

    await section("Fetching") {
        let server = try LoopbackServer()
        await server.start { r in
            switch r.path.components(separatedBy: "?")[0] {
            case "/etag":
                return r.headers["if-none-match"] == "\"v1\"" ? .init(status: 304) : .init(headers: ["ETag": "\"v1\""], body: feed(1))
            case "/same": return .init(body: feed(2))
            case "/moved": return .init(status: 301, headers: ["Location": "/new"])
            case "/temp": return .init(status: 302, headers: ["Location": "/new"])
            case "/new": return .init(body: feed(3))
            case "/loop": return .init(status: 302, headers: ["Location": "/loop"])
            case "/gone": return .init(status: 410)
            case "/revived": return revived.on ? .init(body: feed(7)) : .init(status: 410)
            case "/login": return .init(headers: ["Content-Type": "text/html"], body: Data("<html><body>Sign in</body></html>".utf8))
            case "/big": return .init(body: Data(count: 21 << 20))
            case "/slow": return .init(body: feed(Int(r.path.components(separatedBy: "=").last!)!), delay: 0.15)
            case "/limited": return .init(status: 429, headers: ["Retry-After": "120"])
            default: return .init(status: 404)
            }
        }
        defer { server.stop() }
        let l = try Library(root: temporary().appending(path: Library.folderName))
        let c = RefreshCoordinator(store: l.store, interval: 1800) { _ in }
        func add(_ path: String, host: String = "127.0.0.1") async throws -> Int64 {
            try await l.store.follow(url: server.url(path, host: host), title: path, siteURL: nil, folderID: nil).id
        }
        func again() async throws { try await l.store.execute("UPDATE feed SET next_fetch_at=0, last_attempt_at=0; DELETE FROM host_pause") }
        func value(_ q: String) async throws -> Int64 { try await l.store.inspect(q) }

        let etag = try await add("/etag"), same = try await add("/same"), moved = try await add("/moved"), temp = try await add("/temp")
        let loop = try await add("/loop"), gone = try await add("/gone"), login = try await add("/login"), big = try await add("/big")
        var s = await c.refreshDue()
        equal(s.inserted, 4, "articles from working feeds")
        equal(Set(s.failed.keys), [loop, gone, login, big], "failures are reported")
        equal(try await value("SELECT stopped FROM feed WHERE id=\(gone)"), 1, "410 stops automatic refresh")
        equal(try await value("SELECT count(*) FROM feed WHERE url LIKE '%/moved'"), 1, "one permanent redirect does not change the address")
        check(server.requests.allSatisfy { $0.headers["user-agent"] == Tuning.userAgent && $0.headers["referer"] == nil }, "honest user agent, no referer")

        try await again()
        server.reset()
        s = await c.refreshDue()
        equal(s.inserted, 0, "nothing new")
        equal(server.requests.first { $0.path == "/etag" }?.headers["if-none-match"], "\"v1\"", "sends the ETag")
        equal(try await value("SELECT error_count FROM feed WHERE id=\(etag)") + value("SELECT error_count FROM feed WHERE id=\(same)"), 0, "304 and identical content succeed")
        equal(try await value("SELECT count(*) FROM feed WHERE id=\(moved) AND url LIKE '%/new'"), 1, "second permanent redirect updates the address")
        equal(try await value("SELECT count(*) FROM feed WHERE id=\(temp) AND url LIKE '%/temp'"), 1, "temporary redirect does not")

        // No feeds are due immediately after a fetch. Feeds due within five minutes count as due.
        equal(await c.isDue(), false, "nothing is due right after a refresh")
        try await l.store.execute("UPDATE feed SET next_fetch_at=\(Date().timestamp + 240) WHERE id=\(same)")
        equal(await c.isDue(), true, "due within five minutes counts")

        // Allow only one request per host at a time.
        for i in 0..<6 { _ = try await add("/slow?n=\(100 + i)") }
        server.reset()
        _ = await c.refreshDue()
        equal(server.peak, 1, "one request per host at a time")

        // The feed recovers after a brief HTTP 410 response with its content unchanged.
        let back = try await add("/revived")
        _ = await c.refresh([back])
        revived.on = false
        try await l.store.execute("UPDATE feed SET last_attempt_at=0 WHERE id=\(back)")
        _ = await c.refresh([back])
        equal(try await value("SELECT stopped FROM feed WHERE id=\(back)"), 1, "410 stops")
        revived.on = true
        _ = await c.refresh([back])
        equal(try await value("SELECT stopped FROM feed WHERE id=\(back)"), 0, "and success resumes automatic refresh")

        // Rate limiting pauses the entire host without counting failures for the remaining feeds.
        let limited = try await add("/limited", host: "localhost")
        let sibling = try await add("/same?other", host: "localhost")
        try await l.store.execute("UPDATE feed SET next_fetch_at=1 WHERE id=\(sibling)")
        server.reset()
        _ = await c.refreshDue()
        equal(server.requests.map(\.path), ["/limited"], "429 pauses the whole host")
        equal(try await value("SELECT error_count FROM feed WHERE id=\(sibling)"), 0, "skipped feeds are not failures")
        check(try await value("SELECT next_fetch_at FROM feed WHERE id=\(limited)") >= Date().timestamp + 110, "Retry-After is honoured")
        server.reset()
        _ = await c.refresh([limited, sibling])
        equal(server.requests.count, 0, "manual refresh respects the pause")
        await c.close(); await c.drain(); await l.close()
    }

    await section("Discovery") {
        let page = URL(string: "https://blog.example/topics/news")!
        let buttons = """
        <base href="/updates/">
        <a href="https://publisher.example/x/123#latest">News <span>RSS feed</span></a>
        <a href="https://publisher.example/x/123" title="RSS">Another button</a>
        <a href="opaque?id=5&amp;lang=en" aria-label="Subscribe via Atom"></a>
        <a href="other"><img alt="RSS" src="/icon.svg"></a>
        <a href="/api"><span class="icon-rss"></span></a>
        <a href="feed.json">Updates</a>
        """
        equal(FeedDiscovery.links(buttons, base: page),
              ["https://publisher.example/x/123", "https://blog.example/updates/opaque?id=5&lang=en",
               "https://blog.example/updates/other", "https://blog.example/api", "https://blog.example/updates/feed.json"],
              "external RSS buttons, accessible labels, relative URLs and fragment deduplication")
        let unrelated = """
        <a href="https://other.example/feed">Social updates</a>
        <a href="https://other.example/email">Subscribe</a>
        <a href="/about">About our Atomics project</a>
        <a href="javascript:void(0)">RSS</a><a href="#top">RSS</a>
        <a href="http://localhost:4000/feed">RSS</a><a href="http://127.0.0.1/feed">RSS</a>
        <a href="https://person:password@private.example/x">RSS</a>
        """
        equal(FeedDiscovery.links(unrelated, base: page), [], "ignore unrelated and unsafe links")
        let formats = """
        <a href="/posts?format=rss">Updates</a>
        <a href="https://cdn.example/news/atom.xml">Updates</a>
        <a href="/posts?format=html">Web version</a>
        """
        equal(FeedDiscovery.links(formats, base: page),
              ["https://blog.example/posts?format=rss", "https://cdn.example/news/atom.xml"],
              "feed format parameters and external feed filenames")
        let many = (1...12).map { "<a href='/\($0)'>RSS</a>" }.joined()
        let limited = FeedDiscovery.links(many + "<link type='application/atom+xml' href='/preferred'>", base: page)
        equal(limited.count, 6, "cap advertised probes")
        equal(limited.first, "https://blog.example/preferred", "prefer typed declarations even after many anchors")
        let server = try LoopbackServer()
        await server.start { r in
            switch r.path {
            case "/": .init(body: Data("<html><head><link type='application/rss+xml' title='Comments' href='/comments'><link type='application/rss+xml' href='/main'></head></html>".utf8))
            case "/main", "/comments", "/bare/feed", "/feed": .init(body: feed(1))
            case "/latest": .init(status: 302, headers: ["Location": "/main"])
            case "/old": .init(status: 301, headers: ["Location": "/main"])
            case "/plain": .init(body: Data("<html><body>nothing</body></html>".utf8))
            case "/bare", "/bare/", "/bare/index.html?q=1":
                .init(body: Data("<html><link type='application/rss+xml' href='/broken'></html>".utf8))
            case "/buttons":
                .init(body: Data("""
                    <link type='application/rss+xml' href='/broken'>
                    <a href='/main'>RSS</a><a href='/main#rss'>RSS</a>
                    <a href='/fake'>RSS</a>
                    """.utf8))
            case "/fake": .init(body: Data("<html><body>Not a feed</body></html>".utf8))
            case "/header":
                .init(headers: ["Link": #"</style>; rel=preload; as=style, </main>; rel=alternate; type="application/rss+xml""#],
                      body: Data("<html><base href='/unused/'></html>".utf8))
            case "/stale": .init(body: Data("<a href='/stale/feed'>RSS</a>".utf8))
            case "/stale/feed": .init(status: 404)
            case "/private": .init(status: 403)
            default: .init(status: 404)
            }
        }
        defer { server.stop() }
        let d = FeedDiscovery(http: HTTPClient())
        defer { d.http.shutdown() }
        for path in ["/bare", "/bare/", "/bare/index.html?q=1"] {
            server.reset()
            equal(try await d.find(server.url(path)).map(\.url), [server.url("/bare/feed")], "directory before root for \(path)")
            check(!server.requests.contains { $0.path == "/feed" }, "no root probes after local success")
        }
        server.reset()
        equal(try await d.find(server.url("/buttons")).map(\.url), [server.url("/main")], "verify hints despite broken declarations")
        equal(server.requests.filter { $0.path == "/main" }.count, 1, "one request per unique URL")
        check(server.peak <= 2, "limit concurrent probes")
        equal(try await d.find(server.url("/header")).map(\.url), [server.url("/main")], "HTTP Link header")
        server.reset()
        equal(try await d.find(server.url("/stale")).map(\.url), [server.url("/feed")], "root fallback after broken hints")
        equal(server.requests.filter { $0.path == "/stale/feed" }.count, 1, "skip guesses already checked as hints")
        equal(try await d.find(server.url("/")).map { URL(string: $0.url)!.path }, ["/main", "/comments"], "declared feeds, comments last")
        equal(try await d.find(server.url("/main")).count, 1, "feed address")
        equal(try await d.find(server.url("/latest")).map { URL(string: $0.url)!.path }, ["/latest"], "temporary redirect keeps the entered address")
        equal(try await d.find(server.url("/old")).map { URL(string: $0.url)!.path }, ["/main"], "permanent redirect is followed")
        equal(try await d.find(server.url("/plain")).map { URL(string: $0.url)!.path }, ["/feed"], "common paths")
        equal(try await d.find("127.0.0.1:\(server.port)/main").count, 1, "address without a scheme falls back to http")
        do { _ = try await d.find(server.url("/private")); check(false, "403") } catch { if case DiscoveryError.needsLogin = error { check(true, "403") } else { check(false, "403") } }
    }

    await section("Feed directory") {
        let page = URL(string: "https://news.example.org/blog?token=private#fragment")!
        let query = "https://cloud.feedly.com/v3/search/feeds?query=news.example.org&count=20"
        equal(FeedDirectory.query(for: page), query, "send just the hostname")
        for address in ["http://localhost/", "http://127.0.0.1/", "https://[::1]/", "http://router.local/",
                        "https://intranet/", "https://private.internal/", "https://me:pass@news.example.org/",
                        "https://news.example.org:8080/"] {
            equal(FeedDirectory.query(for: URL(string: address)!), nil, "skip directory for \(address)")
        }
        let index = Data("""
            {"results":[
             {"website":"https://news.example.org/blog/topic", "feedId":"feed/https://feeds.example.org/topic"},
             {"website":"https://news.example.org/blog/", "feedId":"feed/http://127.0.0.1/private"},
             {"website":"https://news.example.org/blog/", "feedId":"feed/https://feeds.example.org/stale"},
             {"website":"https://news.example.org/blog/", "feedId":"feed/https://feeds.example.org/123"},
             {"website":"https://news.example.org/blog/", "feedId":"feed/https://feeds.example.org/123"}
            ]}
            """.utf8)
        let stale = "https://feeds.example.org/stale", good = "https://feeds.example.org/123"
        equal(try FeedDirectory.candidates(index, page: page), [stale, good], "exact path, safe URLs, deduplicated")
        let d = FeedDiscovery(http: HTTPClient())
        defer { d.http.shutdown() }
        var requests: [String] = []
        let match = try await d.searchDirectory(page: page, excluding: []) { url in
            requests.append(url)
            let path = url == good ? "/blog/" : "/unrelated"
            let rss = "<rss><channel><title>News</title><link>https://news.example.org\(path)</link></channel></rss>"
            return HTTPReply(status: 200, headers: [:], data: url == query ? index : Data(rss.utf8),
                             finalURL: URL(string: url)!, redirects: [])
        }
        equal(requests, [query, stale, good], "verify live metadata before accepting an indexed feed")
        equal(match?.url, good, "external feed for this section")
        equal(match?.foundViaDirectory, true, "label the directory result")
        do {
            _ = try await d.searchDirectory(page: page, excluding: []) { _ in throw URLError(.timedOut) }
            check(false, "directory outage")
        } catch DiscoveryError.directoryUnavailable { check(true, "report directory outage separately") }
    }

    await section("Feedly rate limits") {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let pause = FeedDirectory.Cooldown()
        equal(await pause.pause(retryAfter: " 300 ", now: now), now.addingTimeInterval(300), "seconds")
        equal(await pause.pause(retryAfter: "30", now: now), now.addingTimeInterval(300), "never shorten a pause")
        try await pause.check(now: now.addingTimeInterval(300))
        equal(await pause.pause(retryAfter: "Tue, 14 Nov 2023 22:15:00 GMT", now: now), now.addingTimeInterval(100), "HTTP date")
        try await pause.check(now: now.addingTimeInterval(100))
        for value in [nil, "invalid", "-5", "99999999999999999999999"] {
            equal(await pause.pause(retryAfter: value, now: now), now.addingTimeInterval(60), "default retry interval")
            try await pause.check(now: now.addingTimeInterval(60))
        }

        let client = HTTPClient()
        defer { client.shutdown() }
        var calls = 0
        let page = URL(string: "https://news.example.org/blog")!
        func limited(_ url: String) -> HTTPReply {
            calls += 1
            return HTTPReply(status: 429, headers: ["retry-after": "300"], data: Data(), finalURL: URL(string: url)!, redirects: [])
        }
        var deadline: Date?
        for _ in 1...2 {
            let finder = FeedDiscovery(http: client, cooldown: pause)
            do {
                _ = try await finder.searchDirectory(page: page, excluding: [], fetch: limited)
                check(false, "should report a rate limit")
            } catch DiscoveryError.directoryRateLimited(let until) {
                if let deadline { equal(until, deadline, "retry keeps the original deadline") }
                else { check(until.timeIntervalSinceNow > 295, "honor the server wait"); deadline = until }
            }
        }
        equal(calls, 1, "no second directory request during cooldown")
        let finder = FeedDiscovery(http: client, cooldown: pause)
        let server = try LoopbackServer()
        await server.start { _ in .init(body: feed(1)) }
        defer { server.stop() }
        equal(try await finder.find(server.url("/feed")).count, 1, "direct feeds work during cooldown")
        try await pause.check(now: Date().addingTimeInterval(301))
        let result = try await finder.searchDirectory(page: page, excluding: []) { url in
            if url.contains("/v3/search/feeds") {
                calls += 1
                let entry = #"{"results":[{"website":"https://news.example.org/blog","feedId":"feed/https://feeds.example.org/news"}]}"#
                return HTTPReply(status: 200, headers: [:], data: Data(entry.utf8), finalURL: URL(string: url)!, redirects: [])
            }
            return limited(url)
        }
        check(result == nil && calls == 3, "resume after expiry and try the publisher")
        try await pause.check()
        check(true, "a publisher 429 does not pause Feedly")
    }

    await section("Images") {
        // Use a real 120×90 BMP in addition to the 1×1 image.
        func bmp(_ w: Int, _ h: Int) -> Data {
            let stride = (w * 3 + 3) / 4 * 4, size = 54 + stride * h
            var d = Data("BM".utf8)
            func le(_ v: Int, _ n: Int) { for i in 0..<n { d.append(UInt8((v >> (8 * i)) & 0xff)) } }
            le(size, 4); le(0, 4); le(54, 4); le(40, 4); le(w, 4); le(h, 4); le(1, 2); le(24, 2); le(0, 4); le(stride * h, 4); le(2835, 4); le(2835, 4); le(0, 8)
            d.append(Data(repeating: 0x7f, count: stride * h))
            return d
        }
        let server = try LoopbackServer()
        await server.start { r in
            switch r.path {
            case "/ok": .init(body: bmp(1200, 900))
            case "/tiny": .init(body: bmp(20, 20))
            case "/hang": .init(body: bmp(200, 100), delay: 3)
            case "/down": .init(status: 503)
            case "/fake": .init(body: Data("not an image".utf8))
            case "/needs-referer": r.headers["referer"] == nil ? .init(status: 403) : .init(body: bmp(200, 100))
            default: .init(status: 404)
            }
        }
        defer { server.stop() }
        let p = try ImagePipeline(folder: temporary())
        let kind = ImagePipeline.Kind.thumbnail(width: 260, height: 156)
        let i = await p.image([server.url("/fake"), server.url("/tiny"), server.url("/ok")], kind)
        equal(i.map { [$0.width, $0.height] }, [260, 156], "skips unusable candidates and crops to size")
        server.reset()
        _ = await p.image([server.url("/ok")], kind)
        equal(server.requests.count, 0, "second request comes from the disk cache")
        let body = await p.body(server.url("/needs-referer"), referer: "https://site.example/")
        check(body != nil, "retries with a referer only after being refused")
        equal(server.requests.map { $0.headers["referer"] ?? "-" }, ["-", "https://site.example/"], "first request has no referer")
        equal(ImagePipeline.thumbnailURL("https://mmbiz.qpic.cn/mmbiz_png/abc/0?wx_fmt=png"), "https://mmbiz.qpic.cn/mmbiz_png/abc/300?wx_fmt=png", "small WeChat image")
        // Cancel downloads immediately when leaving an article.
        let began = Date(), slow = Task { await p.body(server.url("/hang"), referer: nil) }
        try await Task.sleep(for: .milliseconds(100))
        slow.cancel()
        _ = await slow.value
        check(-began.timeIntervalSinceNow < 1.5, "abandoned image is cancelled")
        do { _ = try await p.findIcon(feedURL: server.url("/x"), siteURL: server.url("/down"), imageURL: nil); check(false, "icon retry") } catch { check(true, "unreachable site: look for the icon again later") }
        equal(try await p.findIcon(feedURL: server.url("/x"), siteURL: server.url("/none"), imageURL: nil), nil, "site without an icon")
        // Closing the library during icon discovery must not crash the app.
        async let icons: Void = withTaskGroup(of: Void.self) { g in for n in 0..<12 { g.addTask { _ = try? await p.findIcon(feedURL: server.url("/x\(n)"), siteURL: server.url("/hang"), imageURL: nil) } } }
        try await Task.sleep(for: .milliseconds(50))
        await p.close()
        await icons
        check((try? await p.findIcon(feedURL: server.url("/x"), siteURL: server.url("/ok"), imageURL: nil)) == nil, "no requests after closing")
    }
}
