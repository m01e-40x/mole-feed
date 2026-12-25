import Foundation
import libxml2

/// Rebuild untrusted article HTML using only allowed tags and attributes.
/// Generate all markup here and escape every text node and attribute value.
struct HTMLSanitizer {
    struct Output: Sendable {
        var html = ""
        /// Original image URLs allowed through rrimg. The page contains only their indices.
        var images: [String] = []
        var cjkRatio = 0.0
    }

    private static let allowed: Set<String> = ["p", "br", "hr", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "dl", "dt", "dd",
        "blockquote", "pre", "code", "kbd", "samp", "var", "table", "caption", "thead", "tbody", "tfoot", "tr", "td", "th", "colgroup", "col",
        "figure", "figcaption", "a", "img", "b", "strong", "i", "em", "u", "s", "del", "ins", "sub", "sup", "small", "mark", "abbr", "cite", "q",
        "div", "section", "article", "span", "details", "summary", "time", "ruby", "rt", "rp", "wbr"]
    private static let dropped: Set<String> = ["script", "style", "noscript", "form", "input", "button", "select", "textarea", "object", "embed",
        "applet", "svg", "math", "meta", "link", "base", "title", "head", "template", "canvas", "frame", "frameset", "map", "area"]
    private static let void: Set<String> = ["br", "hr", "img", "col", "wbr"]
    private static let maxDepth = 180

    private let base: URL?
    private let dropTitle: String?
    private var out = Output()
    private var cjk = 0, letters = 0

    static func clean(_ html: String, base: String?, title: String? = nil) -> Output {
        guard let doc = HTMLDocument(html) else { return Output() }
        var s = HTMLSanitizer(base: base.flatMap { URL(string: $0) }, title: title)
        s.emit(doc.root, 0, pre: false)
        s.out.cjkRatio = s.letters == 0 ? 0 : Double(s.cjk) / Double(s.letters)
        return s.out
    }

    private init(base: URL?, title: String?) { self.base = base; dropTitle = title.map(HTMLText.collapse) }

    private mutating func emit(_ n: XNode, _ depth: Int, pre: Bool) {
        if n.pointee.type == XML_TEXT_NODE || n.pointee.type == XML_CDATA_SECTION_NODE {
            guard let c = n.pointee.content else { return }
            let s = String(cString: c)
            for u in s.unicodeScalars where u.properties.isAlphabetic { letters += 1; if SearchText.isCJK(u) { cjk += 1 } }
            out.html += HTMLText.escape(s)
            return
        }
        guard n.isElement else { return }
        let name = n.name.lowercased()
        if Self.dropped.contains(name) { return }
        // Keep only text in excessively deep malformed trees to prevent stack overflow.
        if depth > Self.maxDepth { out.html += HTMLText.escape(n.text); return }
        switch name {
        case "img": image(n); return
        case "iframe", "video", "audio": embed(n, name); return
        case "h1", "h2":
            // Some feeds repeat the title at the start of the body.
            if let t = dropTitle, out.html.count < 400, HTMLText.collapse(n.text) == t { return }
        default: break
        }
        guard Self.allowed.contains(name) else { children(n, depth, pre: pre); return }
        if name == "table" { out.html += "<div class=\"scroll\">" }
        out.html += "<\(name)\(attributes(n, name))>"
        if !Self.void.contains(name) {
            children(n, depth, pre: pre || name == "pre")
            out.html += "</\(name)>"
        }
        if name == "table" { out.html += "</div>" }
    }

    private mutating func children(_ n: XNode, _ depth: Int, pre: Bool) {
        var c = n.pointee.children
        while let k = c { emit(k, depth + 1, pre: pre); c = k.pointee.next }
    }

    private func attributes(_ n: XNode, _ name: String) -> String {
        var s = ""
        func add(_ k: String, _ v: String) { s += " \(k)=\"\(HTMLText.escape(v))\"" }
        if let id = (n.attr("id") ?? (name == "a" ? n.attr("name") : nil))?.nonEmpty { add("id", "a-" + id) }
        switch name {
        case "a":
            if let href = n.attr("href")?.trimmed.nonEmpty {
                if let anchor = localAnchor(href) { add("href", "#a-" + anchor) } else if let u = link(href) { add("href", u) }
            }
        case "td", "th":
            for k in ["colspan", "rowspan"] { if let v = n.attr(k).flatMap({ Int($0) }), (2...100).contains(v) { add(k, "\(v)") } }
            if let v = n.attr("align")?.lowercased(), ["left", "center", "right"].contains(v) { add("class", "al-\(v)") }
        case "ol":
            if let v = n.attr("start").flatMap({ Int($0) }) { add("start", "\(v)") }
        case "abbr": if let v = n.attr("title") { add("title", v) }
        case "details": if n.attr("open") != nil { s += " open" }
        default: break
        }
        return s
    }

    /// In-page links such as tables of contents and footnotes.
    private func localAnchor(_ href: String) -> String? {
        if href.hasPrefix("#") { return href.count > 1 ? String(href.dropFirst()).removingPercentEncoding : nil }
        guard let u = URL(string: href, relativeTo: base)?.absoluteURL, let f = u.fragment(percentEncoded: false)?.nonEmpty, let base,
              Identity.normalize(u.absoluteString) == Identity.normalize(base.absoluteString) else { return nil }
        return f
    }

    private func link(_ s: String) -> String? {
        guard let u = URL(string: s, relativeTo: base)?.absoluteURL, let scheme = u.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return nil }
        return u.absoluteString
    }

    private mutating func image(_ n: XNode) {
        guard let raw = HTMLText.imageSource(n) else { return }
        let w = n.attr("width").flatMap { Double($0.replacingOccurrences(of: "px", with: "").trimmed) }
        let h = n.attr("height").flatMap { Double($0.replacingOccurrences(of: "px", with: "").trimmed) }
        if let w, w <= 1 { return }
        if let h, h <= 1 { return }
        let alt = HTMLText.escape(n.attr("alt") ?? "")
        if raw.hasPrefix("data:image/"), raw.count < 2_000_000, !raw.hasPrefix("data:image/svg") {
            out.html += "<img src=\"\(HTMLText.escape(raw))\" alt=\"\(alt)\">"
            return
        }
        guard let u = URL(string: raw, relativeTo: base)?.absoluteURL, ["http", "https"].contains(u.scheme?.lowercased()) else { return }
        // Reserve space when dimensions are known. The script sets src as the image approaches the viewport.
        var size = ""
        let kind = (n.attr("class") ?? "").lowercased()
        if kind.contains("wp-smiley") || kind.split(separator: " ").contains("emoji") || u.path.contains("/images/core/emoji/") || w == nil && (h ?? 99) <= 32 {
            // Size emoji and small inline icons to match the text.
            size = " class=\"emoji\""
        } else if let w, h == nil, w < 20_000 { size = " width=\"\(Int(w))\" class=\"unsized\"" } else if let w, let h, w > 0, h > 0, w < 20_000, h < 20_000 { size = " width=\"\(Int(w))\" height=\"\(Int(h))\"" } else { size = " class=\"unsized\"" }
        out.html += "<img data-rr=\"\(out.images.count)\" alt=\"\(alt)\"\(size)>"
        out.images.append(u.absoluteString)
    }

    /// Replace embedded media such as videos with links that open in the browser.
    private mutating func embed(_ n: XNode, _ name: String) {
        let src = n.attr("src")?.nonEmpty ?? n.attr("data-src")?.nonEmpty ?? n.elements.first { $0.name == "source" }?.attr("src")
        guard var u = src.flatMap(link), !u.hasPrefix("mailto:") else { return }
        if let id = u.firstMatch(#"(?:youtube(?:-nocookie)?\.com/embed/)([\w-]{6,})"#, group: 1) { u = "https://www.youtube.com/watch?v=\(id)" }
        let host = URL(string: u)?.host() ?? u
        let kind = name == "audio" ? "Audio" : name == "video" ? "Video" : "Embedded content"
        out.html += "<p class=\"embed\"><a href=\"\(HTMLText.escape(u))\">\(kind) · \(HTMLText.escape(host))</a></p>"
    }
}
