import CryptoKit
import Foundation

/// The on-disk record of what has been indexed for one folder, kept in an SQLite database.
///
/// ## Overview
///
/// `Store` is fm-rag's whole index. It keeps, for one folder:
///
/// - **Files**: every indexed file with the modification date and size it had when indexed.
///   ``Indexer`` compares these (exactly) with the disk to find new, changed and
///   deleted files.
/// - **Passages**: every passage's text, keyed by its passage ID.
/// - **A full-text index** over the passages (SQLite FTS5), which ``search(_:limit:)``
///   queries and ranks with BM25. ``Retriever`` uses it to find the passages for a question.
///
/// The text stays in the database file and is read only when needed: opening a store reads
/// nothing, a search reads only the passages it returns, and indexing changes only the rows
/// of the files that changed. Memory use therefore doesn't grow with the size of the folder.
///
/// `Store` speaks in files and passages; the SQL and the SQLite C API live in
/// ``SQLiteDatabase``.
///
/// ## Schema
///
/// ```sql
/// meta(key TEXT PRIMARY KEY, value TEXT)                -- "root": the folder's path
/// files(path TEXT PRIMARY KEY, modified REAL, size INTEGER)
/// chunks(id TEXT PRIMARY KEY, path TEXT REFERENCES files ON DELETE CASCADE,
///        ordinal INTEGER, text TEXT, length INTEGER)    -- index on (path, ordinal)
/// chunks_fts(id UNINDEXED, text)                        -- FTS5, kept in step by triggers
/// ```
///
/// `modified` is seconds since 2001 as an 8-byte float, which reads back as the identical
/// `Date`. `length` is the passage's length in characters. It is no longer read; it
/// stays in the schema so existing databases keep working. Deleting a file row deletes its passages.
///
/// `chunks_fts` is a regular FTS5 table that holds its own copy of each passage's text and
/// ID. Triggers on `chunks` insert and delete its rows, so every write to `chunks`, including
/// cascading deletes, keeps it in step. It isn't an external-content table keyed on the
/// `chunks` rowid, because that rowid is implicit and `VACUUM` may renumber it. The copy
/// roughly doubles the size of the database. The tokenizer is `unicode61` with
/// `remove_diacritics 2`, so case and diacritics don't matter ("Büro" matches "buro").
/// A database created before the table existed is filled once on open (meta key `fts`).
///
/// ## Passage IDs
///
/// One ID ties the records of a passage together: its `chunks` row and its `chunks_fts` row.
///
/// ```
/// 3fa1c2d4e5f60718:handbook/vacation.md#2
/// └── id(for:) ──┘ └─ relative path ──┘ └ ordinal
/// ```
///
/// ## Identity and location
///
/// ``id(for:)`` derives a stable 16-character hex ID from the first 8 bytes of the SHA-256
/// of the folder's standardised absolute path (`..` and trailing slashes removed, symlinks
/// not resolved). It names the database (`<directory>/<id>.sqlite`, see
/// ``location(for:in:)``) and prefixes every passage ID. Moving or renaming
/// the folder, or opening it through a symlink, gives it a new ID and therefore a fresh
/// index. Changing how the ID is computed would orphan every existing index.
///
/// The directory defaults to ``defaultDirectory`` (`~/Library/Application Support/fm-rag`).
/// Tests use ``inMemory(for:)`` or a temporary directory.
///
/// ## Consistency
///
/// Each file is replaced in one transaction (``replaceFile(_:modified:size:chunks:)``), so
/// an interrupted run keeps every file indexed so far and never leaves a file half
/// recorded. The database uses write-ahead logging (`-wal` and `-shm` files next to it).
/// If the database records a different root than the one opened (a hash collision), it is
/// emptied, which makes the next run index everything again.
///
/// ## Example
///
/// ```swift
/// let store = try Store(for: root)                      // creates the database on first run
/// try store.replaceFile("docs/setup.md", modified: date, size: 5120, chunks: passages)
/// let hits = try store.chunks(ids: ["3fa1…:docs/setup.md#2"])
/// ```
///
/// - Note: A `Store` is used by one task at a time (indexing, then questions); it is
///   `@unchecked Sendable` only so it can be passed between async functions.
/// - SeeAlso: ``Indexer``, which fills it, and ``Retriever``, which reads it.
public final class Store: @unchecked Sendable {
    /// What was indexed for one file: the state it was indexed in, and its passages.
    struct FileEntry: Equatable {
        /// Modification date at the time of indexing; compared exactly to detect changes.
        var modified: Date
        /// File size in bytes at the time of indexing; compared exactly to detect changes.
        var size: Int
        /// IDs of this file's passages in order, `<id>:<path>#<ordinal>`.
        var chunkIDs: [String]
    }

    /// One passage of a file, as stored and searched here.
    public struct Chunk: Equatable, Sendable {
        /// Path of the file, relative to ``Store/root``; shown as the source.
        public var path: String
        /// Position of the passage within its file, from 0; shown as "part ordinal + 1".
        public var ordinal: Int
        /// The passage text, as ``Chunker`` produced it.
        public var text: String
    }

    /// Absolute, standardised path of the indexed folder, as recorded in the `meta` table.
    ///
    /// All file paths in the store are relative to it.
    let root: String

    /// The connection; every SQL statement of fm-rag runs through it.
    private let database: SQLiteDatabase

    /// Connection settings and tables, run each time a store is opened (idempotent).
    ///
    /// - `meta`: the indexed root, so a database is never used for another folder.
    /// - `files`: one row per indexed file, with the date and size that detect changes.
    /// - `chunks`: one row per passage; deleting a file row deletes its passages
    ///   (`ON DELETE CASCADE`, which needs `foreign_keys = ON`). `length` is kept for
    ///   compatibility with existing databases.
    /// - `chunks_fts`: the full-text index over `chunks`, maintained by the two triggers.
    /// - WAL journal with `synchronous = NORMAL`: fast per-file commits that survive a crash.
    private static let schema = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY,
            modified REAL NOT NULL,
            size INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS chunks (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
            ordinal INTEGER NOT NULL,
            text TEXT NOT NULL,
            length INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS chunks_by_path ON chunks(path, ordinal);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            id UNINDEXED,
            text,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER IF NOT EXISTS chunks_fts_insert AFTER INSERT ON chunks BEGIN
            INSERT INTO chunks_fts (id, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_fts_delete AFTER DELETE ON chunks BEGIN
            DELETE FROM chunks_fts WHERE id = old.id;
        END;
        """

    // MARK: - Identity and location

    /// Where stores are kept unless told otherwise: `~/Library/Application Support/fm-rag`.
    ///
    /// The directory is created by ``init(for:in:)`` when it doesn't exist yet.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "fm-rag", directoryHint: .isDirectory)
    }

    /// A stable 16-character hex ID for a folder.
    ///
    /// The ID is the first 8 bytes of the SHA-256 of the folder's standardised path, so the
    /// same folder always gets the same ID, across runs and machines. It names the database
    /// and prefixes every passage ID.
    ///
    /// ```swift
    /// Store.id(for: URL(filePath: "/Users/me/Docs"))   // "2d9b9142c206a3a6"
    /// ```
    ///
    /// - Parameter root: The indexed folder. `..` and a trailing slash are removed first;
    ///   symlinks are not resolved, so a folder opened through a symlink gets another ID.
    /// - Returns: 16 lowercase hex characters.
    public static func id(for root: URL) -> String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The database file for a folder: `<directory>/<id>.sqlite`.
    ///
    /// SQLite keeps two companion files next to it while it is open, `-wal` and `-shm`.
    /// Deleting all three forgets the folder's index.
    ///
    /// - Parameters:
    ///   - root: The indexed folder.
    ///   - directory: The directory that holds the stores.
    /// - Returns: The database URL; the file need not exist.
    static func location(for root: URL, in directory: URL = defaultDirectory) -> URL {
        directory.appending(path: "\(id(for: root)).sqlite")
    }

    // MARK: - All stores

    /// A folder that has a store in a directory of stores.
    public struct IndexedFolder: Equatable, Sendable {
        /// The folder's ID (``id(for:)``); names the database.
        public var id: String
        /// The folder's path as recorded in the database, or `nil` if it can't be read.
        public var root: String?
    }

    /// Every folder that has a store in `directory`, sorted by ID.
    ///
    /// A store is a file named `<id>.sqlite` where `<id>` is 16 lowercase hex characters,
    /// the form ``id(for:)`` produces; other files are ignored. The root is read from each
    /// database's `meta` table so it can be shown; a database that can't be read is still
    /// listed, with `root` set to `nil`, so it can be removed.
    ///
    /// - Parameter directory: The directory that holds the stores.
    /// - Returns: The folders, or an empty array when the directory doesn't exist.
    /// - Throws: A file system error if the directory exists but can't be listed.
    public static func indexedFolders(in directory: URL = defaultDirectory) throws -> [IndexedFolder] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let hex = Set("0123456789abcdef")
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".sqlite") }
            .map { String($0.dropLast(".sqlite".count)) }
            .filter { $0.count == 16 && $0.allSatisfy(hex.contains) }
            .sorted()
            .map { id in IndexedFolder(id: id, root: recordedRoot(of: directory.appending(path: "\(id).sqlite"))) }
    }

    /// The root recorded in a database's `meta` table, or `nil` if it can't be read.
    private static func recordedRoot(of url: URL) -> String? {
        guard let database = try? SQLiteDatabase(path: url.path) else { return nil }
        var root: String?
        try? database.query("SELECT value FROM meta WHERE key = 'root'") { root = $0.text(0) }
        return root
    }

    /// Deletes a folder's database with its `-wal` and `-shm` files.
    ///
    /// Missing files are ignored. No ``Store`` for this folder should be open.
    ///
    /// - Parameters:
    ///   - id: The folder's ID (``id(for:)``).
    ///   - directory: The directory that holds the stores.
    /// - Throws: A file system error if an existing file can't be deleted.
    static func deleteDatabase(id: String, in directory: URL = defaultDirectory) throws {
        for suffix in ["", "-wal", "-shm"] {
            let url = directory.appending(path: "\(id).sqlite\(suffix)")
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Opening

    /// Opens the store for a folder, creating the directory and the database if needed.
    ///
    /// Opening is cheap whatever the size of the store: it creates missing tables and
    /// checks the recorded root, but reads no passages. If the database records a different
    /// root, it is emptied and claimed for this one. A database from before the full-text
    /// index existed has it filled once here, which reads every passage.
    ///
    /// - Parameters:
    ///   - root: The folder to index or ask about.
    ///   - directory: Where the database lives; defaults to ``defaultDirectory``.
    /// - Throws: A file system error if the directory can't be created, or
    ///   ``SQLiteDatabase/Error`` if the file can't be opened or isn't an SQLite database.
    public convenience init(for root: URL, in directory: URL = defaultDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(path: Self.location(for: root, in: directory).path)
        try self.init(root: root, database: database)
    }

    /// A store that lives only in memory and disappears with the object.
    ///
    /// Behaves exactly like a store on disk; tests use it to avoid temporary files.
    ///
    /// - Parameter root: The folder the store pretends to describe.
    /// - Throws: ``SQLiteDatabase/Error`` if SQLite can't create the database.
    static func inMemory(for root: URL) throws -> Store {
        try Store(root: root, database: SQLiteDatabase(path: ":memory:"))
    }

    /// Creates the schema if needed and claims the database for `root`.
    private init(root: URL, database: SQLiteDatabase) throws {
        self.root = root.standardizedFileURL.path
        self.database = database
        try database.execute(Self.schema)
        try claimRoot()
        try fillFullTextIndex()
    }

    /// Fills `chunks_fts` from `chunks` once, for databases created before it existed.
    ///
    /// The triggers keep it in step from then on. The meta key `fts` records that it was
    /// filled, so later opens don't count or read the passages.
    private func fillFullTextIndex() throws {
        var filled = false
        try database.query("SELECT 1 FROM meta WHERE key = 'fts'") { _ in filled = true }
        guard !filled else { return }
        try database.transaction {
            try database.execute("DELETE FROM chunks_fts; INSERT INTO chunks_fts (id, text) SELECT id, text FROM chunks;")
            try database.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('fts', '1')")
        }
    }

    /// Makes sure the database belongs to ``root``.
    ///
    /// A new database gets ``root`` recorded. A database that records another folder (only
    /// possible through a hash collision of ``id(for:)``) is emptied first, in the same
    /// transaction, so the next run indexes everything again.
    private func claimRoot() throws {
        var recorded: String?
        try database.query("SELECT value FROM meta WHERE key = 'root'") { recorded = $0.text(0) }
        guard recorded != root else { return }
        try database.transaction {
            if recorded != nil { try removeAll() }
            try database.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('root', ?)", .text(root))
        }
    }

    // MARK: - Files

    /// The number of indexed files.
    ///
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    public var fileCount: Int {
        get throws { Int(try database.scalar("SELECT COUNT(*) FROM files") ?? 0) }
    }

    /// The relative paths of all indexed files, sorted.
    ///
    /// ``Indexer`` compares them with the files on disk to find deleted ones.
    /// Only paths are read, not passages.
    ///
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func filePaths() throws -> [String] {
        var paths: [String] = []
        try database.query("SELECT path FROM files ORDER BY path") { paths.append($0.text(0)) }
        return paths
    }

    /// What was indexed for one file.
    ///
    /// ``Indexer`` compares the entry's date and size with the file on disk to
    /// decide whether to index it again.
    ///
    /// - Parameter path: The file's path relative to ``root``.
    /// - Returns: The date, size and passage IDs in order, or `nil` if the file isn't indexed.
    ///   A file indexed with no passages (an empty file) has an empty ``FileEntry/chunkIDs``.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func fileEntry(for path: String) throws -> FileEntry? {
        var entry: FileEntry?
        try database.query("SELECT modified, size FROM files WHERE path = ?", [.text(path)]) { row in
            entry = FileEntry(
                modified: Date(timeIntervalSinceReferenceDate: row.real(0)), size: row.integer(1), chunkIDs: []
            )
        }
        try database.query("SELECT id FROM chunks WHERE path = ? ORDER BY ordinal", [.text(path)]) { row in
            entry?.chunkIDs.append(row.text(0))
        }
        return entry
    }

    /// Records a file and its passages, replacing whatever was recorded for it.
    ///
    /// Everything happens in one transaction: either the old record is completely replaced
    /// by the new one, or, if anything fails, the old record stays as it was. A run that is
    /// interrupted therefore keeps every file it finished and never leaves one half recorded.
    ///
    /// ```swift
    /// let id = "\(Store.id(for: root)):notes/a.md#0"
    /// try store.replaceFile("notes/a.md", modified: date, size: 812,
    ///                       chunks: [(id, Store.Chunk(path: "notes/a.md", ordinal: 0, text: "…"))])
    /// ```
    ///
    /// - Parameters:
    ///   - path: The file's path relative to ``root``.
    ///   - modified: The file's modification date; stored exactly, so ``fileEntry(for:)``
    ///     returns an identical `Date`.
    ///   - size: The file's size in bytes.
    ///   - chunks: The passages with their IDs, which must be unique across the store. May be empty.
    /// - Throws: ``SQLiteDatabase/Error``, for example when a passage ID already belongs to
    ///   another file; nothing is changed then.
    func replaceFile(_ path: String, modified: Date, size: Int, chunks: [(id: String, chunk: Chunk)]) throws {
        try database.transaction {
            try removeFile(path)
            try database.run(
                "INSERT INTO files (path, modified, size) VALUES (?, ?, ?)",
                .text(path), .real(modified.timeIntervalSinceReferenceDate), .integer(size)
            )
            for (id, chunk) in chunks {
                try database.run(
                    "INSERT INTO chunks (id, path, ordinal, text, length) VALUES (?, ?, ?, ?, ?)",
                    .text(id), .text(path), .integer(chunk.ordinal), .text(chunk.text), .integer(chunk.text.count)
                )
            }
        }
    }

    /// Forgets a file and its passages.
    ///
    /// The passages go with the file row (`ON DELETE CASCADE`), and the triggers remove them
    /// from the full-text index.
    ///
    /// - Parameter path: The file's path relative to ``root``. Unknown paths are ignored.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be written.
    func removeFile(_ path: String) throws {
        try database.run("DELETE FROM files WHERE path = ?", .text(path))
    }

    /// Forgets every file and passage, keeping the recorded root.
    ///
    /// Used by `--rebuild`, and when the database belongs to another folder.
    ///
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be written.
    func removeAll() throws {
        try database.execute("DELETE FROM chunks; DELETE FROM files;")
    }

    // MARK: - Passages

    /// The number of stored passages.
    ///
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    public var chunkCount: Int {
        get throws { Int(try database.scalar("SELECT COUNT(*) FROM chunks") ?? 0) }
    }

    /// Looks up passages by ID.
    ///
    /// Returns them in the order of `ids`; unknown IDs are left out.
    ///
    /// - Parameter ids: Passage IDs in any number; they are looked up in batches of 500.
    /// - Returns: The found passages with their IDs, in the order of `ids`.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func chunks(ids: [String]) throws -> [(id: String, chunk: Chunk)] {
        guard !ids.isEmpty else { return [] }
        var found: [String: Chunk] = [:]
        // SQLite allows up to 32,766 parameters per statement; stay well below.
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            try database.query(
                "SELECT id, path, ordinal, text FROM chunks WHERE id IN (\(placeholders))", batch.map { .text($0) }
            ) { row in
                found[row.text(0)] = Chunk(path: row.text(1), ordinal: row.integer(2), text: row.text(3))
            }
        }
        return ids.compactMap { id in found[id].map { (id, $0) } }
    }

    // MARK: - Search

    /// The passages that contain any of `terms`, best first by BM25.
    ///
    /// The terms are joined with `OR` (``matchExpression(for:)``), so one term that no
    /// passage contains doesn't hide the others. BM25 weighs rare terms more than common
    /// ones and rewards passages that contain more of the terms, so a passage with every
    /// term usually ranks first. Each term also matches words that start with it
    /// ("backup" finds "backups").
    ///
    /// ```swift
    /// let hits = try store.search(["turm", "babel"], limit: 6)   // Genesis 11 first
    /// ```
    ///
    /// - Parameters:
    ///   - terms: Words to look for, as ``Retriever/keywords(in:)`` gives them. Case and
    ///     diacritics don't matter.
    ///   - limit: Most passages to return.
    /// - Returns: Up to `limit` passages with their IDs, best first; empty for no terms.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func search(_ terms: [String], limit: Int) throws -> [(id: String, chunk: Chunk)] {
        guard limit > 0, let expression = Self.matchExpression(for: terms) else { return [] }
        var found: [(id: String, chunk: Chunk)] = []
        try database.query("""
            SELECT c.id, c.path, c.ordinal, c.text
            FROM (SELECT id, rank FROM chunks_fts WHERE chunks_fts MATCH ? ORDER BY rank LIMIT ?) AS f
            JOIN chunks AS c ON c.id = f.id
            ORDER BY f.rank
            """, [.text(expression), .integer(limit)]
        ) { row in
            found.append((row.text(0), Chunk(path: row.text(1), ordinal: row.integer(2), text: row.text(3))))
        }
        return found
    }

    /// The FTS5 query for `terms`: each term quoted as a prefix, joined with `OR`.
    ///
    /// Quoting makes every term a plain string, so characters FTS5 treats as syntax
    /// (`-`, `:`, `*`, `AND`) are searched as text; a `"` inside a term is doubled.
    ///
    /// - Returns: For `["turm", "babel"]`: `"turm"* OR "babel"*`. `nil` when no term has
    ///   any text left after trimming.
    static func matchExpression(for terms: [String]) -> String? {
        let quoted = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }
        return quoted.isEmpty ? nil : quoted.joined(separator: " OR ")
    }
}
