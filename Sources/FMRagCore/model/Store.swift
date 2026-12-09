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
/// - **Passages**: every passage's text, with its file and position.
/// - **A full-text index** over the passages (SQLite FTS5), which ``search(_:limit:)``
///   queries; FTS5 orders the matches by its built-in BM25 rank. ``Retriever`` uses it to
///   find the passages for a question.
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
/// files(path TEXT PRIMARY KEY, modified REAL, size INTEGER)
/// chunks(id INTEGER PRIMARY KEY,
///        path TEXT REFERENCES files ON DELETE CASCADE,
///        ordinal INTEGER, text TEXT, UNIQUE (path, ordinal))
/// chunks_fts(text)                                      -- FTS5, content = chunks, rowid = id
/// ```
///
/// `modified` is seconds since 2001 as an 8-byte float, which reads back as the identical
/// `Date`. Deleting a file row deletes its passages.
///
/// `chunks_fts` is an external-content FTS5 table: it stores only the word index, and reads
/// the text from `chunks`, so the text is stored once. Its rowid is `chunks.id`, an explicit
/// `INTEGER PRIMARY KEY`, which `VACUUM` never renumbers. Triggers on `chunks` add each new
/// passage to the index and remove each deleted one (FTS5's `'delete'` command, which needs
/// the old text), so every write to `chunks`, including cascading deletes, keeps the index in
/// step. `chunks` must therefore never be changed without its triggers. The tokenizer is
/// `unicode61` with `remove_diacritics 2`, so case and diacritics don't matter ("Büro"
/// matches "buro").
///
/// Databases from earlier development versions are not migrated; remove them with
/// `--remove-all` and index again.
///
/// ## Passage IDs
///
/// A passage is identified by its file and position, `(path, ordinal)`, which is unique. Its
/// `id` is a number SQLite assigns on insert; it links the passage to its full-text index rows
/// and is valid only within one database. A file that is indexed again gets new IDs.
///
/// ## Identity and location
///
/// ``id(for:)`` derives a stable 16-character hex ID from the first 8 bytes of the SHA-256
/// of the folder's standardised absolute path (`..` and trailing slashes removed, symlinks
/// not resolved). It names the database (`<directory>/<id>.sqlite`, see
/// ``location(for:in:)``). Moving or renaming
/// the folder, or opening it through a symlink, gives it a new ID and therefore a fresh
/// index. Changing how the ID is computed would orphan every existing index.
///
/// The directory defaults to ``defaultDirectory`` (`~/Library/Application Support/fm-rag`).
/// Tests use ``inMemory(for:)`` or a temporary directory.
///
/// ## Consistency
///
/// Each file is replaced in one transaction (``replaceFile(_:modified:size:passages:)``), so
/// an interrupted run keeps every file indexed so far and never leaves a file half
/// recorded. The database uses write-ahead logging (`-wal` and `-shm` files next to it).
///
/// The database doesn't record which folder it belongs to; the file name, a 64-bit hash of
/// the path, does. Two folders would share a database only through a hash collision, which
/// is negligible (about 3 × 10⁻¹² for 10,000 folders), so it isn't checked.
///
/// ## Example
///
/// ```swift
/// let store = try Store(for: root)                      // creates the database on first run
/// try store.replaceFile("docs/setup.md", modified: date, size: 5120, passages: texts)
/// let hits = try store.search(["setup"], limit: 6)
/// ```
///
/// - Note: A `Store` is used by one task at a time (indexing, then questions); it is
///   `@unchecked Sendable` only so it can be passed between async functions.
/// - SeeAlso: ``Indexer``, which fills it, and ``Retriever``, which reads it.
public final class Store: @unchecked Sendable {
    /// The state a file was indexed in: the date and size ``Indexer`` compares with the disk.
    struct FileEntry: Equatable {
        /// Modification date at the time of indexing; compared exactly to detect changes.
        var modified: Date
        /// File size in bytes at the time of indexing; compared exactly to detect changes.
        var size: Int
    }

    /// One passage of a file, as stored and searched here.
    ///
    /// `(path, ordinal)` identifies the passage; front ends show it as the source.
    public struct Chunk: Equatable, Sendable {
        /// Path of the file, relative to ``Store/root``; shown as the source.
        public var path: String
        /// Position of the passage within its file, from 0; shown as "part ordinal + 1".
        public var ordinal: Int
        /// The passage text, as ``Chunker`` produced it.
        public var text: String
    }

    /// Absolute, standardised path of the indexed folder.
    ///
    /// All file paths in the store are relative to it. It is not stored in the database.
    let root: String

    /// The connection; every SQL statement of fm-rag runs through it.
    private let database: SQLiteDatabase

    /// Connection settings and tables, run each time a store is opened (idempotent).
    ///
    /// - `files`: one row per indexed file, with the date and size that detect changes.
    /// - `chunks`: one row per passage; deleting a file row deletes its passages
    ///   (`ON DELETE CASCADE`, which needs `foreign_keys = ON`). `id` is the explicit rowid
    ///   the full-text index refers to. The `UNIQUE (path, ordinal)` constraint also serves as
    ///   the index for reading a file's passages in order.
    /// - `chunks_fts`: the full-text index over `chunks.text`, without its own copy of the
    ///   text, maintained by the two triggers.
    /// - WAL journal with `synchronous = NORMAL`: fast per-file commits that survive a crash.
    private static let schema = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;
        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY,
            modified REAL NOT NULL,
            size INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY,
            path TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
            ordinal INTEGER NOT NULL,
            text TEXT NOT NULL,
            UNIQUE (path, ordinal)
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            text,
            content = 'chunks',
            content_rowid = 'id',
            tokenize = 'unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER IF NOT EXISTS chunks_fts_insert AFTER INSERT ON chunks BEGIN
            INSERT INTO chunks_fts (rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_fts_delete AFTER DELETE ON chunks BEGIN
            INSERT INTO chunks_fts (chunks_fts, rowid, text) VALUES ('delete', old.id, old.text);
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
    /// same folder always gets the same ID, across runs and machines. It names the database.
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

    /// The IDs of every store in `directory`, sorted.
    ///
    /// A store is a file named `<id>.sqlite` where `<id>` is 16 lowercase hex characters,
    /// the form ``id(for:)`` produces; other files are ignored. The files aren't opened, so a
    /// damaged database is listed too and can be removed.
    ///
    /// - Parameter directory: The directory that holds the stores.
    /// - Returns: The IDs, or an empty array when the directory doesn't exist.
    /// - Throws: A file system error if the directory exists but can't be listed.
    static func storeIDs(in directory: URL = defaultDirectory) throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let hex = Set("0123456789abcdef")
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".sqlite") }
            .map { String($0.dropLast(".sqlite".count)) }
            .filter { $0.count == 16 && $0.allSatisfy(hex.contains) }
            .sorted()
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
    /// Opening is cheap whatever the size of the store: it creates missing tables but reads
    /// no passages.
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

    /// Runs ``schema`` on `database`, creating the tables if needed.
    ///
    /// - Throws: ``SQLiteDatabase/Error`` if the schema can't be created.
    private init(root: URL, database: SQLiteDatabase) throws {
        self.root = root.standardizedFileURL.path
        self.database = database
        try database.execute(Self.schema)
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
    /// - Returns: The date and size, or `nil` if the file isn't indexed.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func fileEntry(for path: String) throws -> FileEntry? {
        var entry: FileEntry?
        try database.query("SELECT modified, size FROM files WHERE path = ?", [.text(path)]) { row in
            entry = FileEntry(modified: Date(timeIntervalSinceReferenceDate: row.real(0)), size: row.integer(1))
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
    /// try store.replaceFile("notes/a.md", modified: date, size: 812, passages: ["First …", "Second …"])
    /// ```
    ///
    /// - Parameters:
    ///   - path: The file's path relative to ``root``.
    ///   - modified: The file's modification date; stored exactly, so ``fileEntry(for:)``
    ///     returns an identical `Date`.
    ///   - size: The file's size in bytes.
    ///   - passages: The file's passage texts in order; the position in the array becomes the
    ///     passage's ordinal. May be empty.
    /// - Throws: ``SQLiteDatabase/Error``; nothing is changed then.
    func replaceFile(_ path: String, modified: Date, size: Int, passages: [String]) throws {
        try database.transaction {
            try removeFile(path)
            try database.run(
                "INSERT INTO files (path, modified, size) VALUES (?, ?, ?)",
                .text(path), .real(modified.timeIntervalSinceReferenceDate), .integer(size)
            )
            for (ordinal, text) in passages.enumerated() {
                try database.run(
                    "INSERT INTO chunks (path, ordinal, text) VALUES (?, ?, ?)",
                    .text(path), .integer(ordinal), .text(text)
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

    /// Forgets every file and passage; the database file and its schema stay.
    ///
    /// ``Indexer`` calls it for a rebuild. The triggers empty the full-text index too.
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

    /// A file's passages in order.
    ///
    /// Reads them through the `(path, ordinal)` index; used by tests and for inspection.
    ///
    /// - Parameter path: The file's path relative to ``root``.
    /// - Returns: The passages, by ordinal; empty for an unknown file or one without text.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func chunks(of path: String) throws -> [Chunk] {
        var found: [Chunk] = []
        try database.query("SELECT ordinal, text FROM chunks WHERE path = ? ORDER BY ordinal", [.text(path)]) { row in
            found.append(Chunk(path: path, ordinal: row.integer(0), text: row.text(1)))
        }
        return found
    }

    // MARK: - Search

    /// The passages that contain any of `terms`, best first by FTS5's `rank`.
    ///
    /// The terms are joined with `OR` (``matchExpression(for:)``), so one term that no
    /// passage contains doesn't hide the others. FTS5's `rank` is its built-in BM25 score: it
    /// weighs rare terms more than common ones and rewards passages that contain more of the
    /// terms, so a passage with every term usually ranks first. Each term also matches words
    /// that start with it ("backup" finds "backups").
    ///
    /// ```swift
    /// let hits = try store.search(["turm", "babel"], limit: 6)   // Genesis 11 first
    /// ```
    ///
    /// - Parameters:
    ///   - terms: Words to look for, as ``Retriever/keywords(in:)`` gives them. Case and
    ///     diacritics don't matter.
    ///   - limit: Most passages to return.
    /// - Returns: Up to `limit` passages with their row IDs, best first; empty for no terms.
    /// - Throws: ``SQLiteDatabase/Error`` if the database can't be read.
    func search(_ terms: [String], limit: Int) throws -> [(id: Int, chunk: Chunk)] {
        guard limit > 0, let expression = Self.matchExpression(for: terms) else { return [] }
        var found: [(id: Int, chunk: Chunk)] = []
        try database.query("""
            SELECT c.id, c.path, c.ordinal, c.text
            FROM (SELECT rowid, rank FROM chunks_fts WHERE chunks_fts MATCH ? ORDER BY rank LIMIT ?) AS f
            JOIN chunks AS c ON c.id = f.rowid
            ORDER BY f.rank
            """, [.text(expression), .integer(limit)]
        ) { row in
            found.append((row.integer(0), Chunk(path: row.text(1), ordinal: row.integer(2), text: row.text(3))))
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
