import Foundation

/// 资料库保存在哪里。所有路径都从这里取得。
struct LibraryLocation {
    private struct Record: Codable {
        var path: String
        var bookmark: Data?
        var volumeID: String?
        var volumeName: String?
    }

    enum Status: Equatable {
        case available(URL)
        /// 保存位置所在的磁盘没有连接，或文件夹已不在原处。绝不在别处自动新建。
        case missing(path: String, volume: String?)
    }

    private static let key = "LibraryLocation"
    let defaults: UserDefaults
    let defaultRoot: URL

    init(defaults: UserDefaults = .standard, support: URL = .applicationSupportDirectory, bundleID: String = Bundle.main.bundleIdentifier ?? "io.molefeed.app") {
        self.defaults = defaults
        defaultRoot = support.appending(path: bundleID).appending(path: Library.folderName)
    }

    var isDefault: Bool { defaults.data(forKey: Self.key) == nil }

    func resolve() -> Status {
        guard let data = defaults.data(forKey: Self.key), let r = try? JSONDecoder().decode(Record.self, from: data) else { return .available(defaultRoot) }
        let direct = URL(filePath: r.path, directoryHint: .isDirectory)
        if Library.exists(at: direct), r.volumeID == nil || Self.volumeID(direct) == r.volumeID { return .available(direct) }
        // 磁盘或文件夹被改名：书签仍能找到。
        var stale = false
        if let b = r.bookmark, let u = try? URL(resolvingBookmarkData: b, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale), Library.exists(at: u) {
            save(u)
            return .available(u)
        }
        return .missing(path: r.path, volume: r.volumeName)
    }

    func save(_ root: URL) {
        if root.standardizedFileURL.path == defaultRoot.standardizedFileURL.path { defaults.removeObject(forKey: Self.key); return }
        let values = try? root.resourceValues(forKeys: [.volumeNameKey])
        let r = Record(path: root.path, bookmark: try? root.bookmarkData(), volumeID: Self.volumeID(root), volumeName: values?.volumeName)
        defaults.set(try? JSONEncoder().encode(r), forKey: Self.key)
    }

    static func volumeID(_ url: URL) -> String? { try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }

    static func volumeRoot(_ url: URL) -> URL? { try? url.resourceValues(forKeys: [.volumeURLKey]).volume }

    /// 用户选中的可能是上级目录，也可能就是资料库本身。
    static func root(for chosen: URL) -> URL {
        chosen.lastPathComponent == Library.folderName ? chosen : chosen.appending(path: Library.folderName, directoryHint: .isDirectory)
    }
}

enum LocationProblem: Error, LocalizedError, Equatable {
    case network, readOnly, noSpace(needed: Int64, free: Int64), unusable(String), insideCurrent, same
    var errorDescription: String? {
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        return switch self {
        case .network: "Network drives aren't supported because the database could be damaged."
        case .readOnly: "MoleFeed can't write to this location."
        case .noSpace(let n, let f): "Not enough space: \(size(n)) is needed and \(size(f)) is available."
        case .unusable(let why): "The database doesn't work at this location. \(why)"
        case .insideCurrent: "Choose a folder outside the current library."
        case .same: "The library is already stored here."
        }
    }
}

/// 把资料库移动到新位置。任何一步失败都不影响原来的数据。
enum LibraryMigrator {
    /// 检查目标能否使用，包括实际试建一个数据库。
    static func check(_ root: URL, current: URL?, needed: Int64) throws {
        let fm = FileManager.default
        if let current {
            let a = root.standardizedFileURL.resolvingSymlinksInPath().path, b = current.standardizedFileURL.resolvingSymlinksInPath().path
            if a == b { throw LocationProblem.same }
            if a.hasPrefix(b + "/") { throw LocationProblem.insideCurrent }
        }
        let parent = root.deletingLastPathComponent()
        do { try fm.createDirectory(at: parent, withIntermediateDirectories: true) } catch { throw LocationProblem.readOnly }
        let v = try parent.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if v.volumeIsLocal == false { throw LocationProblem.network }
        if v.volumeIsReadOnly == true { throw LocationProblem.readOnly }
        // 外置磁盘上前一个值可能为 0。
        let free = max(v.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v.volumeAvailableCapacity ?? 0))
        let want = needed + needed / 10 + 50_000_000
        if free < want { throw LocationProblem.noSpace(needed: want, free: free) }
        let probe = parent.appending(path: ".molefeed-test-\(UUID().uuidString)")
        do { try fm.createDirectory(at: probe, withIntermediateDirectories: false) } catch { throw LocationProblem.readOnly }
        defer { try? fm.removeItem(at: probe) }
        do {
            let db = try Connection(path: probe.appending(path: "test.sqlite").path)
            defer { db.close() }
            try db.exec("CREATE TABLE t(a); INSERT INTO t VALUES(1)")
            let second = try Connection(path: probe.appending(path: "test.sqlite").path, queryOnly: true)
            defer { second.close() }
            guard try second.int("SELECT a FROM t") == 1 else { throw LocationProblem.unusable("") }
        } catch { throw LocationProblem.unusable(error.localizedDescription) }
    }

    /// 复制到目标并核对。成功后由调用方切换位置；这里从不删除原数据，也从不覆盖目标已有的资料库。
    /// - Parameter failAfterCopy: 仅供测试模拟中途失败。
    static func copy(_ library: Library, to root: URL, failAfterCopy: Bool = false) async throws {
        let fm = FileManager.default
        guard !Library.exists(at: root) else { throw CocoaError(.fileWriteFileExists) }
        let staging = root.deletingLastPathComponent().appending(path: ".molefeed-moving-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        let target = Library.database(staging)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await library.store.copy(to: target.path)
        if failAfterCopy { throw CocoaError(.fileWriteUnknown) }

        let copy = try Connection(path: target.path)
        do {
            defer { copy.close() }
            let result = try copy.query("PRAGMA integrity_check") { $0.text(0) }
            guard result == ["ok"] else { throw LocationProblem.unusable(result.first ?? "") }
            for table in ["feed", "folder", "article", "article_content", "article_fts"] {
                let original = try await library.store.inspect("SELECT count(*) FROM \(table)")
                guard try copy.int("SELECT count(*) FROM \(table)") == original else { throw LocationProblem.unusable("The copy is incomplete.") }
            }
        }
        // 缓存可以重新下载，复制失败不算失败。
        try? fm.copyItem(at: Library.cache(library.root), to: Library.cache(staging))
        if fm.fileExists(atPath: root.path) {
            // 目标文件夹存在但没有数据库：只接受空文件夹，不动用户的文件。
            let contents = try fm.contentsOfDirectory(atPath: root.path).filter { $0 != ".DS_Store" }
            guard contents.isEmpty else { throw CocoaError(.fileWriteFileExists) }
            try fm.removeItem(at: root)
        }
        try fm.moveItem(at: staging, to: root)
    }

    static func size(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return e.reduce(0) { $0 + Int64((try? ($1 as? URL)?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}
