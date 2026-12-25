import Foundation

/// Text processing shared by full-text indexing and search.
/// The unicode61 tokenizer groups consecutive Chinese characters into one token. Surround each CJK character with spaces before indexing.
/// Search for the resulting tokens as a phrase so even one- or two-character Chinese terms match.
enum SearchText {
    static func isCJK(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x323AF: true
        default: false
        }
    }

    static func normalize(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping.lowercased()
    }

    static func index(_ s: String) -> String { spaced(normalize(s)) }

    private static func spaced(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if isCJK(u) { out.append(" "); out.append(u); out.append(" ") } else { out.append(u) }
        }
        return String(out)
    }

    struct Query: Sendable {
        var match: String
        /// Terms to highlight.
        var terms: [String]
        /// Tokenization drops symbols (C++ becomes c), so verify these terms against the original text as well.
        var verify: [String]
    }

    /// Return nil if there is no searchable text.
    static func parse(_ input: String, titleOnly: Bool = false) -> Query? {
        var parts: [String] = [], terms: [String] = [], verify: [String] = []
        for (raw, quoted) in split(input) {
            let term = normalize(raw).trimmed
            let letters = CharacterSet.alphanumerics
            guard term.unicodeScalars.contains(where: { letters.contains($0) }),
                  let first = term.unicodeScalars.first, let last = term.unicodeScalars.last else { continue }
            let symbolic = !letters.contains(first) || !letters.contains(last)
            let body = spaced(term).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .replacingOccurrences(of: "\"", with: "\"\"")
            let prefix = !quoted && !symbolic && !isCJK(last)
            parts.append("\"\(body)\"" + (prefix ? "*" : ""))
            terms.append(term)
            if symbolic { verify.append(term) }
        }
        guard !parts.isEmpty else { return nil }
        let all = parts.joined(separator: " AND ")
        return Query(match: titleOnly ? "title : (\(all))" : all, terms: terms, verify: verify)
    }

    private static func split(_ input: String) -> [(String, Bool)] {
        var out: [(String, Bool)] = [], current = "", inQuote = false
        func flush(_ quoted: Bool) {
            if !current.trimmed.isEmpty { out.append((current, quoted)) }
            current = ""
        }
        for c in input {
            if c == "\"" || c == "“" || c == "”" {
                flush(inQuote)
                inQuote.toggle()
            } else if c.isWhitespace && !inQuote {
                flush(false)
            } else {
                current.append(c)
            }
        }
        flush(false)
        return out
    }

    /// Extract a snippet around the matching term to show why the article matched.
    static func snippet(_ text: String, terms: [String], length: Int = Tuning.summaryLength) -> String? {
        for t in terms {
            guard let r = text.range(of: t, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) else { continue }
            let start = text.index(r.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            return (start > text.startIndex ? "…" : "") + text[start..<end]
        }
        return nil
    }
}
