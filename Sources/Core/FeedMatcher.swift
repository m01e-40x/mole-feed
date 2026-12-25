import Foundation

/// 按名称查找已订阅的源。侧栏筛选框、Go to… 和搜索页共用。
/// 支持中文、英文、域名、文件夹名，以及拼音全拼和首字母。
struct FeedMatcher: Sendable {
    struct Entry: Sendable {
        var texts: [String]
        var pinyin: String
        var initials: String
        /// 每个音节在全拼中的起始位置，用来避免从音节中间开始匹配。
        var starts: Set<Int>
    }

    static func fold(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    static func entry(name: String, others: [String?]) -> Entry {
        let folded = fold(name)
        var pinyin = "", initials = "", starts: Set<Int> = []
        if folded.unicodeScalars.contains(where: SearchText.isCJK) {
            // 整句转换，让系统按上下文处理多音字；相邻汉字的音节会以空格分隔。
            // 汉字与字母相邻处补空格，否则“信X”会被当成一个音节。
            var padded = "", previous: Bool?
            for u in folded.unicodeScalars {
                let cjk = SearchText.isCJK(u)
                if let previous, previous != cjk { padded += " " }
                padded.unicodeScalars.append(u)
                previous = cjk
            }
            let m = NSMutableString(string: padded)
            CFStringTransform(m, nil, kCFStringTransformMandarinLatin, false)
            CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
            for syllable in (m as String).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                starts.insert(pinyin.count)
                pinyin += syllable
                initials.append(syllable.first!)
            }
        }
        return Entry(texts: [folded] + others.compactMap { $0.map(fold) }, pinyin: pinyin, initials: initials, starts: starts)
    }

    static func tokens(_ query: String) -> [String] { fold(query).split(whereSeparator: \.isWhitespace).map(String.init) }

    /// 0 表示不匹配；数值越大越靠前。
    static func score(_ e: Entry, _ tokens: [String]) -> Int {
        guard !tokens.isEmpty else { return 1 }
        var total = 0
        for t in tokens {
            var best = 0
            for (i, text) in e.texts.enumerated() {
                guard let r = text.range(of: t) else { continue }
                let s = i > 0 ? 20 : r.lowerBound == text.startIndex ? 100 : isWordStart(text, r.lowerBound) ? 80 : 60
                best = max(best, s)
            }
            if best < 60, !e.initials.isEmpty {
                if e.initials.hasPrefix(t) { best = max(best, 55) } else if t.count > 1, e.initials.contains(t) { best = max(best, 45) }
                if t.count > 1, pinyinMatches(e, t) { best = max(best, 50) }
            }
            if best == 0 { return 0 }
            total += best
        }
        return total
    }

    private static func pinyinMatches(_ e: Entry, _ t: String) -> Bool {
        var from = e.pinyin.startIndex
        while let r = e.pinyin.range(of: t, range: from..<e.pinyin.endIndex) {
            if e.starts.contains(e.pinyin.distance(from: e.pinyin.startIndex, to: r.lowerBound)) { return true }
            from = e.pinyin.index(after: r.lowerBound)
        }
        return false
    }

    private static func isWordStart(_ s: String, _ i: String.Index) -> Bool {
        guard i > s.startIndex else { return true }
        let c = s[s.index(before: i)]
        return !c.isLetter && !c.isNumber
    }
}

/// 某一时刻全部订阅的可查找索引；订阅变化时重建。
struct FeedIndex: Sendable {
    private var feeds: [(id: Int64, entry: FeedMatcher.Entry)] = []
    private var folders: [(id: Int64, entry: FeedMatcher.Entry)] = []

    init() {}

    init(_ subs: Subscriptions) {
        feeds = subs.feeds.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { f in
            let host = f.siteURL.flatMap { URL(string: $0)?.host() } ?? URL(string: f.url)?.host()
            return (f.id, FeedMatcher.entry(name: f.name, others: [f.customTitle == nil ? nil : f.title, host]))
        }
        folders = subs.folders.map { ($0.id, FeedMatcher.entry(name: $0.name, others: [])) }
    }

    func matchingFeeds(_ query: String) -> [Int64] { ranked(feeds, query) }
    func matchingFolders(_ query: String) -> [Int64] { ranked(folders, query) }

    /// 源和文件夹一起按匹配程度排列，供 Go to… 使用。
    func matches(_ query: String) -> [(scope: Scope, score: Int)] {
        let tokens = FeedMatcher.tokens(query)
        return folders.map { (Scope.folder($0.id), FeedMatcher.score($0.entry, tokens)) }.filter { $0.1 > 0 }
            + matchingFeeds(query).compactMap { id in feeds.first { $0.id == id }.map { (.feed(id), FeedMatcher.score($0.entry, tokens)) } }
    }

    private func ranked(_ list: [(id: Int64, entry: FeedMatcher.Entry)], _ query: String) -> [Int64] {
        let tokens = FeedMatcher.tokens(query)
        var hits: [(order: Int, id: Int64, score: Int)] = []
        for (order, item) in list.enumerated() {
            let score = FeedMatcher.score(item.entry, tokens)
            if score > 0 { hits.append((order, item.id, score)) }
        }
        hits.sort { a, b in a.score != b.score ? a.score > b.score : a.order < b.order }
        return hits.map(\.id)
    }
}
