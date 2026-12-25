import Foundation
import libxml2

typealias XNode = UnsafeMutablePointer<xmlNode>

/// Read-only access to libxml2 nodes.
extension UnsafeMutablePointer where Pointee == xmlNode {
    var isElement: Bool { pointee.type == XML_ELEMENT_NODE }
    var name: String { pointee.name.map { String(cString: $0) } ?? "" }
    var namespace: String? { pointee.ns.flatMap { $0.pointee.href }.map { String(cString: $0) } }
    var prefix: String? { pointee.ns.flatMap { $0.pointee.prefix }.map { String(cString: $0) } }

    var children: [XNode] {
        var out: [XNode] = [], n = pointee.children
        while let c = n { out.append(c); n = c.pointee.next }
        return out
    }
    var elements: [XNode] { children.filter(\.isElement) }

    var text: String {
        guard let p = xmlNodeGetContent(self) else { return "" }
        defer { xmlFree(p) }
        return String(cString: p)
    }

    /// Match attribute names case-insensitively and ignore namespaces.
    func attr(_ key: String) -> String? {
        var a = pointee.properties
        while let p = a {
            if xmlStrcasecmp(p.pointee.name, key) == 0 {
                guard let v = xmlNodeListGetString(pointee.doc, p.pointee.children, 1) else { return "" }
                defer { xmlFree(v) }
                return String(cString: v)
            }
            a = p.pointee.next
        }
        return nil
    }

    var innerXML: String {
        guard let buffer = xmlBufferCreate() else { return "" }
        defer { xmlBufferFree(buffer) }
        for c in children { xmlNodeDump(buffer, pointee.doc, c, 0, 0) }
        return xmlBufferContent(buffer).map { String(cString: $0) } ?? ""
    }
}

/// Try strict XML parsing first. On failure, repair common errors and retry in recovery mode.
final class XMLDocument {
    private let doc: xmlDocPtr
    let root: XNode
    let recovered: Bool

    init?(_ source: String) {
        let text = XMLDocument.clean(source)
        let base = Int32(XML_PARSE_NONET.rawValue | XML_PARSE_NOERROR.rawValue | XML_PARSE_NOWARNING.rawValue
                         | XML_PARSE_NOCDATA.rawValue | XML_PARSE_IGNORE_ENC.rawValue)
        var parsed = XMLDocument.read(text, base)
        var usedRecovery = false
        if parsed == nil {
            usedRecovery = true
            parsed = XMLDocument.read(XMLDocument.repair(text), base | Int32(XML_PARSE_RECOVER.rawValue))
        }
        guard let d = parsed else { return nil }
        guard let r = xmlDocGetRootElement(d) else { xmlFreeDoc(d); return nil }
        doc = d; root = r; recovered = usedRecovery
    }

    deinit { xmlFreeDoc(doc) }

    private static func read(_ s: String, _ options: Int32) -> xmlDocPtr? {
        var s = s
        return s.withUTF8 { p in
            guard let b = p.baseAddress else { return nil }
            return b.withMemoryRebound(to: CChar.self, capacity: p.count) { xmlReadMemory($0, Int32(p.count), nil, "UTF-8", options) }
        }
    }

    /// Strip invalid XML characters and the entire DOCTYPE to prevent external file access and entity expansion.
    private static func clean(_ s: String) -> String {
        guard let start = s.firstIndex(of: "<") else { return "" }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(s.unicodeScalars.count)
        for u in s[start...].unicodeScalars {
            switch u.value {
            case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: scalars.append(u)
            default: break
            }
        }
        var t = String(scalars)
        t = t.replacingOccurrences(of: #"&#(?:x0*(?:[0-8bcef]|1[0-9a-f])|0*(?:[0-8]|1[124-9]|2[0-9]|3[01]));"#,
                                   with: "", options: [.regularExpression, .caseInsensitive])
        if let r = t.range(of: "<!DOCTYPE", options: .caseInsensitive), t.distance(from: t.startIndex, to: r.lowerBound) < 2048 {
            var i = r.upperBound, depth = 0
            while i < t.endIndex {
                let c = t[i]
                if c == "[" { depth += 1 } else if c == "]" { depth -= 1 } else if c == ">" && depth <= 0 { break }
                i = t.index(after: i)
            }
            if i < t.endIndex { t.removeSubrange(r.lowerBound...i) }
        }
        return t
    }

    /// Outside CDATA and comments, convert bare ampersands and named HTML entities to valid XML.
    /// Using recovery mode directly can silently drop query parameter names from links.
    private static func repair(_ s: String) -> String {
        var out = "", rest = s[...]
        while !rest.isEmpty {
            let cdata = rest.range(of: "<![CDATA["), comment = rest.range(of: "<!--")
            let next = [cdata, comment].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
            guard let next else { out += fixEntities(String(rest)); break }
            out += fixEntities(String(rest[..<next.lowerBound]))
            let end = rest.range(of: next == cdata ? "]]>" : "-->", range: next.upperBound..<rest.endIndex)?.upperBound ?? rest.endIndex
            out += rest[next.lowerBound..<end]
            rest = rest[end...]
        }
        return out
    }

    private static let entity = try! NSRegularExpression(pattern: "&(#[0-9]+;|#x[0-9a-f]+;|[a-z][a-z0-9]*;)?", options: .caseInsensitive)

    private static func fixEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = "", last = s.startIndex
        for m in entity.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            let r = Range(m.range, in: s)!
            out += s[last..<r.lowerBound]
            last = r.upperBound
            let whole = String(s[r])
            if whole.hasPrefix("&#") || ["&amp;", "&lt;", "&gt;", "&quot;", "&apos;"].contains(whole) { out += whole; continue }
            if whole.count > 2, let e = htmlEntityLookup(String(whole.dropFirst().dropLast())), let u = Unicode.Scalar(e.pointee.value) {
                out += "&#\(u.value);"
            } else {
                out += "&amp;" + whole.dropFirst()
            }
        }
        return out + s[last...]
    }
}

/// Parse an HTML fragment or web page.
final class HTMLDocument {
    private let doc: htmlDocPtr
    let root: XNode

    init?(_ html: String) {
        var s = html.replacingOccurrences(of: "\0", with: "")
        let options = Int32(HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NONET.rawValue)
        let d: htmlDocPtr? = s.withUTF8 { p in
            guard let b = p.baseAddress, p.count > 0 else { return nil }
            return b.withMemoryRebound(to: CChar.self, capacity: p.count) { htmlReadMemory($0, Int32(p.count), nil, "UTF-8", options) }
        }
        guard let d else { return nil }
        guard let r = xmlDocGetRootElement(d) else { xmlFreeDoc(d); return nil }
        doc = d; root = r
    }

    deinit { xmlFreeDoc(doc) }

    /// Visit elements in document order. Return false to skip children. Iteration avoids stack overflow on deeply nested malformed input.
    func walk(_ visit: (XNode) -> Bool) {
        var node: XNode? = root
        while let n = node {
            if visit(n), let c = n.pointee.children { node = c; continue }
            var up: XNode? = n
            while let u = up, u != root, u.pointee.next == nil { up = u.pointee.parent }
            guard let u = up, u != root else { return }
            node = u.pointee.next
        }
    }
}
