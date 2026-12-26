import Foundation

private let link = "https://mp.weixin.qq.com/s?__biz=YWJj&mid=50&idx=1&sn=abc"

private func page(_ url: String = link, title: String = "Release &amp; notes") -> String {
    """
    <html><head>
    <meta property="og:url" content="\(HTMLText.escape(url))">
    <meta property="og:title" content="\(title)">
    <meta property="og:description" content="A &lt;script&gt; &amp; B">
    <meta property="article:published_time" content="2025-01-02T03:04:05+08:00">
    </head><body><a id="js_name">Example &amp; Co</a>
    <div id="js_content"><p>Body</p><span id="js_name">Wrong name</span></div></body></html>
    """
}

func weChatChecks() async {
    await weReadChecks()
    await weChatArticleChecks()
}

func weChatArticleChecks() async {
    await section("Link previews from listing metadata") {
        let short = "https://mp.weixin.qq.com/s/ShortID-123"
        let minimal = try WeChatArticle(publisher: "News", title: "Post", link: short + "?scene=3", accountID: "YWJj")
        equal(minimal.item.link, short, "short link without tracking")
        equal(minimal.item.html, "", "no article content needed")
        try checkPreview(minimal, expectedLink: short, images: [])

        let signed = try WeChatArticle(publisher: "News", title: "Post", link: link + "&chksm=abc123&scene=3", accountID: "YWJj")
        equal(signed.item.link, link + "&chksm=abc123", "keep chksm for long links")
        equal(signed.item.guid, Identity.normalize(link), "chksm does not change article identity")

        let cover = "https://mmbiz.qpic.cn/sample/0?wx_fmt=jpeg&wxfrom=1"
        let preview = try WeChatArticle(publisher: "News", title: "Post", link: link,
                                        summary: String(repeating: "文", count: 600), cover: cover)
        equal(HTMLText.extract(preview.item.html).text.count, 280, "preview length")
        try checkPreview(preview, expectedLink: link, images: [cover])
        let unsafe = try WeChatArticle(publisher: "News", title: "Post", link: link,
                                       cover: "https://mmbiz.qpic.cn.example.org/pixel")
        equal(unsafe.item.html, "", "ignore unexpected cover hosts")
        do {
            _ = try WeChatArticle(publisher: "News", title: "Post", link: link, accountID: "OTHER")
            check(false, "account mismatch")
        } catch WeChatError.mixedAccounts { check(true, "reject another account's long link") }
    }
    await section("Saved page validation") {
        for html in ["<title>Verification required</title>", page(link + "&idx=2"),
                     page("https://mp.weixin.qq.com/s/unknown"),
                     page(link.replacingOccurrences(of: "qq.com", with: "qq.com.example.org")),
                     page(link.replacingOccurrences(of: "mid=50", with: "mid=0")),
                     page(link.replacingOccurrences(of: "https:", with: "file:"))] {
            do {
                _ = try WeChatArticle(html: html)
                check(false, "unexpected article")
            } catch is WeChatError { check(true, "rejected invalid page") }
        }
        let first = try WeChatArticle(html: page())
        check(!first.item.html.contains("Body"), "article body excluded")
        let other = try WeChatArticle(html: page(link.replacingOccurrences(of: "YWJj", with: "YWJk")))
        do {
            _ = try WeChatSnapshot([first, other])
            check(false, "mixed publishers")
        } catch WeChatError.mixedAccounts { check(true, "reject same-name publishers with different IDs") }
    }
    await section("Static RSS export") {
        let first = try WeChatArticle(html: page(link + "&sessionid=private#rd"))
        let second = try WeChatArticle(html: page(link.replacingOccurrences(of: "idx=1", with: "idx=2")))
        let snapshot = try WeChatSnapshot([first, first, second])
        let xml = snapshot.rss()
        check(!String(decoding: xml, as: UTF8.self).contains("private"), "exclude sharing parameters")
        let parsed = try FeedParser.parse(xml, charset: nil)
        equal(parsed.title, "Example & Co", "account name")
        equal(parsed.items.count, 2, "distinct posts from one message")
        equal(parsed.items.map(\.guid), snapshot.feed.items.map(\.guid), "stable IDs")
        equal(parsed.items.first?.link, link, "preserve public link")
        equal(parsed.items.first?.title, "Release & notes", "title")
        equal(parsed.items.first?.published, FeedDate.parse("2025-01-01T19:04:05Z"), "publication time")
        check(parsed.items.first?.html.contains("&lt;script&gt;") == true, "summary stays plain text")
    }
    await section("Native ingestion without HTTP or RSS") {
        let library = try Library(root: temporary().appending(path: Library.folderName))
        do { try await checkIngestion(library) }
        catch { await library.close(); throw error }
        await library.close()
    }
}

private func checkPreview(_ article: WeChatArticle, expectedLink: String, images: [String]) throws {
    let item = article.item
    let row = ArticleRow(id: 1, feedID: 1, url: item.link, title: item.title, summary: "", thumbs: [],
                         date: Date().timestamp, isRead: false, isSaved: false)
    let content = HTMLSanitizer.clean(item.html, base: item.link, title: item.title)
    equal(content.images, images, "cover image in reader")
    let html = ReaderTemplate.html(row, content, source: article.publisher, token: "test", nonce: "offline")
    let latest = ReaderTemplate.html(row, content, source: article.publisher, token: "test", nonce: "offline", firstSeen: true)
    check(latest.contains("First seen ") && !html.contains("First seen "), "label discovery time only for latest previews")
    guard let document = HTMLDocument(html) else { throw WeChatError.missingArticle }
    var links = [String: String]()
    document.walk { node in
        if node.isElement && node.name == "a" {
            links[node.text] = node.attr("href")
            if node.text == "Visit Website" { equal(node.attr("class"), "main", "primary visit button") }
        }
        return true
    }
    equal(links["Visit Website"], expectedLink, "button opens the original article")
    equal(links[item.title], expectedLink, "title opens the original article")
}

private func checkIngestion(_ library: Library) async throws {
    let now = Date().timestamp
    let first = try WeChatArticle(html: page())
    let snapshot = try WeChatSnapshot([first])
    // A private identifier in a disposable database. Never send it to the HTTP scheduler.
    let key = "wechat://account/" + snapshot.accountID
    let id = try await library.store.follow(url: key, title: snapshot.feed.title, siteURL: nil, folderID: nil).id
    func ingest(_ input: WeChatSnapshot) async throws -> Store.IngestResult {
        guard input.accountID == snapshot.accountID else { throw WeChatError.mixedAccounts }
        return try await library.store.ingest(feedID: id, feed: input.feed, meta: FetchMetadata(),
                                              now: now, nextFetch: now + 3600)
    }
    equal(try await ingest(snapshot).inserted, 1, "first insert")
    equal(try await ingest(snapshot).inserted, 0, "repeat import")
    let all = try await library.reader.snapshot(.all, ViewState(unreadOnly: false))
    guard let row = all.entries.first?.id else { return check(false, "article in All") }
    try await library.store.setRead([row], true, history: true)
    try await library.store.setSaved(row, true)
    // An ordinary RSS feed may already cover the same story with an identical GUID.
    let rss = try await library.store.follow(url: "https://example.invalid/feed", title: "RSS",
                                             siteURL: nil, folderID: nil).id
    let parsed = try FeedParser.parse(snapshot.rss(), charset: nil)
    let regular = try await library.store.ingest(feedID: rss, feed: parsed, meta: FetchMetadata(),
                                                 now: now, nextFetch: now + 3600)
    equal(regular.inserted, 1, "same article can belong to another feed")
    let edited = try WeChatArticle(html: page(link + "&scene=4", title: "Updated"))
    let next = try WeChatArticle(html: page(link.replacingOccurrences(of: "mid=50", with: "mid=51")))
    let result = try await ingest(WeChatSnapshot([next, edited]))
    equal(result.updated, 1, "edits in place")
    equal(result.inserted, 1, "new post")
    let saved = try await library.reader.rows([row])[row]
    equal(saved?.title, "Updated", "original row updated")
    check(saved?.isRead == true && saved?.isSaved == true, "read and saved states survive edits")
    let rows = try await library.reader.snapshot(.feed(rss), ViewState(unreadOnly: false))
    equal(rows.entries.count, 1, "no additional posts in RSS")
    let regularRows = try await library.reader.rows(rows.entries.map(\.id))
    equal(regularRows.values.first?.title, first.item.title, "RSS title unchanged")
    equal(regularRows.values.first?.isSaved, false, "RSS saved state unchanged")
}
