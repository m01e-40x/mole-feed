import Foundation

/// 把文章列表和日期分组映射为表格行。只保存分组的起点，因此十几万篇文章也不占多少内存。
struct ListRows {
    enum Kind: Equatable { case group(String), article(Int) }

    private(set) var entries: [ListEntry] = []
    private var groups: [(start: Int, title: String)] = []

    init() {}

    init(_ entries: [ListEntry], grouped: Bool = true, now: Date = Date()) {
        self.entries = entries
        guard grouped, !entries.isEmpty else { return }
        let calendar = Calendar.current
        var low = Timestamp.max, high = Timestamp.min
        for (i, e) in entries.enumerated() where e.date < low || e.date >= high {
            let day = calendar.startOfDay(for: Date(e.date))
            low = day.timestamp
            high = (calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)).timestamp
            groups.append((i, TimeText.group(day, now: now)))
        }
    }

    var count: Int { entries.count + groups.count }
    var isEmpty: Bool { entries.isEmpty }

    func kind(_ row: Int) -> Kind {
        // 第 k 个分组标题位于第 start + k 行。
        var lo = 0, hi = groups.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if groups[mid].start + mid <= row { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return .article(row) }
        let k = lo - 1
        return groups[k].start + k == row ? .group(groups[k].title) : .article(row - lo)
    }

    func row(ofEntry i: Int) -> Int {
        var lo = 0, hi = groups.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if groups[mid].start <= i { lo = mid + 1 } else { hi = mid }
        }
        return i + lo
    }

    func index(of id: Int64) -> Int? { entries.firstIndex { $0.id == id } }
}
