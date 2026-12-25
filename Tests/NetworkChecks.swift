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
        let server = try LoopbackServer()
        await server.start { r in
            switch r.path {
            case "/": .init(body: Data("<html><head><link type='application/rss+xml' title='Comments' href='/comments'><link type='application/rss+xml' href='/main'></head></html>".utf8))
            case "/main", "/comments", "/bare/feed", "/feed": .init(body: feed(1))
            case "/latest": .init(status: 302, headers: ["Location": "/main"])
            case "/old": .init(status: 301, headers: ["Location": "/main"])
            case "/plain": .init(body: Data("<html><body>nothing</body></html>".utf8))
            case "/private": .init(status: 403)
            default: .init(status: 404)
            }
        }
        defer { server.stop() }
        let d = FeedDiscovery(http: HTTPClient())
        equal(try await d.find(server.url("/")).map { URL(string: $0.url)!.path }, ["/main", "/comments"], "declared feeds, comments last")
        equal(try await d.find(server.url("/main")).count, 1, "feed address")
        equal(try await d.find(server.url("/latest")).map { URL(string: $0.url)!.path }, ["/latest"], "temporary redirect keeps the entered address")
        equal(try await d.find(server.url("/old")).map { URL(string: $0.url)!.path }, ["/main"], "permanent redirect is followed")
        equal(try await d.find(server.url("/plain")).map { URL(string: $0.url)!.path }, ["/feed"], "common paths")
        equal(try await d.find("127.0.0.1:\(server.port)/main").count, 1, "address without a scheme falls back to http")
        do { _ = try await d.find(server.url("/private")); check(false, "403") } catch { if case DiscoveryError.needsLogin = error { check(true, "403") } else { check(false, "403") } }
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
