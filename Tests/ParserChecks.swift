import Foundation

private func rss(_ items: String, channel: String = "", header: String = "<?xml version=\"1.0\"?>") -> String {
    "\(header)<rss version=\"2.0\" xmlns:content=\"http://purl.org/rss/1.0/modules/content/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:media=\"http://search.yahoo.com/mrss/\"><channel><title>T</title><link>https://site.example/</link>\(channel)\(items)</channel></rss>"
}

func parserChecks() async {
    let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))

    await section("Encodings") {
        func title(_ d: Data, _ charset: String? = nil) throws -> String? { try FeedParser.parse(d, charset: charset).items.first?.title }
        let doc = { (e: String, t: String) in rss("<item><title>\(t)</title></item>", header: "<?xml version=\"1.0\" encoding=\"\(e)\"?>") }
        equal(try title(doc("gbk", "安全漏洞").data(using: gb)!), "安全漏洞", "GBK declared")
        equal(try title(doc("gb2312", "朱镕基").data(using: gb)!), "朱镕基", "gb2312 with a character outside it")
        equal(try title(doc("utf-8", "安全漏洞预警信息").data(using: gb)!), "安全漏洞预警信息", "GBK mislabelled as UTF-8")
        equal(try title(Data(doc("gb2312", "安全漏洞").utf8)), "安全漏洞", "UTF-8 mislabelled as gb2312")
        equal(try title(doc("utf-8", "安全").data(using: gb)!, "gbk"), "安全", "HTTP charset wins when bytes agree")
        equal(try title(doc("big5", "資訊安全").data(using: big5)!), "資訊安全", "Big5")
        equal(try title(doc("utf-16", "安全").data(using: .utf16)!), "安全", "UTF-16")
        equal(try title(Data([0xEF, 0xBB, 0xBF]) + Data(doc("utf-8", "é").utf8)), "é", "UTF-8 BOM")
        var broken = Data(doc("utf-8", "很长的一段正常中文内容用来测试坏字节").utf8)
        let i = broken.range(of: Data("测试".utf8))!.lowerBound
        broken.insert(0xFF, at: i)
        var cut = doc("gb2312", "安全漏洞预警信息第一条").data(using: gb)!
        cut.insert(0xB0, at: cut.range(of: Data("</title>".utf8))!.lowerBound)
        check(try title(cut)?.hasPrefix("安全漏洞预警信息第一条") == true, "half a character at the end of GBK text")
        check(try title(broken)?.contains("很长的一段正常中文内容用来") == true, "one bad byte keeps the rest")
    }

    await section("Malformed XML") {
        var f = try FeedParser.parse(rss("<item><title>a</title><link>https://mp.weixin.qq.com/s?__biz=A&mid=1&idx=2</link></item><item><title>caf&eacute; &nbsp;x</title></item>"))
        equal(f.items.first?.link, "https://mp.weixin.qq.com/s?__biz=A&mid=1&idx=2", "bare & keeps parameters")
        equal(f.items.last?.title, "café x", "HTML entities")
        f = try FeedParser.parse(rss("<item><title>x</title><description><![CDATA[<p>before\u{8}after</p>]]></description></item>"))
        check(f.items.first?.html.contains("beforeafter") == true, "control character in CDATA")
        f = try FeedParser.parse("\n\n " + rss("<item><title>x</title></item>"))
        equal(f.items.count, 1, "blank lines before the declaration")
        f = try FeedParser.parse("<rss><channel><title>T</title><item><title>x</title><dc:creator>Bill</dc:creator></item></channel></rss>")
        equal(f.items.first?.author, "Bill", "undeclared prefix")
        f = try FeedParser.parse(String(rss("<item><title>one</title></item><item><title>two</title><description>abc</description></item>").dropLast(40)))
        equal(f.items.first?.title, "one", "truncated file")
        let secret = try temporary().appending(path: "secret.txt")
        try "TOPSECRET".write(to: secret, atomically: true, encoding: .utf8)
        f = try FeedParser.parse("<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY x SYSTEM \"\(secret.absoluteString)\">]><rss><channel><title>T</title><item><title>a&x;b</title></item></channel></rss>")
        check(f.items.first.map { !$0.title.contains("TOPSECRET") } == true, "external entities are not read")
        do { _ = try FeedParser.parse("<!DOCTYPE html><html><body>Login</body></html>"); check(false, "HTML rejected") } catch { check(true, "HTML rejected") }
    }

    await section("RSS, Atom, RDF and JSON Feed") {
        var f = try FeedParser.parse(rss("""
        <item><title>XSS via <script> tag</title></item>
        """.replacingOccurrences(of: "<script>", with: "&lt;script&gt;") + "<item><title><![CDATA[<b>Bold</b> A &amp; B]]></title><author>info@x.com (The Hacker News)</author><guid isPermaLink=\"false\">abc</guid><media:thumbnail url=\"https://i/s.jpg\" width=\"70\"/><media:thumbnail url=\"https://i/l.jpg\" width=\"700\"/></item><item><guid>https://site.example/p</guid><description>line one\nline two</description></item>"))
        equal(f.items[0].title, "XSS via <script> tag", "literal <script> in a title survives")
        equal(f.items[1].title, "Bold A & B", "inline tags removed")
        equal(f.items[1].author, "The Hacker News", "author name in brackets")
        equal(f.items[1].images.first, "https://i/l.jpg", "largest thumbnail first")
        check(f.items[1].link == nil, "non-permalink guid is not a link")
        equal(f.items[2].link, "https://site.example/p", "permalink guid")
        equal(f.items[2].html, "<p>line one</p><p>line two</p>", "plain text keeps line breaks")
        f = try FeedParser.parse("<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns=\"http://purl.org/rss/1.0/\"><channel><title>R</title></channel><item rdf:about=\"https://r/1\"><title>one</title><link>https://r/1</link></item></rdf:RDF>")
        equal(f.items.first?.guid, "https://r/1", "RSS 1.0")
        f = try FeedParser.parse("<feed xmlns=\"http://www.w3.org/2005/Atom\" xml:base=\"https://a/\"><title>A</title><author><name>Ann</name></author><link rel=\"self\" href=\"https://a/atom\"/><link href=\"https://a/\"/><entry><id>1</id><title type=\"html\">a &amp;lt;b&amp;gt;</title><link href=\"p/1\"/><content type=\"xhtml\"><div xmlns=\"http://www.w3.org/1999/xhtml\"><p>Hi</p></div></content><updated>2026-12-24T10:00:00Z</updated></entry></feed>")
        equal(f.siteURL, "https://a/", "Atom alternate link")
        equal(f.items.first?.title, "a <b>", "Atom html title")
        check(f.items.first?.html.contains("<p>Hi</p>") == true, "Atom xhtml")
        equal(f.items.first?.author, "Ann", "feed author is inherited")
        f = try FeedParser.parse("{\"version\":\"https://jsonfeed.org/version/1.1\",\"title\":\"J\",\"expired\":true,\"items\":[{\"id\":7,\"content_text\":\"a<b\"},{\"title\":\"no id\"}]}")
        equal(f.items.map(\.guid), ["7"], "JSON Feed numeric id; items without id dropped")
        check(f.expired, "JSON Feed expired")
    }

    await section("Dates") {
        let base: Timestamp = 1_798_106_400 // 2026-12-24 10:00:00 UTC
        equal(FeedDate.parse("Thu, 24 Dec 2026 10:00:00 GMT"), base, "RFC 822")
        equal(FeedDate.parse("Mon, 24 Dec 26 10:00:00 +0000"), base, "two-digit year and wrong weekday")
        equal(FeedDate.parse("Thu, 24 Dec 2026 05:00:00 EST"), base, "EST")
        equal(FeedDate.parse("2026-12-24T18:00:00+08:00"), base, "RFC 3339")
        equal(FeedDate.parse("2026-12-24T10:00:00.123Z"), base, "fractional seconds")
        equal(FeedDate.parse("2026-12-24 18:00:00", defaultOffset: 480), base, "no zone in a Chinese feed")
        equal(FeedDate.parse("2026年12月24日 18:00", defaultOffset: 480), base, "Chinese date")
        equal(FeedDate.parse("December 24, 2026"), base - 36_000, "American date")
        check(FeedDate.parse("Thu, 01 Jan 1970 00:00:00 GMT") == nil, "1970 means no date")
        check(FeedDate.parse("yesterday") == nil, "garbage")
        equal(FeedDate.parse("２０２６-１２-２４Ｔ１０：００：００Z"), base, "full-width digits")
        check(FeedDate.parse("۲۰۲۶-۱۲-۲۴") == nil && FeedDate.parse("۲۴ Dec ۲۰۲۶ ۱۰:۰۰") == nil, "other digits do not crash")
        equal(FeedDate.parse("Thu Dec 24 2026 18:00:00 GMT+0800"), base, "JavaScript date")
        equal(FeedDate.parse("Thu, 24 Dec 2026 18:00:00 GMT+8"), base, "GMT+8")
        equal(FeedDate.parse("Thu, 24 Dec 2026 07:00:00 -300"), base, "three-digit offset")
    }

    await section("Sanitizer") {
        let evil = """
        <h1>Title</h1><p onclick="x()" style="color:#fff">Hi <a href="javascript:alert(1)">bad</a> <a href="/rel">rel</a> <a href="#fn1">note</a></p>
        <script>alert(1)</script><img src="x.png" onerror="alert(1)"><img src="p.gif" width="1" height="1"><img src="blank.gif" data-src="https://mmbiz.qpic.cn/a/0?wx_fmt=png">
        <iframe src="https://www.youtube.com/embed/abcdefg1234"></iframe><svg><script>1</script></svg><form><input></form><li id="fn1">note</li><table><tr><td colspan="2">c</td></tr></table><style>p{display:none}</style>
        <a href="data:text/html,<script>1</script>">d</a><p>"&lt;img src=x onerror=1&gt;"</p>
        """
        let o = HTMLSanitizer.clean(evil, base: "https://site.example/post", title: "Title")
        for bad in ["<script", "onclick", "onerror=\"", "javascript:", "style=", "<iframe", "<svg", "<form", "<input", "<style", "data:text", "<h1", "<img src=x"] {
            check(!o.html.contains(bad), "removes \(bad)")
        }
        check(o.html.contains("href=\"https://site.example/rel\""), "relative link")
        check(o.html.contains("href=\"#a-fn1\"") && o.html.contains("id=\"a-fn1\""), "footnote link")
        equal(o.images, ["https://site.example/x.png", "https://mmbiz.qpic.cn/a/0?wx_fmt=png"], "images collected, pixel removed, lazy source used")
        check(o.html.contains("https://www.youtube.com/watch?v=abcdefg1234"), "video becomes a link")
        check(o.html.contains("<div class=\"scroll\"><table>"), "tables scroll")
        let deep = String(repeating: "<div>", count: 60_000) + "deep" + String(repeating: "</div>", count: 60_000)
        check(HTMLSanitizer.clean(deep, base: nil).html.count > 0, "deep nesting does not crash")
        let nested = String(repeating: "<div>", count: 220) + "deep" + String(repeating: "</div>", count: 220)
        equal(HTMLText.extract(nested).text, "deep", "text inside 220 nested elements")
        check(HTMLSanitizer.clean(nested, base: nil).html.contains("deep"), "sanitizer keeps it too")
    }

    await section("OPML") {
        let source = """
        <opml version="1.0"><body><outline text="Sec"><outline TYPE="rss" text="A" xmlURL="https://a.example/feed?x=1&y=2" htmlUrl="https://a.example"/>
        <outline text="Deep"><outline text="B" xmlUrl="https://b.example/feed"/></outline></outline><outline title="News"><outline text="A again" xmlUrl="http://a.example/feed?x=1&amp;y=2"/></outline>
        <outline text="C" xmlUrl="https://c.example/feed"/><outline text="Bad" xmlUrl="ftp://bad"/></body></opml>
        """
        let o = try OPML.parse(Data(source.utf8))
        equal(o.feeds.map(\.title), ["A", "B", "C"], "feeds")
        equal(o.feeds[0].url, "https://a.example/feed?x=1&y=2", "bare & in address")
        equal(o.feeds[0].folders, ["Sec", "News"], "one feed in two folders")
        equal(o.feeds[1].folders, ["Sec / Deep"], "nested folders are flattened")
        equal(o.invalid, ["Bad"], "invalid address")
        do { _ = try OPML.parse(Data("hello".utf8)); check(false, "rejects other files") } catch { check(true, "rejects other files") }
    }

    await section("Finding followed feeds") {
        func feed(_ id: Int64, _ name: String, _ site: String) -> Feed {
            Feed(id: id, url: "https://bridge.example/\(id)", siteURL: site, title: name, customTitle: nil, position: 0, isFavorite: false, iconURL: nil, imageURL: nil, lastSuccessAt: nil, lastError: nil, errorCount: 0, firstErrorAt: nil, stopped: false)
        }
        var s = Subscriptions()
        for f in [feed(1, "奇安信威胁情报中心", "https://ti.qianxin.com"), feed(2, "奇安信 X 实验室", "https://blog.xlab.qianxin.com"), feed(3, "AWS Security Blog", "https://aws.amazon.com/blogs"),
                  feed(4, "Datadog Security Labs【CloudSec】", "https://securitylabs.datadoghq.com"), feed(5, "重庆网安", "https://cq.example"), feed(6, "ＦＵＬＬ Disclosure", "https://seclists.org"), feed(7, "信X实验室", "https://x.example")] { s.feeds[f.id] = f }
        let i = FeedIndex(s)
        equal(Set(i.matchingFeeds("qax")), [1, 2], "pinyin initials")
        equal(Set(i.matchingFeeds("奇安信")), [1, 2], "Chinese")
        equal(i.matchingFeeds("qianxin 威胁"), [1], "several words, name and domain")
        equal(i.matchingFeeds("SECURITY").sorted(), [3, 4], "case-insensitive; matches inside names and domains")
        equal(i.matchingFeeds("chongqing"), [5], "context-dependent pinyin")
        equal(i.matchingFeeds("full dis"), [6], "full-width letters")
        equal(i.matchingFeeds("shiyan").sorted(), [2, 7], "full pinyin next to Latin letters")
        equal(i.matchingFeeds("zzz"), [], "no match")
        equal(i.matchingFeeds("").count, 7, "empty query keeps everything")
    }
}
