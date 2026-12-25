import Foundation

/// Parse dates manually to tolerate varied formats. DateFormatter can read a two-digit year as AD 26.
enum FeedDate {
    private static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
                                 "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]
    private static let zones = ["gmt": 0, "ut": 0, "utc": 0, "z": 0, "est": -300, "edt": -240, "cst": -360,
                                "cdt": -300, "mst": -420, "mdt": -360, "pst": -480, "pdt": -420,
                                "bst": 60, "cet": 60, "cest": 120, "jst": 540, "hkt": 480]
    private static let time = #"([0-9]{1,2}):([0-9]{2})(?::([0-9]{2})(?:[.,][0-9]+)?)?"#
    private static let zone = #"\s*((?:GMT|UTC|UT)?[+-](?:[0-9]{1,2}:?[0-9]{2}|[0-9]{1,2})|[A-Za-z]{1,4})?"#
    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }
    private static let rfc822 = re(#"([0-9]{1,2})[\s-]+([A-Za-z]{3})[A-Za-z]*\.?[\s,-]+([0-9]{4}|[0-9]{2})(?:[\s,T]+"# + time + zone + ")?")
    private static let american = re(#"([A-Za-z]{3})[A-Za-z]*\.?\s+([0-9]{1,2}),?\s+([0-9]{4})(?:[\s,]+"# + time + zone + ")?")
    private static let iso = re(#"([0-9]{4})[-/.年]([0-9]{1,2})[-/.月]([0-9]{1,2})日?(?:[T\s]+"# + time + zone + ")?")

    /// - Parameter defaultOffset: Offset in minutes for dates without a time zone.
    static func parse(_ input: String, defaultOffset: Int = 0) -> Timestamp? {
        // Normalize full-width digits and punctuation. The regex accepts only ASCII digits, so Int(...)! below is safe.
        let s = input.trimmed.precomposedStringWithCompatibilityMapping
        let range = NSRange(s.startIndex..., in: s)
        func groups(_ m: NSTextCheckingResult) -> [String?] {
            (1..<m.numberOfRanges).map { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
        }
        var y = 0, mo = 0, d = 0, rest: ArraySlice<String?> = []
        if let m = iso.firstMatch(in: s, range: range) {
            let g = groups(m)
            y = Int(g[0]!)!; mo = Int(g[1]!)!; d = Int(g[2]!)!; rest = g[3...]
        } else if let m = rfc822.firstMatch(in: s, range: range), let month = months[groups(m)[1]!.lowercased()] {
            let g = groups(m)
            d = Int(g[0]!)!; mo = month; y = Int(g[2]!)!; rest = g[3...]
            if g[2]!.count == 2 { y += y <= 68 ? 2000 : 1900 }
        } else if let m = american.firstMatch(in: s, range: range), let month = months[groups(m)[0]!.lowercased()] {
            let g = groups(m)
            mo = month; d = Int(g[1]!)!; y = Int(g[2]!)!; rest = g[3...]
        } else {
            return nil
        }
        let t = Array(rest)
        let h = t[0].flatMap { Int($0) } ?? 0, mi = t[1].flatMap { Int($0) } ?? 0, sec = t[2].flatMap { Int($0) } ?? 0
        guard y >= 1990, y < 10_000, (1...12).contains(mo), (1...31).contains(d), h <= 24, mi < 60, sec <= 60 else { return nil }
        let offset = t[3].flatMap(parseZone) ?? defaultOffset
        return days(y, mo, d) * 86_400 + Int64(h * 3600 + mi * 60 + sec - offset * 60)
    }

    /// Accept “+08:00”, “+0800”, “+8”, “GMT+8”, and time zone abbreviations.
    private static func parseZone(_ z: String) -> Int? {
        guard let i = z.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return zones[z.lowercased()] }
        let digits = z[i...].dropFirst().filter { $0 != ":" }
        let split = digits.count > 2 ? digits.count - 2 : digits.count
        guard let hours = Int(digits.prefix(split)), hours <= 14 else { return nil }
        let total = hours * 60 + (Int(digits.dropFirst(split)) ?? 0)
        return z[i] == "-" ? -total : total
    }

    /// Days since 1970-01-01 for a Gregorian date.
    private static func days(_ y: Int, _ m: Int, _ d: Int) -> Int64 {
        let y = m <= 2 ? y - 1 : y
        let era = y / 400, yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        return Int64(era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468)
    }
}
