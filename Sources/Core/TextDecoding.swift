import Foundation

/// Decode raw feed bytes. Favor the bytes themselves because many feeds declare the wrong encoding.
enum TextDecoding {
    static func decode(_ data: Data, httpCharset: String?) -> String {
        if let s = fromBOM(data) { return s }
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 2 {
            if bytes[0] == 0x3C && bytes[1] == 0 { return String(data: data, encoding: .utf16LittleEndian) ?? "" }
            if bytes[0] == 0 && bytes[1] == 0x3C { return String(data: data, encoding: .utf16BigEndian) ?? "" }
        }
        let ascii = !data.contains { $0 >= 0x80 }
        let declared = [httpCharset, declaredCharset(data)].compactMap { $0 }
        if ascii && !data.contains(0x1B) { return String(decoding: data, as: UTF8.self) }
        if !ascii, let s = String(data: data, encoding: .utf8) { return s }

        for label in declared {
            if let e = encoding(label), e != .utf8, let s = String(data: data, encoding: e) { return s }
        }
        // Replace isolated invalid bytes when the declared encoding is otherwise correct, as in summaries truncated mid-character.
        for label in declared {
            if let e = encoding(label), e != .utf8, let s = lossy(data, e) { return s }
        }
        // For declared UTF-8 with isolated errors, replace the invalid bytes and keep the encoding.
        if declared.contains(where: { encoding($0) == .utf8 }) || declared.isEmpty {
            let s = String(decoding: data, as: UTF8.self)
            let bad = s.unicodeScalars.lazy.filter { $0 == "\u{FFFD}" }.count
            let wide = s.unicodeScalars.lazy.filter { $0.value > 0x7F }.count
            if bad * 100 < wide || bad <= 2 && wide > bad * 4 { return s }
        }
        for e in [gb18030, big5, .shiftJIS, eucKR, .windowsCP1252] {
            if let s = String(data: data, encoding: e) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decode in chunks, replacing invalid bytes with U+FFFD. Return nil if frequent errors suggest the wrong encoding.
    private static func lossy(_ data: Data, _ e: String.Encoding) -> String? {
        var out = "", bad = 0, wide = 0
        // Split safely at “<” and line breaks because neither can occur inside a double-byte character.
        for part in data.split(omittingEmptySubsequences: false, whereSeparator: { $0 == 0x3C }) {
            if !out.isEmpty || part.startIndex != data.startIndex { out += "<" }
            if let s = String(data: Data(part), encoding: e) { out += s; wide += part.lazy.filter { $0 >= 0x80 }.count / 2; continue }
            let bytes = Array(part)
            var i = 0
            while i < bytes.count {
                if bytes[i] < 0x80 { out.unicodeScalars.append(Unicode.Scalar(bytes[i])); i += 1; continue }
                let length = [2, 4, 3].first { i + $0 <= bytes.count && String(data: Data(bytes[i..<i + $0]), encoding: e)?.unicodeScalars.count == 1 }
                if let length {
                    out += String(data: Data(bytes[i..<i + length]), encoding: e)!
                    wide += 1
                    i += length
                } else { out += "\u{FFFD}"; bad += 1; i += 1 }
            }
        }
        return bad * 20 <= wide || bad <= 2 && wide >= 4 ? out : nil
    }

    private static func fromBOM(_ d: Data) -> String? {
        let b = [UInt8](d.prefix(3))
        if b.count == 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { return String(decoding: d.dropFirst(3), as: UTF8.self) }
        if b.count >= 2, b[0] == 0xFF, b[1] == 0xFE { return String(data: d.dropFirst(2), encoding: .utf16LittleEndian) }
        if b.count >= 2, b[0] == 0xFE, b[1] == 0xFF { return String(data: d.dropFirst(2), encoding: .utf16BigEndian) }
        return nil
    }

    private static func declaredCharset(_ d: Data) -> String? {
        let head = String(decoding: d.prefix(1024), as: UTF8.self)
        for pattern in [#"<\?xml[^>]*encoding\s*=\s*["']([^"']+)"#, #"<meta[^>]*charset\s*=\s*["']?([A-Za-z0-9_\-]+)"#] {
            if let r = head.firstMatch(pattern, group: 1) { return r }
        }
        return nil
    }

    private static func cf(_ e: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue)))
    }
    private static let gb18030 = cf(.GB_18030_2000)
    private static let big5 = cf(.big5_HKSCS_1999)
    private static let eucKR = cf(.EUC_KR)

    static func encoding(_ label: String) -> String.Encoding? {
        let l = label.trimmed.lowercased()
        switch l {
        case "utf-8", "utf8": return .utf8
        case "gb2312", "gbk", "x-gbk", "gb18030", "gb_2312-80", "cp936", "chinese": return gb18030
        case "iso-8859-1", "latin1", "ascii", "us-ascii": return .windowsCP1252
        case "big5", "big5-hkscs", "x-x-big5": return big5
        default:
            let e = CFStringConvertIANACharSetNameToEncoding(l as CFString)
            guard e != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(e))
        }
    }
}

extension String {
    func firstMatch(_ pattern: String, group: Int = 0) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              let r = Range(m.range(at: group), in: self) else { return nil }
        return String(self[r])
    }
}
