import Foundation

/// Store all timestamps as Unix time in seconds.
typealias Timestamp = Int64

extension Date {
    var timestamp: Timestamp { Timestamp(timeIntervalSince1970) }
    init(_ t: Timestamp) { self.init(timeIntervalSince1970: TimeInterval(t)) }
}

/// Keep tunable values together in one place.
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
    static let purgeDays: Timestamp = 180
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

    /// Show a warning only for persistent failures or stopped feeds to avoid interruptions for transient errors.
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

/// All subscription details needed by the sidebar.
struct Subscriptions: Sendable {
    var folders: [Folder] = []
    var feeds: [Int64: Feed] = [:]
    /// Sorted feeds that belong to no folder.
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

    /// Sort saved articles and history by action time, regardless of the unread filter.
    var isChronicle: Bool { self == .readLater || self == .recentlyRead }
}

enum ListLayout: Int, Sendable { case titleOnly = 1, magazine = 2 }

struct ViewState: Equatable, Sendable {
    var layout: ListLayout = .magazine
    var oldestFirst = false
    var unreadOnly = true
}

/// Keep only IDs and dates in the list. Load row content just before display.
struct ListEntry: Hashable, Sendable {
    var id: Int64
    var date: Timestamp
}

struct Snapshot: Sendable {
    var entries: [ListEntry] = []
    /// Highest article ID in the snapshot. Use it as the cutoff for “Mark All as Read” to exclude later arrivals.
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
    var hasPublicationDate = false
}

struct ArticleContent: Sendable {
    var html: String
    var baseURL: String?
}

struct ParsedItem: Hashable, Sendable {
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

struct ParsedFeed: Hashable, Sendable {
    var weChatAlbum: String?
    var weChatCoverAlias: String?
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
