import Foundation
import SQLite3

struct SQLiteError: Error, LocalizedError {
    let code: Int32
    let message: String
    var errorDescription: String? { "Database error \(code): \(message)" }
    /// The storage device is unavailable (for example, a disconnected drive). The statement itself is valid.
    var isStorageFailure: Bool {
        [SQLITE_IOERR, SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_FULL, SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff)
    }
}

protocol SQLBindable { func bind(_ s: OpaquePointer, _ i: Int32) }

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Int64: SQLBindable { func bind(_ s: OpaquePointer, _ i: Int32) { sqlite3_bind_int64(s, i, self) } }
extension Int: SQLBindable { func bind(_ s: OpaquePointer, _ i: Int32) { sqlite3_bind_int64(s, i, Int64(self)) } }
extension Bool: SQLBindable { func bind(_ s: OpaquePointer, _ i: Int32) { sqlite3_bind_int64(s, i, self ? 1 : 0) } }
extension Double: SQLBindable { func bind(_ s: OpaquePointer, _ i: Int32) { sqlite3_bind_double(s, i, self) } }
extension String: SQLBindable {
    func bind(_ s: OpaquePointer, _ i: Int32) {
        var copy = self
        // Bind by byte length so embedded NUL characters don't truncate text.
        copy.withUTF8 { p in
            let base = p.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
            if let base { sqlite3_bind_text(s, i, base, Int32(p.count), transient) } else { sqlite3_bind_text(s, i, "", 0, transient) }
        }
    }
}
extension Data: SQLBindable {
    func bind(_ s: OpaquePointer, _ i: Int32) {
        withUnsafeBytes { p in _ = sqlite3_bind_blob(s, i, p.baseAddress, Int32(p.count), transient) }
    }
}

/// The current result row is valid only inside the map closure.
struct Row {
    let s: OpaquePointer
    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(s, i) == SQLITE_NULL }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
    func optInt(_ i: Int32) -> Int64? { isNull(i) ? nil : int(i) }
    func bool(_ i: Int32) -> Bool { int(i) != 0 }
    func double(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
    func text(_ i: Int32) -> String { optText(i) ?? "" }
    func optText(_ i: Int32) -> String? {
        guard let p = sqlite3_column_text(s, i) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self)
    }
    func optData(_ i: Int32) -> Data? {
        guard let p = sqlite3_column_blob(s, i) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(s, i)))
    }
}

/// Each SQLite connection belongs to one actor because the connection is not thread-safe.
final class Connection {
    private var db: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]

    init(path: String, queryOnly: Bool = false) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK else {
            let error = SQLiteError(code: rc, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open")
            sqlite3_close_v2(db)
            db = nil
            throw error
        }
        sqlite3_extended_result_codes(db, 1)
        try exec("PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-8000; PRAGMA temp_store=MEMORY;")
        if queryOnly { try exec("PRAGMA query_only=ON") }
    }

    deinit { close() }

    func close() {
        cache.values.forEach { sqlite3_finalize($0) }
        cache.removeAll()
        if let db { sqlite3_close_v2(db) }
        db = nil
    }

    private func failure(_ rc: Int32) -> SQLiteError {
        SQLiteError(code: rc, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "connection closed")
    }

    func exec(_ sql: String) throws {
        guard let db else { throw failure(SQLITE_MISUSE) }
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw failure(rc) }
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
        if let s = cache[sql] { return s }
        guard let db else { throw failure(SQLITE_MISUSE) }
        var s: OpaquePointer?
        let rc = sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &s, nil)
        guard rc == SQLITE_OK, let s else { throw failure(rc) }
        cache[sql] = s
        return s
    }

    private func bind(_ s: OpaquePointer, _ args: [SQLBindable?]) {
        for (i, a) in args.enumerated() {
            if let a { a.bind(s, Int32(i + 1)) } else { sqlite3_bind_null(s, Int32(i + 1)) }
        }
    }

    @discardableResult
    func run(_ sql: String, _ args: SQLBindable?...) throws -> Int {
        let s = try statement(sql)
        defer { sqlite3_reset(s); sqlite3_clear_bindings(s) }
        bind(s, args)
        var rc = sqlite3_step(s)
        while rc == SQLITE_ROW { rc = sqlite3_step(s) }
        guard rc == SQLITE_DONE else { throw failure(rc) }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ args: SQLBindable?..., map: (Row) throws -> T) throws -> [T] {
        try query(sql, args: args, map: map)
    }

    func query<T>(_ sql: String, args: [SQLBindable?], map: (Row) throws -> T) throws -> [T] {
        let s = try statement(sql)
        defer { sqlite3_reset(s); sqlite3_clear_bindings(s) }
        bind(s, args)
        var out: [T] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { throw failure(rc) }
            out.append(try map(Row(s: s)))
        }
    }

    func one<T>(_ sql: String, _ args: SQLBindable?..., map: (Row) throws -> T) throws -> T? {
        try query(sql, args: args, map: map).first
    }

    func int(_ sql: String, _ args: SQLBindable?...) throws -> Int64 {
        try query(sql, args: args) { $0.int(0) }.first ?? 0
    }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(db) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let r = try body()
            try exec("COMMIT")
            return r
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

/// Pass the ID array to `json_each(?)` to avoid constructing SQL strings.
func jsonIDs<S: Sequence>(_ ids: S) -> String where S.Element == Int64 {
    "[" + ids.map(String.init).joined(separator: ",") + "]"
}
