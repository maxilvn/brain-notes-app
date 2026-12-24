import Foundation
import GRDB

public struct IndexedNote: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public var path: String
    public var title: String
    public var folder: String
    public var modified: Date?
    public var created: Date?
    public var snippet: String
    public var isConflictCopy: Bool
    public var isPinned: Bool
    public var isHidden: Bool

    public init(
        path: String,
        title: String,
        folder: String,
        modified: Date?,
        created: Date? = nil,
        snippet: String,
        isConflictCopy: Bool,
        isPinned: Bool = false,
        isHidden: Bool = false
    ) {
        self.path = path
        self.title = title
        self.folder = folder
        self.modified = modified
        self.created = created ?? modified
        self.snippet = snippet
        self.isConflictCopy = isConflictCopy
        self.isPinned = isPinned
        self.isHidden = isHidden
    }
}

public struct SearchHit: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public var path: String
    /// Title and snippet carry `\u{E000}` before and `\u{E001}` after each match.
    public var title: String
    public var snippet: String
    public static let open: Character = "\u{E000}"
    public static let close: Character = "\u{E001}"
}

/// `index.sqlite`: derived list + FTS5 index. Delete and rebuild from the files on any problem.
public final class SearchIndex: @unchecked Sendable {
    public let queue: DatabaseQueue
    /// When true, notes with `hidden: true` frontmatter are included in lists and search. Default false: they stay
    /// invisible everywhere while still syncing. The flag is display-only device state; the notes are never touched.
    public var includeHidden = false
    /// True when the database had to be recreated; the caller rebuilds from the files.
    public let wasReset: Bool

    public init(path: String?) throws {
        (queue, wasReset) = try Self.open(path)
    }

    private static func open(_ path: String?) throws -> (DatabaseQueue, Bool) {
        var config = Configuration()
        config.label = "index"
        do {
            let q = try path.map { try DatabaseQueue(path: $0, configuration: config) } ?? DatabaseQueue(configuration: config)
            try migrate(q)
            return (q, false)
        } catch {
            // Open or schema failure: delete and start again (derived data).
            if let path { for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
            let q = try path.map { try DatabaseQueue(path: $0, configuration: config) } ?? DatabaseQueue(configuration: config)
            try migrate(q)
            try q.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('stamp', '')")
            }
            return (q, true)
        }
    }

    private static func migrate(_ q: DatabaseQueue) throws {
        try q.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS notes(
                  path TEXT PRIMARY KEY, title TEXT NOT NULL, folder TEXT NOT NULL,
                  modified REAL, created REAL, snippet TEXT NOT NULL DEFAULT '', is_conflict INTEGER NOT NULL DEFAULT 0,
                  is_pinned INTEGER NOT NULL DEFAULT 0, is_hidden INTEGER NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS notes_folder ON notes(folder);
                CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(
                  path UNINDEXED, title, body, stems, tokenize = 'unicode61 remove_diacritics 2');
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
                """)
            let existingCols = (try? db.columns(in: "notes").map(\.name)) ?? []
            if !existingCols.contains("is_pinned") {
                try db.execute(sql: "ALTER TABLE notes ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0")
            }
            if !existingCols.contains("is_hidden") {
                try db.execute(sql: "ALTER TABLE notes ADD COLUMN is_hidden INTEGER NOT NULL DEFAULT 0")
            }
            if !existingCols.contains("created") {
                try db.execute(sql: "ALTER TABLE notes ADD COLUMN created REAL")
            }
            // Schema 2/3/4 keys each full-text row by its note's rowid: FTS5 finds a row only by rowid or MATCH, and a
            // `WHERE path = ?` read the stored text of every note. An index from before is emptied and loses its
            // stamp, so the store rebuilds it from the files (`NoteStore.repairIndexIfNeeded`).
            if try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'schema'") != Self.schemaVersion {
                try db.execute(sql: "DELETE FROM notes")
                try db.execute(sql: "DELETE FROM fts")
                try db.execute(sql: "DELETE FROM meta WHERE key = 'stamp'")
                try db.execute(sql: "DELETE FROM meta WHERE key = 'skipped_count'")
                try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('schema', ?)", arguments: [Self.schemaVersion])
            }
        }
    }

    static let schemaVersion = "6"

    // MARK: derive

    public static func folder(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(path[path.startIndex..<slash])
    }

    // MARK: write

    public func upsert(path: String, text: String, modified: Date?, created: Date? = nil) throws {
        try queue.write { db in try Self.upsert(db, path: path, text: text, modified: modified, created: created) }
    }

    static func upsert(_ db: Database, path: String, text: String, modified: Date?, created: Date? = nil) throws {
        let title = NoteText.title(of: text, path: path)
        let body = NoteText.searchableBody(of: text, title: title)
        let createdStamp = (created ?? modified)?.timeIntervalSince1970
        try db.execute(sql: """
            INSERT INTO notes(path, title, folder, modified, created, snippet, is_conflict, is_pinned, is_hidden) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(path) DO UPDATE SET title=excluded.title, folder=excluded.folder, modified=excluded.modified,
              created=COALESCE(notes.created, excluded.created, excluded.modified),
              snippet=excluded.snippet, is_conflict=excluded.is_conflict, is_pinned=excluded.is_pinned, is_hidden=excluded.is_hidden
            """, arguments: [path, title, folder(of: path), modified?.timeIntervalSince1970, createdStamp,
                             NoteText.snippet(of: text, title: title), NoteText.isConflictCopy(text), NoteText.isPinned(text), NoteText.isHidden(text)])
        // The upsert keeps the row's rowid, and the full-text row shares it.
        guard let rowid = try noteRowid(db, path: path) else { return }
        try db.execute(sql: "DELETE FROM fts WHERE rowid = ?", arguments: [rowid])
        let foldedTitle = NoteText.foldForSearch(title), foldedBody = NoteText.foldForSearch(body)
        try db.execute(sql: "INSERT INTO fts(rowid, path, title, body, stems) VALUES(?,?,?,?,?)",
                       arguments: [rowid, path, foldedTitle, foldedBody, NoteText.hebrewStems(foldedTitle + "\n" + foldedBody)])
    }

    private static func noteRowid(_ db: Database, path: String) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT rowid FROM notes WHERE path = ?", arguments: [path])
    }

    public func remove(path: String) throws {
        try queue.write { db in
            if let rowid = try Self.noteRowid(db, path: path) {
                try db.execute(sql: "DELETE FROM fts WHERE rowid = ?", arguments: [rowid])
            }
            try db.execute(sql: "DELETE FROM notes WHERE path = ?", arguments: [path])
        }
    }

    public func setModified(_ dates: [(path: String, date: Date)]) throws {
        try queue.write { db in
            for d in dates {
                try db.execute(sql: "UPDATE notes SET modified = ? WHERE path = ?", arguments: [d.date.timeIntervalSince1970, d.path])
            }
        }
    }

    public func clear() throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM notes")
            try db.execute(sql: "DELETE FROM fts")
            try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('stamp', '')")
            try db.execute(sql: "DELETE FROM meta WHERE key = 'skipped_count'")
        }
    }

    /// Add a batch in one transaction. A rebuild is `clear` followed by batches, so lists fill as it runs.
    public func add(_ items: [(path: String, text: String, modified: Date?)]) throws {
        try queue.write { db in
            for i in items { try Self.upsert(db, path: i.path, text: i.text, modified: i.modified) }
        }
    }

    public func addWithCreationDates(_ items: [(path: String, text: String, modified: Date?, created: Date?)]) throws {
        try queue.write { db in
            for i in items { try Self.upsert(db, path: i.path, text: i.text, modified: i.modified, created: i.created) }
        }
    }

    public func stamp() -> String? {
        try? queue.read { db in try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'stamp'") }
    }

    public func setStamp(_ stamp: String?) throws {
        try queue.write { db in
            if let stamp {
                try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('stamp', ?)", arguments: [stamp])
            } else {
                try db.execute(sql: "DELETE FROM meta WHERE key = 'stamp'")
            }
        }
    }

    public func skippedCount() -> Int {
        guard let raw = try? queue.read({ db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'skipped_count'")
        }) else { return 0 }
        return Int(raw) ?? 0
    }

    public func completeRebuild(stamp: String?, skippedCount: Int) throws {
        try queue.write { db in
            if let stamp {
                try db.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('stamp', ?)", arguments: [stamp])
            } else {
                try db.execute(sql: "DELETE FROM meta WHERE key = 'stamp'")
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta(key, value) VALUES('skipped_count', ?)",
                arguments: [String(max(0, skippedCount))]
            )
        }
    }

    // MARK: read

    /// Newest first when dates are known; notes without a date sort by title after them.
    public func notes(inFolder folder: String? = nil) async -> [IndexedNote] {
        let showHidden = includeHidden
        return (try? await queue.read { db in try Self.fetchNotes(db, folder: folder, includeHidden: showHidden) }) ?? []
    }

    public func notesSync(inFolder folder: String? = nil) -> [IndexedNote] {
        let showHidden = includeHidden
        return (try? queue.read { db in try Self.fetchNotes(db, folder: folder, includeHidden: showHidden) }) ?? []
    }

    /// Notes directly in the inbox, every spelling together: `_inbox`, `_Inbox` and `_INBOX` are one Inbox, so a
    /// note a sync brought in GitHub's spelling shows next to the ones made here.
    public func inboxNotes() async -> [IndexedNote] {
        let showHidden = includeHidden
        return (try? await queue.read { db in try Self.fetchInbox(db, includeHidden: showHidden) }) ?? []
    }

    public func inboxNotesSync() -> [IndexedNote] {
        let showHidden = includeHidden
        return (try? queue.read { db in try Self.fetchInbox(db, includeHidden: showHidden) }) ?? []
    }

    private static let order = "ORDER BY modified IS NULL, modified DESC, title COLLATE NOCASE"

    /// The SQL fragment excluding hidden notes, or empty when they are shown. `hasWhere` is true when the
    /// query already carries a WHERE clause the fragment must append to with AND.
    private static func hiddenClause(includeHidden: Bool, hasWhere: Bool) -> String {
        includeHidden ? "" : (hasWhere ? " AND is_hidden = 0" : " WHERE is_hidden = 0")
    }

    private static func fetchInbox(_ db: Database, includeHidden: Bool) throws -> [IndexedNote] {
        let spellings = try String.fetchAll(db, sql: "SELECT DISTINCT folder FROM notes").filter(PathPolicy.isInbox)
        guard !spellings.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: spellings.count).joined(separator: ",")
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM notes WHERE folder IN (\(marks))\(hiddenClause(includeHidden: includeHidden, hasWhere: true)) \(order)",
                                    arguments: StatementArguments(spellings))
        return rows.map(Self.note)
    }

    private static func fetchNotes(_ db: Database, folder: String?, includeHidden: Bool) throws -> [IndexedNote] {
        let rows: [Row]
        if let folder {
            rows = try Row.fetchAll(db, sql: "SELECT * FROM notes WHERE folder = ?\(hiddenClause(includeHidden: includeHidden, hasWhere: true)) \(order)", arguments: [folder])
        } else {
            rows = try Row.fetchAll(db, sql: "SELECT * FROM notes\(hiddenClause(includeHidden: includeHidden, hasWhere: false)) \(order)")
        }
        return rows.map(Self.note)
    }

    public func note(path: String) -> IndexedNote? {
        try? queue.read { db in try Row.fetchOne(db, sql: "SELECT * FROM notes WHERE path = ?", arguments: [path]).map(Self.note) }
    }

    public func allPaths() async -> [String] {
        let showHidden = includeHidden
        return (try? await queue.read { db in try String.fetchAll(db, sql: "SELECT path FROM notes\(Self.hiddenClause(includeHidden: showHidden, hasWhere: false))") }) ?? []
    }

    public func pinnedNotes() async -> [IndexedNote] {
        let showHidden = includeHidden
        return (try? await queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM notes WHERE is_pinned = 1\(Self.hiddenClause(includeHidden: showHidden, hasWhere: true)) \(Self.order)").map(Self.note)
        }) ?? []
    }

    private static func note(_ r: Row) -> IndexedNote {
        let modified = (r["modified"] as Double?).map { Date(timeIntervalSince1970: $0) }
        let created = ((r["created"] as Double?).map { Date(timeIntervalSince1970: $0) }) ?? modified
        return IndexedNote(path: r["path"], title: r["title"], folder: r["folder"],
                           modified: modified, created: created,
                           snippet: r["snippet"], isConflictCopy: r["is_conflict"],
                           isPinned: (r["is_pinned"] as Bool?) ?? false,
                           isHidden: (r["is_hidden"] as Bool?) ?? false)
    }

    public func count() -> Int {
        (try? queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notes") }) ?? 0
    }

    /// FTS5 query: each word as a quoted prefix, all required. Returns nil when nothing searchable was typed.
    static func matchExpression(_ query: String) -> String? {
        let tokens = NoteText.foldForSearch(query)
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation || $0.isSymbol })
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    /// Prefix-matching full text search over title + body, Hebrew and English.
    public func search(_ query: String, limit: Int = 50) async -> [SearchHit] {
        guard let match = Self.matchExpression(query) else { return [] }
        // FTS rows share their note's rowid, so hidden notes drop out without touching the match itself.
        let hiddenFilter = includeHidden ? "" : "AND rowid NOT IN (SELECT rowid FROM notes WHERE is_hidden = 1)"
        return (try? await queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT path, highlight(fts, 1, char(57344), char(57345)) AS t,
                       snippet(fts, 2, char(57344), char(57345), '…', 16) AS s
                FROM fts WHERE fts MATCH ? \(hiddenFilter) ORDER BY rank LIMIT ?
                """, arguments: [match, limit]).compactMap { r -> SearchHit? in
                guard let path = r["path"] as String?, !path.isEmpty else { return nil }
                let title = (r["t"] as String?) ?? ""
                let snippet = ((r["s"] as String?) ?? "").replacingOccurrences(of: "\n", with: " ")
                return SearchHit(path: path, title: title, snippet: snippet)
            }
        }) ?? []
    }

    public func close() throws { try queue.close() }
}
