import Foundation

/// An open library manages database connections, image caching, and feed fetching.
/// The app can close the entire library and reopen it at the same or a new location while running.
final class Library: Sendable {
    static let folderName = "MoleFeed Library"

    let root: URL
    let store: Store
    let reader: Reader
    let searcher: Reader
    let images: ImagePipeline
    private let lock: FileLock

    static func database(_ root: URL) -> URL { root.appending(path: "Database/molefeed.sqlite") }
    static func cache(_ root: URL) -> URL { root.appending(path: "Cache") }
    static func exists(at root: URL) -> Bool { FileManager.default.fileExists(atPath: database(root).path) }

    init(root: URL) throws {
        self.root = root
        let db = Self.database(root)
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Prevent two processes from writing to the same library concurrently.
        lock = try FileLock(db.deletingLastPathComponent().appending(path: ".lock"))
        store = try Store(path: db.path, backup: db.deletingPathExtension().appendingPathExtension("backup.sqlite"))
        reader = try Reader(path: db.path)
        searcher = try Reader(path: db.path)
        images = try ImagePipeline(folder: Self.cache(root))
        var cache = Self.cache(root), values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? cache.setResourceValues(values)
    }

    /// Close all files. Once this returns, the drive can be ejected or the folder moved safely.
    func close() async {
        await images.close()
        await reader.close()
        await searcher.close()
        await store.close()
        lock.release()
    }
}

final class FileLock: @unchecked Sendable {
    struct InUse: Error, LocalizedError { var errorDescription: String? { "This library is already open in another copy of MoleFeed." } }
    private var fd: Int32

    init(_ url: URL) throws {
        fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path]) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); fd = -1; throw InUse() }
    }

    func release() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    deinit { release() }
}
