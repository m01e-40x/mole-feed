import Foundation
import SQLite3

enum Schema {
    /// Increment when parsing rules change to force one full fetch of every feed without cache validators.
    static let parserVersion: Int64 = 1

    enum Failure: Error, LocalizedError {
        case newerThanApp, sqliteTooOld
        var errorDescription: String? {
            switch self {
            case .newerThanApp: "This library was created by a newer version of MoleFeed."
            case .sqliteTooOld: "The system SQLite is too old (3.43 or later is required)."
            }
        }
    }

    static func prepare(_ db: Connection, backupTo backup: URL) throws {
        guard sqlite3_libversion_number() >= 3_043_000 else { throw Failure.sqliteTooOld }
        let version = Int(try db.int("PRAGMA user_version"))
        guard version <= migrations.count else { throw Failure.newerThanApp }
        if version > 0 && version < migrations.count {
            try? FileManager.default.removeItem(at: backup)
            try db.run("VACUUM INTO ?", backup.path)
        }
        for i in version..<migrations.count {
            try db.transaction {
                try db.exec(migrations[i])
                try db.exec("PRAGMA user_version=\(i + 1)")
            }
        }
        let parser = try db.int("SELECT value FROM meta WHERE key='parser_version'")
        if parser != parserVersion {
            try db.transaction {
                try db.exec("UPDATE feed SET etag=NULL, last_modified=NULL, body_hash=NULL")
                try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('parser_version',?)", parserVersion)
            }
        }
    }

    private static let migrations = ["""
    CREATE TABLE meta(key TEXT PRIMARY KEY, value) WITHOUT ROWID;

    CREATE TABLE folder(
      id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE COLLATE NOCASE,
      position REAL NOT NULL, is_expanded INTEGER NOT NULL DEFAULT 1, is_favorite INTEGER NOT NULL DEFAULT 0);

    CREATE TABLE feed(
      id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL UNIQUE, site_url TEXT,
      title TEXT NOT NULL, custom_title TEXT, position REAL NOT NULL,
      is_favorite INTEGER NOT NULL DEFAULT 0, icon_url TEXT, image_url TEXT,
      etag TEXT, last_modified TEXT, validators_at INTEGER, body_hash BLOB,
      last_attempt_at INTEGER, last_success_at INTEGER, last_parsed_at INTEGER,
      next_fetch_at INTEGER NOT NULL DEFAULT 0,
      error_count INTEGER NOT NULL DEFAULT 0, first_error_at INTEGER, last_error TEXT,
      pending_redirect TEXT, stopped INTEGER NOT NULL DEFAULT 0,
      unfollowed_at INTEGER, added_at INTEGER NOT NULL);
    CREATE INDEX feed_due ON feed(next_fetch_at) WHERE unfollowed_at IS NULL;

    CREATE TABLE feed_folder(
      folder_id INTEGER NOT NULL REFERENCES folder(id) ON DELETE CASCADE,
      feed_id INTEGER NOT NULL REFERENCES feed(id) ON DELETE CASCADE,
      position REAL NOT NULL, PRIMARY KEY(folder_id, feed_id)) WITHOUT ROWID;

    -- Never reuse article IDs or the full-text index could point to a different article.
    CREATE TABLE article(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      feed_id INTEGER NOT NULL REFERENCES feed(id) ON DELETE RESTRICT,
      identity_key TEXT NOT NULL, link_key TEXT,
      url TEXT, title TEXT NOT NULL, author TEXT, summary TEXT NOT NULL,
      thumbs TEXT NOT NULL DEFAULT '', base_url TEXT,
      published_at INTEGER, fetched_at INTEGER NOT NULL, last_seen INTEGER NOT NULL,
      sort_date INTEGER NOT NULL, is_initial INTEGER NOT NULL DEFAULT 0,
      is_read INTEGER NOT NULL DEFAULT 0, history_at INTEGER, saved_at INTEGER,
      content_hash BLOB, UNIQUE(feed_id, identity_key));

    CREATE TABLE article_content(
      article_id INTEGER PRIMARY KEY REFERENCES article(id) ON DELETE CASCADE, html TEXT NOT NULL);

    CREATE TABLE article_alias(
      feed_id INTEGER NOT NULL, key TEXT NOT NULL,
      article_id INTEGER NOT NULL REFERENCES article(id) ON DELETE CASCADE,
      PRIMARY KEY(feed_id, key)) WITHOUT ROWID;
    CREATE INDEX alias_article ON article_alias(article_id);

    -- Keep identifiers of purged articles so they stay read if they reappear.
    CREATE TABLE deleted_article(
      feed_id INTEGER NOT NULL REFERENCES feed(id) ON DELETE CASCADE, key TEXT NOT NULL,
      PRIMARY KEY(feed_id, key)) WITHOUT ROWID;

    CREATE TABLE host_pause(host TEXT PRIMARY KEY, until INTEGER NOT NULL) WITHOUT ROWID;
    CREATE TABLE view_state(
      scope_key TEXT PRIMARY KEY, layout INTEGER NOT NULL, oldest_first INTEGER NOT NULL,
      unread_only INTEGER NOT NULL) WITHOUT ROWID;

    CREATE INDEX a_feed   ON article(feed_id, sort_date DESC, id DESC);
    CREATE INDEX a_date   ON article(sort_date DESC, id DESC);
    CREATE INDEX a_ufeed  ON article(feed_id, sort_date DESC, id DESC) WHERE is_read=0;
    CREATE INDEX a_udate  ON article(sort_date DESC, id DESC) WHERE is_read=0;
    CREATE INDEX a_link   ON article(feed_id, link_key) WHERE link_key IS NOT NULL;
    CREATE INDEX a_saved  ON article(saved_at DESC) WHERE saved_at IS NOT NULL;
    CREATE INDEX a_history ON article(history_at DESC) WHERE history_at IS NOT NULL;

    CREATE VIRTUAL TABLE article_fts USING fts5(
      title, author, body, content='', contentless_delete=1, tokenize='unicode61');
    """]
}
