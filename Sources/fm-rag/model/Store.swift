import CryptoKit
import Foundation

/// The on-disk record of what has been indexed for one folder, kept in an SQLite database.
///
/// ## Overview
///
/// Core Spotlight is good at finding items but not at telling a client what it already
/// holds, and it doesn't reliably return the indexed text. `Store` fills both gaps. It
/// keeps, for one folder:
///
/// - **Files**: every indexed file with the modification date and size it had when indexed.
///   ``Indexer`` compares these (exactly) with the disk to find new, changed and
///   deleted files.
/// - **Passages**: every passage's text, keyed by the same ID used in Spotlight.
///   ``Retriever`` maps search results back to text through ``chunks(ids:)``, and searches
///   the passages directly with ``chunks(matchingAnyOf:)`` when Spotlight returns nothing.
///
/// The text stays in the database file and is read only when needed: opening a store reads
/// nothing, a question via Spotlight reads at most a few hundred passages, and indexing
/// changes only the rows of the files that changed. Memory use therefore doesn't grow with
/// the size of the folder.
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
/// ```
///
/// `modified` is seconds since 2001 as an 8-byte float, which reads back as the identical
/// `Date`. `length` is the passage's length in characters, stored so that
/// ``averageLength`` is a single SQL aggregate. Deleting a file row deletes its passages.
///
/// ## Passage IDs
///
/// One ID ties the records of a passage together: its Spotlight item and its `chunks` row.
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
/// ``location(for:in:)``), the Spotlight index and the Spotlight domain. Moving or renaming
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
final class Store: @unchecked Sendable {
    /// What was indexed for one file: the state it was indexed in, and its passages.
    struct FileEntry: Equatable {
        /// Modification date at the time of indexing; compared exactly to detect changes.
        var modified: Date
        /// File size in bytes at the time of indexing; compared exactly to detect changes.
        var size: Int
        /// IDs of this file's passages in order, `<id>:<path>#<ordinal>`; also their
        /// Spotlight IDs, so they can be deleted there.
        var chunkIDs: [String]
    }

    /// One passage of a file, as stored in Spotlight (`textContent`) and kept here for retrieval.
    struct Chunk: Equatable {
        /// Path of the file, relative to ``Store/root``; shown as the source.
        var path: String
        /// Position of the passage within its file, from 0; shown as "part ordinal + 1".
        var ordinal: Int
        /// The passage text, as ``Chunker`` produced it.
        var text: String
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
    ///   (`ON DELETE CASCADE`, which needs `foreign_keys = ON`). `length` is stored so the
    ///   average passage length is a single `AVG` query.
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
        """

    // MARK: - Identity and location

    /// Where stores are kept unless told otherwise: `~/Library/Application Support/fm-rag`.
    ///
    /// The directory is created by ``init(for:in:)`` when it doesn't exist yet.
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "fm-rag", directoryHint: .isDirectory)
    }

    /// A stable 16-character hex ID for a folder.
    ///
    /// The ID is the first 8 bytes of the SHA-256 of the folder's standardised path, so the
    /// same folder always gets the same ID, across runs and machines. It names the database,
    /// the Spotlight index and the Spotlight domain, and prefixes every passage ID.
    ///
    /// ```swift
    /// Store.id(for: URL(filePath: "/Users/me/Docs"))   // "2d9b9142c206a3a6"
    /// ```
    ///
    /// - Parameter root: The indexed folder. `..` and a trailing slash are removed first;
    ///   symlinks are not resolved, so a folder opened through a symlink gets another ID.
    /// - Returns: 16 lowercase hex characters.
    static func id(for root: URL) -> String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The database file for a folder: `<directory>/<id>.sqlite`.
    ///
    /// SQLite keeps two companion files next to it while it is open, `-wal` and `-shm`.
    /// Deleting all three forgets the folder's passages; its Spotlight items stay until
    /// the next `--rebuild` or until they are deleted from the Spotlight index.
    ///
    /// - Parameters:
    ///   - root: The indexed folder.
    ///   - directory: The directory that holds the stores.
    /// - Returns: The database URL; the file need not exist.
    static func location(for root: URL, in directory: URL = defaultDirectory) -> URL {
        directory.appending(path: "\(id(for: root)).sqlite")
    }

    // MARK: - Opening

    /// Opens the store for a folder, creating the directory and the database if needed.
    ///
    /// Opening is cheap whatever the size of the store: it creates missing tables and
    /// checks the recorded root, but reads no passages. If the database records a different
    /// root, it is emptied and claimed for this one.
    ///
    /// - Parameters:
    ///   - root: The folder to index or ask about.
    ///   - directory: Where the database lives; defaults to ``defaultDirectory``.
    /// - Throws: A file system error if the directory can't be created, or
    ///   ``SQLiteDatabase/Error`` if the file can't be opened or isn't an SQLite database.
    convenience init(for root: URL, in directory: URL = defaultDirectory) throws {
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
    var fileCount: Int {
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
    /// decide whether to index it again, and uses ``FileEntry/chunkIDs`` to delete the old
    /// passages from Spotlight.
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
    ///   - chunks: The passages with their IDs, which must be unique across the store and are
    ///     the same IDs given to Spotlight. May be empty.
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
    /// The passages go with the file row (`ON DELETE CASCADE`). Their Spotlight items are
    /// not touched; ``Indexer`` deletes those first.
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
    var chunkCount: Int {
        get throws { Int(try database.scalar("SELECT COUNT(*) FROM chunks") ?? 0) }
    }

    /// The average passage length in characters, over all passages.
    ///
    /// ``Retriever`` uses it as BM25's average document length. Computed by SQLite from the
    /// stored `length` column, so no passage text is read.
    ///
    /// - Returns: The average, or 0 when the store holds no passages.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    var averageLength: Double {
        get throws { try database.scalar("SELECT AVG(length) FROM chunks") ?? 0 }
    }

    /// Looks up passages by ID; this is how Spotlight results become text.
    ///
    /// ``Retriever`` passes the IDs Spotlight returned, best first, and gets the passages in
    /// that order. IDs Spotlight still knows but the store doesn't (for example after the
    /// store was deleted by hand) are left out.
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

    /// Searches the passages directly; the fallback when Spotlight returns nothing.
    ///
    /// Spotlight may not have finished indexing right after a run, so ``Retriever`` falls
    /// back to this plain substring search and ranks the matches itself. A term matches when
    /// it occurs anywhere in a passage's text or its file path, ignoring case and diacritics
    /// ("uber" finds "Über").
    ///
    /// The passages are read one at a time and only matches are kept, so memory stays small.
    /// The time grows with the size of the store: about 18–30 s for 10,000 files.
    ///
    /// - Parameter terms: Search terms; a passage needs to contain at least one.
    /// - Returns: The matching passages with their IDs, ordered by path and ordinal; empty
    ///   when `terms` is empty.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func chunks(matchingAnyOf terms: [String]) throws -> [(id: String, chunk: Chunk)] {
        guard !terms.isEmpty else { return [] }
        var matches: [(id: String, chunk: Chunk)] = []
        try database.query("SELECT id, path, ordinal, text FROM chunks ORDER BY path, ordinal") { row in
            let path = row.text(1), text = row.text(3)
            let matchesTerm = terms.contains { term in
                text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    || path.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if matchesTerm {
                matches.append((row.text(0), Chunk(path: path, ordinal: row.integer(2), text: text)))
            }
        }
        return matches
    }
}
