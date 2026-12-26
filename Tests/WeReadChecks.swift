import Foundation

/// A scripted server with exact request ordering. No browser or network access in these checks.
private actor Replies {
    private var queue: [(WeReadClient.Route, WeReadResponse)]
    init(_ queue: [(WeReadClient.Route, WeReadResponse)]) { self.queue = queue }
    func next(_ route: WeReadClient.Route) throws -> WeReadResponse {
        guard !queue.isEmpty else { check(false, "unexpected extra request"); throw WeReadFailure.unexpected }
        let expected = queue.removeFirst()
        equal(route, expected.0, "request route and offset")
        return expected.1
    }
    nonisolated var client: WeReadClient { WeReadClient { _, route in try await self.next(route) } }
    func finished() -> Bool { queue.isEmpty }
}

private func reply(_ text: String, status: Int = 200) -> WeReadResponse {
    WeReadResponse(status: status, data: Data(text.utf8))
}

private func listing(_ ids: [Int], more: Bool = false) -> WeReadResponse {
    let entries = ids.map { i in
        let token = String(format: "A~%020d", i)
        return """
        {"review":{"reviewId":"MP_WXS_123_\(token)","mpInfo":{"originalId":"\(token)",
            "mp_name":"News","title":"Post \(i)","content":"Preview \(i)","time":1700000000}}}
        """
    }
    return reply("""
    {"reviews":[{"subReviews":[\(entries.joined(separator: ","))]}],"hasMore":\(more ? 1 : 0)}
    """)
}

func weReadChecks() async {
    await section("Public WeChat collection and repeat refresh") {
        let account = try WeReadAccount(id: "MP_WXS_123")
        let html = #"<script>var link='https://mp.weixin.qq.com/mp/appmsgalbum?__biz=MTIz\x26amp;action=getalbum\x26amp;album_id=92#wechat_redirect'</script>"#
        guard let album = WeChatCollection.discover(in: html, account: account) else { throw WeReadFailure.empty }
        equal(album.id, "92", "escaped collection link")
        let other = try WeReadAccount(id: "MP_WXS_124")
        check(WeChatCollection.discover(in: html, account: other) == nil, "ignore other publishers")
        let data = """
        {"base_resp":{"ret":0},"getalbum_resp":{"article_list":[
          {"title":"Update","url":"http://mp.weixin.qq.com/s?__biz=MTIz&mid=8&idx=1&sn=abc","create_time":"1700000000"},
          {"title":"Update","url":"https://mp.weixin.qq.com/s?__biz=MTIz&mid=7&idx=1&sn=def","create_time":"1699990000"},
          {"title":"Update","url":"https://mp.weixin.qq.com/s?__biz=MTIz&mid=7&idx=1&scene=2"}]}}
        """
        let items = try album.parse(Data(data.utf8), publisher: "News")
        equal(items.count, 2, "deduplicate by message and index")
        equal(items.first?.published, 1700000000, "collection publication dates")
        do {
            _ = try album.parse(Data(data.replacingOccurrences(of: "MTIz", with: "MTI0").utf8), publisher: "News")
            check(false, "reject mismatched articles")
        } catch WeChatError.mixedAccounts { check(true, "publisher checked") }
        let cover = try WeChatArticle(publisher: "News", title: "Update", link: "https://mp.weixin.qq.com/s/short", accountID: account.biz)
        let latest = try WeChatSnapshot([cover]).feed
        let key = account.articleGUID(in: "var mid = '8';\nvar idx = '1';")
        equal(key, items.first?.guid, "short link mapped to public message ID")
        let batch = album.merge(latest, history: items, equivalent: key)
        equal(batch.items.count, 2, "same title alone does not imply the same post")
        let library = try Library(root: temporary().appending(path: Library.folderName))
        let store = library.store
        let id = try await store.follow(url: account.latestKey, title: "News", siteURL: nil, folderID: nil).id
        let now = Date().timestamp
        for (feed, count) in [(latest, 1), (batch, 1), (batch, 0), (ParsedFeed(title: "News", items: items), 0)] {
            let result = try await store.ingest(feedID: id, feed: feed, meta: .init(), now: now, nextFetch: now + 900)
            equal(result.inserted, count, "no duplicates across cover changes")
        }
        equal(try await store.collectionAlias(id, cover: cover.item.guid), key, "reuse verified alias")
        equal(try await store.collection(for: id, account: account)?.id, album.id, "remember collection")
        check(try await store.collection(for: id, account: other) == nil, "collection scoped to account")
        await library.close()
    }

    await section("WeRead account and source routing") {
        let http = HTTPClient()
        defer { http.shutdown() }
        let link = "https://mp.weixin.qq.com/s?__biz=MTIz&mid=5&idx=2&scene=7"
        let account = try WeReadAccount(biz: "MTIz")
        equal(try WeReadAccount.parse(link), .account(account), "long article link")
        equal(account.bookID, "MP_WXS_123", "decode public account number")
        equal(try WeReadAccount.parse(account.key), .account(account), "internal key round trip")
        equal(try WeReadAccount.fromArticlePage("<script>var biz = 'MTIz';</script>"), account, "short-link article metadata")
        check(!WeReadAccount.matches("https://mp.weixin.qq.com.example.org/s"), "exact host only")
        check(!WeReadAccount.matches("https://example.com/feed"), "normal RSS unaffected")
        do {
            _ = try WeReadAccount.parse(link + "&__biz=MTI0")
            check(false, "duplicate account")
        } catch WeReadFailure.account { check(true, "reject ambiguous account") }
        let responses = Replies([(.list(0), listing(Array(1...22)))])
        let result = try await responses.client.discover(link, http: http, history: true)
        equal(result.latest, ["WeRead history · 22 articles", "Post 1", "Post 2", "Post 3"], "preview history posts")
        equal(result.url, account.key, "only store stable key")
        equal(result.weChatPreview?.items.count, 22, "history preview can backfill an existing subscription")
    }

    await section("WeRead reader page links") {
        let reader = "https://weread.qq.com/web/mp/reader/5704236224d505f5758535f33393036343139393532ce2"
        equal(WeReadBrowser.readerLink(reader)?.absoluteString, reader, "accept reader page link")
        for bad in ["http://weread.qq.com/web/mp/reader/abcdefgh",
                    "https://weread.qq.com.example.org/web/mp/reader/abcdefgh",
                    "https://weread.qq.com/web/mp/reader/",
                    "https://weread.qq.com/web/mp/articles?bookId=MP_WXS_1",
                    "https://weread.qq.com/web/mp/reader/abcdefgh/extra",
                    "javascript:alert(1)"] {
            check(WeReadBrowser.readerLink(bad) == nil, "reject non-reader link: \(bad)")
        }
    }

    await section("WeRead opaque article IDs") {
        let account = try WeReadAccount(id: "MP_WXS_123")
        let opaque = "WR" + String(repeating: "x", count: 73)
        let reviewId = "MP_WXS_123_" + opaque
        let link = "https://mp.weixin.qq.com/s?__biz=MTIz&mid=9&idx=1&sn=abc"
        let list = reply("""
        {"reviews":[{"createTime":1700000000,"subReviews":[{"review":{"reviewId":"\(reviewId)",
            "mpInfo":{"title":"Opaque","originalId":"\(opaque)","mp_name":"News","content":"Preview","time":1700000000}}}]}],"hasMore":0}
        """)
        let source = Replies([(.list(0), list), (.content(reviewId), reply(link))])
        let feed = try await source.client.fetch(account)
        equal(feed.items.map(\.link), [link], "opaque id resolved to a public link")
        equal(feed.items.map(\.guid), ["weread:" + reviewId], "stable identity from reviewId")
        check(await source.finished(), "one content lookup")

        let known = ["weread:" + reviewId: link]
        let cached = Replies([(.list(0), list)])
        let repeated = try await cached.client.fetch(account, known: known)
        equal(repeated.items.map(\.link), [link], "stored link reused for known article")
        check(await cached.finished(), "known opaque article needs no content lookup")

        let denied = Replies([(.list(0), list), (.content(reviewId), reply(#"{"errCode":-2041}"#))])
        do {
            _ = try await denied.client.fetch(account)
            check(false, "unexpected opaque success")
        } catch let error as WeReadFailure { equal(error, .verification, "content verification") }

        let latest = Replies([(.latest, reply("{\"reviewId\":\"\(reviewId)\",\"title\":\"Opaque\",\"name\":\"News\"}")),
                              (.content(reviewId), reply(link))])
        let latestFeed = try await latest.client.latest(account)
        equal(latestFeed.items.first?.link, link, "opaque latest article link")
        equal(latestFeed.items.first?.guid, "weread:" + reviewId, "opaque latest identity")

        // A transient page without a canonical link is retried once.
        let transient = Replies([(.list(0), list), (.content(reviewId), reply("<html>no link</html>")),
                                 (.content(reviewId), reply(link))])
        let recovered = try await transient.client.fetch(account)
        equal(recovered.items.map(\.link), [link], "missing link retried once")
        check(await transient.finished(), "retry used one more content lookup")

        // A removed article without a readable link is skipped instead of failing the whole batch.
        let otherOpaque = "WR" + String(repeating: "y", count: 73)
        let otherReview = "MP_WXS_123_" + otherOpaque
        let mixed = reply("""
        {"reviews":[{"createTime":1700000000,"subReviews":[
            {"review":{"reviewId":"\(reviewId)","mpInfo":{"title":"Removed","originalId":"\(opaque)","mp_name":"News","time":1700000000}}},
            {"review":{"reviewId":"\(otherReview)","mpInfo":{"title":"Kept","originalId":"\(otherOpaque)","mp_name":"News","time":1700000000}}}
        ]}],"hasMore":0}
        """)
        let skip = Replies([(.list(0), mixed),
                            (.content(reviewId), reply("<html>no link</html>")),
                            (.content(reviewId), reply("<html>no link</html>")),
                            (.content(otherReview), reply(link))])
        let partial = try await skip.client.fetch(account)
        equal(partial.items.map(\.title), ["Kept"], "unreadable article skipped")
        equal(partial.items.map(\.link), [link], "remaining article keeps its link")
        check(await skip.finished(), "batch continues after a missing link")

        // Follow Sources reuses stored links for an account already followed in history mode.
        let previewLinks = Replies([(.list(0), list)])
        let previewed = try await previewLinks.client.fetch(account, links: known)
        equal(previewed.items.map(\.link), [link], "preview reuses stored links")
        check(await previewLinks.finished(), "preview links need no content lookup")

        let library = try Library(root: temporary().appending(path: Library.folderName))
        let now = Date().timestamp
        let id = try await library.store.follow(url: account.key, title: "News", siteURL: nil, folderID: nil).id
        _ = try await library.store.ingest(feedID: id, feed: feed, meta: FetchMetadata(), now: now, nextFetch: now + 3600)
        equal(try await library.reader.recentWeChatLinks(account), ["weread:" + reviewId: link], "reader exposes stored history links")
        let discoverPreview = Replies([(.list(0), list)])
        let offline = HTTPClient()
        offline.shutdown()
        let found = try await discoverPreview.client.discover(account.bookID, http: offline, history: true, reader: library.reader)
        equal(found.url, account.key, "history discovery keeps history key")
        equal(found.weChatPreview?.items.map(\.link), [link], "discovery reuses stored links")
        check(await discoverPreview.finished(), "discovery makes no content lookup for known articles")
        await library.close()
    }

    await section("WeChat short-link metadata and errors") {
        let short = "https://mp.weixin.qq.com/s/aBc_12"
        let account = try WeReadAccount(id: "MP_WXS_123")
        equal(try WeReadAccount.parse(short + "/?scene=1#rd"), .shortLink(short), "strip sharing details, keep token case")
        let metadata = #"<meta property="og:url" content="https://mp.weixin.qq.com/s?__biz=MTIz&amp;mid=9">"#
        equal(try WeReadAccount.fromArticlePage(metadata), account, "publisher metadata without article body")
        let base = URL(string: short)!
        func response(_ status: Int, _ location: String) -> HTTPReply {
            HTTPReply(status: status, headers: ["location": location], data: Data(), finalURL: base, redirects: [])
        }
        equal(try WeReadAccount.fromArticleResponse(response(302, "/s?__biz=MTIz&mid=9")), account, "canonical redirect")
        let failures: [(HTTPReply, WeReadFailure)] = [
            (response(302, "/mp/wappoc_appmsgcaptcha"), .blocked),
            (response(302, "https://example.org/s?__biz=MTIz"), .articleStatus(302)),
            (response(404, ""), .articleStatus(404)),
            (response(200, ""), .missingPublisher)
        ]
        for (reply, expected) in failures {
            do {
                _ = try WeReadAccount.fromArticleResponse(reply)
                check(false, "unexpected publisher")
            } catch let error as WeReadFailure { equal(error, expected, "specific failure reason") }
        }
        do {
            _ = try WeReadAccount.fromArticlePage(metadata + "<script>var biz='MTI0';</script>")
            check(false, "two publishers in one document")
        } catch WeReadFailure.missingPublisher { check(true, "ambiguous metadata") }
    }

    await section("WeChat public article page request") {
        // WeChat answers the app's default UA with a verification page, so the article page uses a browser UA.
        let server = try LoopbackServer()
        await server.start { r in
            if r.headers["user-agent"] == WeReadAccount.articleUserAgent {
                return .init(body: Data("<script>var biz = 'MTIz';</script>".utf8))
            }
            return .init(status: 302, headers: ["Location": "/mp/wappoc_appmsgcaptcha"])
        }
        defer { server.stop() }
        let http = HTTPClient()
        defer { http.shutdown() }
        equal(try await WeReadAccount.fromArticleLink(server.url("/s/token"), http: http),
              try WeReadAccount(id: "MP_WXS_123"), "article page resolves through the production request")
        let plain = try await http.get(server.url("/s/token"), limit: Tuning.pageSizeLimit * 4, timeout: 5, allowRedirect: { _ in false })
        equal(plain.status, 302, "default request is not disguised")
        equal(server.requests.last?.headers["user-agent"], Tuning.userAgent, "other requests unchanged")
        do {
            _ = try WeReadAccount.fromArticlePage("<div id=\"js_verify\"></div>")
            check(false, "verification page")
        } catch WeReadFailure.blocked { check(true, "HTML verification page is reported as blocked") }
    }

    await section("WeRead failures and latest-only responses") {
        let account = try WeReadAccount(id: "MP_WXS_123")
        let failures: [(WeReadResponse, WeReadFailure)] = [
            (reply(#"{"errCode":-2010}"#), .login), (reply(#"{"errcode":"-2012"}"#), .login),
            (reply("", status: 401), .login), (reply("", status: 429), .limited),
            (reply(#"{"errCode":-2041}"#), .verification),
            (reply("<html>Verification</html>"), .unexpected), (reply("{}"), .unexpected),
            (reply(#"{"reviews":[{"subReviews":[{}]}]}"#), .incomplete)
        ]
        for (response, expected) in failures {
            let source = Replies([(.list(0), response)])
            do {
                _ = try await source.client.fetch(account)
                check(false, "unexpected successful fetch")
            } catch let error as WeReadFailure { equal(error, expected, "reject failed response") }
        }
        let cover = reply(#"{"reviewId":"MP_WXS_123_12345678901234567890~a","title":"Latest","name":"News"}"#)
        let direct = Replies([(.latest, cover)])
        let http = HTTPClient()
        defer { http.shutdown() }
        let preview = try await direct.client.discover(account.bookID, http: http, history: false)
        equal(preview.url, account.latestKey, "remember latest-only mode")
        equal(preview.latest.last, "Latest", "latest preview without requesting history")
        equal(try WeReadAccount(key: preview.url), account, "latest-only key round trip")
        let source = Replies([(.list(0), reply("", status: 404)), (.latest, cover)])
        let feed = try await source.client.fetch(account)
        equal(feed.items.first?.link, "https://mp.weixin.qq.com/s/12345678901234567890_a", "cover article link")
        check(feed.note != nil, "warn about missing history")
    }

    await section("Latest-only refresh") {
        let library = try Library(root: temporary().appending(path: Library.folderName))
        let coordinator = RefreshCoordinator(store: library.store, interval: 1800) { _ in }
        do {
            let first = reply(#"{"reviewId":"MP_WXS_123_12345678901234567890~a","title":"First","name":"News"}"#)
            let next = reply(#"{"reviewId":"MP_WXS_123_12345678901234567890~b","title":"Second","name":"News"}"#)
            let source = Replies([(.latest, first), (.latest, first), (.latest, next)])
            await coordinator.useTestClient(source.client)
            let account = try WeReadAccount(id: "MP_WXS_123")
            _ = try await library.store.follow(url: account.latestKey, title: "News", siteURL: nil, folderID: nil)
            for expected in [1, 0, 1] {
                try await library.store.execute("UPDATE feed SET next_fetch_at=0")
                equal(await coordinator.refreshDue().inserted, expected, "only add unseen articles")
            }
            equal(try await library.store.inspect("SELECT count(*) FROM article"), 2, "previous post remains")
            let opml = OPML.export(try await library.reader.subscriptions())
            equal(try OPML.parse(Data(opml.utf8)).feeds.first?.url, account.latestKey, "retain latest-only setting in OPML")
            check(await source.finished(), "no history requests")
            // Both transports are unavailable. A local match must not need either of them.
            let offline = HTTPClient()
            offline.shutdown()
            let link = "https://mp.weixin.qq.com/s/12345678901234567890_a"
            let reader = library.reader
            let key = Identity.normalize(link)!
            for input in [link, link + "?scene=20#rd", link + "/"] {
                let match = try await source.client.discover(input, http: offline, history: false, reader: reader)
                equal(match.url, account.latestKey, "existing subscription wins without network")
                equal(match.title, "News", "local publisher")
                equal(match.latest.count, 2, "include local article titles")
            }
            check(try await reader.weReadMatch(linkKey: key.uppercased()) == nil, "case-sensitive tokens")
            let rss = try await library.store.follow(url: "https://example.org/rss", title: "Roundup", siteURL: nil, folderID: nil).id
            let feed = ParsedFeed(title: "Roundup", items: [ParsedItem(link: link, title: "Shared post")])
            let now = Date().timestamp
            _ = try await library.store.ingest(feedID: rss, feed: feed, meta: .init(), now: now, nextFetch: now + 3600)
            equal(try await reader.weReadMatch(linkKey: key)?.url, account.latestKey, "ordinary RSS links cannot claim a publisher")
            let ids = try await reader.subscriptions().feeds.values.filter { $0.url == account.latestKey }.map(\.id)
            try await library.store.unfollow(ids)
            check(try await reader.weReadMatch(linkKey: key) == nil, "ignore unfollowed subscriptions")
        } catch {
            await coordinator.close()
            await library.close()
            throw error
        }
        await coordinator.close()
        await library.close()
    }

    await section("Scheduled WeRead ingestion and recovery") {
        let library = try Library(root: temporary().appending(path: Library.folderName))
        let coordinator = RefreshCoordinator(store: library.store, interval: 1800) { _ in }
        do {
            try await verifyRefresh(library, coordinator)
        } catch {
            await coordinator.close()
            await library.close()
            throw error
        }
        await coordinator.close()
        await library.close()
    }
}

private func verifyRefresh(_ library: Library, _ coordinator: RefreshCoordinator) async throws {
    let account = try WeReadAccount(id: "MP_WXS_123")
    let store = library.store
    let id = try await store.follow(url: account.key, title: "News", siteURL: nil, folderID: nil).id
    let source = Replies([
        (.list(0), listing(Array(20...41))),
        (.list(0), listing([17,18], more: true)), (.list(1), listing([19,20,21], more: true)),
        (.list(0), listing([17,18])), (.list(0), listing([16], more: true)),
        (.list(1), reply(#"{"errCode":-2012}"#)),
        (.list(0), listing([16,17])), (.list(0), reply("", status: 429))
    ])
    await coordinator.useTestClient(source.client)
    equal(await coordinator.refreshDue().inserted, 22, "keep the entire group across the initial import boundary")
    let opml = OPML.export(try await library.reader.subscriptions())
    equal(try OPML.parse(Data(opml.utf8)).feeds.first?.url, account.key, "preview OPML round trip")
    equal(await coordinator.refreshDue().inserted, 0, "not due yet")
    let all = try await library.reader.snapshot(.feed(id), ViewState(unreadOnly: false))
    guard let row = all.entries.first?.id else { return check(false, "initial row missing") }
    try await store.setRead([row], true, history: true)
    try await store.setSaved(row, true)
    func tick() async throws -> RefreshSummary {
        try await store.execute("UPDATE feed SET next_fetch_at=0")
        return await coordinator.refreshDue()
    }
    equal(try await tick().inserted, 3, "incremental catch-up across groups")
    equal(try await tick().inserted, 0, "repeat batch")
    equal(try await tick().failed.count, 1, "expired login on page two")
    equal(try await store.inspect("SELECT count(*) FROM article"), 25, "partial batch not committed")
    equal(try await tick().inserted, 1, "recover after login")
    let original = try await library.reader.rows([row])[row]
    check(original?.isRead == true && original?.isSaved == true, "preserve reader state across syncs")
    equal(try await tick().failed.count, 1, "report rate limit")
    check(try await store.hostPauses(now: Date().timestamp)["weread.qq.com"] != nil, "pause WeRead host")
    equal(try await tick().succeeded, 0, "respect cooldown")
    check(await source.finished(), "all expected requests made")
}
