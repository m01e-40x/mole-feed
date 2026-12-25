import Foundation

/// 时间一律以 Unix 秒保存。
typealias Timestamp = Int64

extension Date {
    var timestamp: Timestamp { Timestamp(timeIntervalSince1970) }
    init(_ t: Timestamp) { self.init(timeIntervalSince1970: TimeInterval(t)) }
}

/// 集中存放所有可调的数值，避免散落在各处。
enum Tuning {
    static let day: Timestamp = 86_400
    static let userAgent = "MoleFeed/1.0"
    static let maxConcurrentFetches = 8
    static let hostGap: Duration = .milliseconds(250)
    static let hostFailuresBeforeSkip = 3
    static let feedSizeLimit = 20 << 20
    static let pageSizeLimit = 2 << 20
    static let imageSizeLimit = 20 << 20
    static let initialUnreadDays: Timestamp = 7
    static let autoReadDays: Timestamp = 30
    static let purgeDays: Timestamp = 90
    static let recentlyReadDays: Timestamp = 30
    static let summaryLength = 300
    static let searchLimit = 500
    static let indexedBodyLimit = 200_000
}

struct Feed: Identifiable, Hashable, Sendable {
    var id: Int64
    var url: String
    var siteURL: String?
    var title: String
    var customTitle: String?
    var position: Double
    var isFavorite: Bool
    var iconURL: String?
    var imageURL: String?
    var lastSuccessAt: Timestamp?
    var lastError: String?
    var errorCount: Int
    var firstErrorAt: Timestamp?
    var stopped: Bool

    var name: String { customTitle ?? title }

    /// 偶发失败不打扰用户；持续失败或已停止时才显示警告。
    func needsAttention(now: Timestamp = Date().timestamp) -> Bool {
        if stopped { return true }
        if lastSuccessAt == nil && errorCount > 0 { return true }
        guard let first = firstErrorAt else { return false }
        return errorCount >= 10 && now - first > 7 * Tuning.day
    }
}

struct Folder: Identifiable, Hashable, Sendable {
    var id: Int64
    var name: String
    var position: Double
    var isExpanded: Bool
    var isFavorite: Bool
    var feedIDs: [Int64]
}

/// 侧栏需要的全部订阅信息。
struct Subscriptions: Sendable {
    var folders: [Folder] = []
    var feeds: [Int64: Feed] = [:]
    /// 不属于任何文件夹的源，已排好序。
    var looseFeedIDs: [Int64] = []

    func folders(of feedID: Int64) -> [Folder] { folders.filter { $0.feedIDs.contains(feedID) } }
    func folder(_ id: Int64) -> Folder? { folders.first { $0.id == id } }
}

enum Scope: Hashable, Sendable {
    case today, all, readLater, recentlyRead
    case folder(Int64)
    case feed(Int64)

    var key: String {
        switch self {
        case .today: "today"
        case .all: "all"
        case .readLater: "later"
        case .recentlyRead: "recent"
        case .folder(let id): "folder:\(id)"
        case .feed(let id): "feed:\(id)"
        }
    }

    init?(key: String) {
        switch key {
        case "today": self = .today
        case "all": self = .all
        case "later": self = .readLater
        case "recent": self = .recentlyRead
        default:
            let parts = key.split(separator: ":")
            guard parts.count == 2, let id = Int64(parts[1]) else { return nil }
            switch parts[0] {
            case "folder": self = .folder(id)
            case "feed": self = .feed(id)
            default: return nil
            }
        }
    }

    /// 收藏和历史按操作时间排列，不受“只看未读”影响。
    var isChronicle: Bool { self == .readLater || self == .recentlyRead }
}

enum ListLayout: Int, Sendable { case titleOnly = 1, magazine = 2 }

struct ViewState: Equatable, Sendable {
    var layout: ListLayout = .magazine
    var oldestFirst = false
    var unreadOnly = true
}

/// 列表只持有编号和日期，行内容在即将显示时才读取。
struct ListEntry: Hashable, Sendable {
    var id: Int64
    var date: Timestamp
}

struct Snapshot: Sendable {
    var entries: [ListEntry] = []
    /// 生成快照时最大的文章编号；“全部标为已读”以此为界，不影响之后到达的文章。
    var maxID: Int64 = 0
}

struct ArticleRow: Identifiable, Sendable {
    var id: Int64
    var feedID: Int64
    var url: String?
    var title: String
    var author: String?
    var summary: String
    var thumbs: [String]
    var date: Timestamp
    var isRead: Bool
    var isSaved: Bool
}

struct ArticleContent: Sendable {
    var html: String
    var baseURL: String?
}

struct ParsedItem: Sendable {
    var guid: String?
    var link: String?
    var title = ""
    var author: String?
    var html = ""
    var baseURL: String?
    var published: Timestamp?
    var rawDate: String?
    var images: [String] = []
}

struct ParsedFeed: Sendable {
    var title = ""
    var siteURL: String?
    var imageURL: String?
    var items: [ParsedItem] = []
    var expired = false
    var note: String?
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nonEmpty: String? { isEmpty ? nil : self }
}
