import Foundation
import libxml2

/// Extract plain text, a summary, and candidate images from article HTML.
enum HTMLText {
    private static let skipped: Set<String> = ["script", "style", "noscript", "iframe", "svg", "head", "template", "button", "select", "textarea"]
    private static let blocks: Set<String> = ["p", "div", "br", "li", "ul", "ol", "tr", "td", "th", "table", "h1", "h2", "h3", "h4", "h5", "h6",
                                              "blockquote", "pre", "section", "article", "figure", "figcaption", "hr", "dt", "dd", "header", "footer"]

    struct Extract { var text = ""; var images: [String] = [] }

    static func extract(_ html: String, limit: Int = Tuning.indexedBodyLimit) -> Extract {
        var out = Extract()
        guard html.contains("<") || html.contains("&") else {
            out.text = collapse(String(html.prefix(limit)))
            return out
        }
        guard let doc = HTMLDocument(html) else { return out }
        var text = "", count = 0
        doc.walk { n in
            if n.pointee.type == XML_TEXT_NODE || n.pointee.type == XML_CDATA_SECTION_NODE {
                if count < limit, let c = n.pointee.content {
                    let s = String(cString: c)
                    text += s
                    count += s.utf8.count
                }
                return true
            }
            guard n.isElement else { return false }
            let name = n.name.lowercased()
            if skipped.contains(name) { return false }
            if blocks.contains(name) { text += " " }
            if name == "img", out.images.count < 6, let src = imageSource(n), usable(n, src) { out.images.append(src) }
            return true
        }
        out.text = collapse(text)
        return out
    }

    /// Lazy-loaded images often store the real URL in a data-* attribute and a placeholder in src.
    static func imageSource(_ n: XNode) -> String? {
        for key in ["data-src", "data-original", "data-lazy-src", "data-actualsrc", "data-original-src"] {
            if let v = n.attr(key)?.trimmed.nonEmpty, !v.hasPrefix("data:") { return v }
        }
        if let v = n.attr("src")?.trimmed.nonEmpty { return v }
        return n.attr("srcset")?.split(separator: ",").last?.split(separator: " ").first.map(String.init)
    }

    private static func usable(_ n: XNode, _ src: String) -> Bool {
        if src.hasPrefix("data:") { return false }
        for key in ["width", "height"] {
            if let v = n.attr(key), let size = Double(v.trimmed.replacingOccurrences(of: "px", with: "")), size <= 80 { return false }
        }
        return isContentImage(src)
    }

    static func isContentImage(_ src: String) -> Bool {
        let l = src.lowercased()
        return !["gravatar.com", "wx.qlogo.cn", "/emoji/", "feedburner.com/~", "/pixel", "doubleclick", "stats.wordpress", "s.w.org/images/core/emoji", "feeds.feedburner"]
            .contains { l.contains($0) }
    }

    static func collapse(_ s: String) -> String {
        var out = String.UnicodeScalarView(), space = false
        for u in s.unicodeScalars {
            if u.properties.isWhitespace || u == "\u{200B}" || u == "\u{FEFF}" { space = !out.isEmpty; continue }
            if space { out.append(" "); space = false }
            out.append(u)
        }
        return String(out)
    }

    static func summary(_ text: String) -> String {
        text.count <= Tuning.summaryLength ? text : String(text.prefix(Tuning.summaryLength)).trimmed + "…"
    }

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for c in s.unicodeScalars {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }
}
