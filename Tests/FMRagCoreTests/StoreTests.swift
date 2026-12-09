import Foundation
import Testing
@testable import FMRagCore

@Suite("Store")
final class StoreTests {
    /// A fresh directory per test for on-disk stores, so tests never touch Application Support.
    let directory: URL
    let root = URL(filePath: "/Users/me/Docs")
    lazy var id = Store.id(for: root)

    init() {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "StoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Fixtures

    let vacationDate = Date(timeIntervalSinceReferenceDate: 786_000_000.123456)
    let opsDate = Date(timeIntervalSinceReferenceDate: 786_123_456.987654)

    /// Passages for `path`, with IDs as ``Indexer`` builds them.
    func passages(_ path: String, _ texts: String...) -> [(id: String, chunk: Store.Chunk)] {
        texts.enumerated().map { ordinal, text in
            ("\(id):\(path)#\(ordinal)", Store.Chunk(path: path, ordinal: ordinal, text: text))
        }
    }

    /// Fills `store` with two files: vacation.md (two passages) and ops.pdf (one).
    func fill(_ store: Store) throws {
        try store.replaceFile("handbook/vacation.md", modified: vacationDate, size: 5120,
                              chunks: passages("handbook/vacation.md", "# Vacation\n\n25 days.", "Carry-over until März."))
        try store.replaceFile("ops.pdf", modified: opsDate, size: 90_210,
                              chunks: passages("ops.pdf", "Backups are kept for 30 days."))
    }

    // MARK: - Identity

    @Test("The ID is the first 8 bytes of the SHA-256 of the path, in hex")
    func knownID() {
        // printf '/Users/me/Docs' | shasum -a 256 | cut -c1-16
        // Changing this value orphans every existing index, so it is pinned.
        #expect(Store.id(for: root) == "2d9b9142c206a3a6")
    }

    @Test("The ID is 16 lowercase hex characters", arguments: ["/", "/tmp", "/Users/me/Docs", "/Users/me/Ferien Übersicht"])
    func idFormat(_ path: String) {
        let id = Store.id(for: URL(filePath: path))
        #expect(id.count == 16)
        #expect(id.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test("Different folders get different IDs")
    func distinctIDs() {
        let ids = ["/Users/me/Docs", "/Users/me/docs", "/Users/me/Docs2", "/Users/you/Docs"]
            .map { Store.id(for: URL(filePath: $0)) }
        #expect(Set(ids).count == ids.count)
    }

    @Test("Equivalent spellings of a path get the same ID", arguments: [
        "/Users/me/Docs/", "/Users/me/./Docs", "/Users/me/Other/../Docs",
    ])
    func standardisedID(_ path: String) {
        #expect(Store.id(for: URL(filePath: path)) == Store.id(for: root))
    }

    @Test("A folder opened through a symlink gets its own ID (symlinks are not resolved)")
    func symlinkGetsOwnID() throws {
        let real = directory.appending(path: "real", directoryHint: .isDirectory)
        let link = directory.appending(path: "link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(Store.id(for: link) != Store.id(for: real))
    }

    // MARK: - Location and opening

    @Test("The database file is <directory>/<id>.sqlite")
    func location() {
        let url = Store.location(for: root, in: directory)
        #expect(url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        #expect(url.lastPathComponent == "2d9b9142c206a3a6.sqlite")
    }

    @Test("The default directory is Application Support/fm-rag")
    func defaultDirectory() {
        #expect(Store.defaultDirectory.lastPathComponent == "fm-rag")
        #expect(Store.defaultDirectory.deletingLastPathComponent().lastPathComponent == "Application Support")
    }

    @Test("A new store is empty and records the standardised root")
    func newStore() throws {
        let store = try Store.inMemory(for: URL(filePath: "/Users/me/Other/../Docs/"))
        #expect(store.root == "/Users/me/Docs")
        #expect(try store.fileCount == 0)
        #expect(try store.chunkCount == 0)
        #expect(try store.filePaths().isEmpty)
    }

    @Test("Opening creates the directory and the database file")
    func createsDatabase() throws {
        let nested = directory.appending(path: "a/b", directoryHint: .isDirectory)
        _ = try Store(for: root, in: nested)
        #expect(FileManager.default.fileExists(atPath: Store.location(for: root, in: nested).path))
    }

    @Test("Data survives closing and reopening the database")
    func persistence() throws {
        try fill(Store(for: root, in: directory))
        let reopened = try Store(for: root, in: directory)
        #expect(try reopened.filePaths() == ["handbook/vacation.md", "ops.pdf"])
        #expect(try reopened.chunkCount == 3)
        #expect(try reopened.fileEntry(for: "ops.pdf")?.modified == opsDate)
    }

    @Test("Stores for different folders are kept apart")
    func separateFolders() throws {
        try fill(Store(for: root, in: directory))
        let other = try Store(for: URL(filePath: "/Users/me/Other"), in: directory)
        #expect(try other.fileCount == 0)
        #expect(try Store(for: root, in: directory).fileCount == 2)
    }

    @Test("A database recorded for another root is emptied on open")
    func foreignRoot() throws {
        // Simulate a hash collision: copy root's database to the file of another folder.
        try fill(Store(for: root, in: directory))
        let other = URL(filePath: "/Users/someone/Else")
        try FileManager.default.copyItem(at: Store.location(for: root, in: directory),
                                         to: Store.location(for: other, in: directory))
        let store = try Store(for: other, in: directory)
        #expect(store.root == "/Users/someone/Else")
        #expect(try store.fileCount == 0)
        #expect(try store.chunkCount == 0)
    }

    @Test("A file that isn't a database can't be opened")
    func corruptDatabase() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: Store.location(for: root, in: directory))
        #expect(throws: SQLiteDatabase.Error.self) { try Store(for: root, in: directory) }
    }

    // MARK: - Files

    @Test("A recorded file reads back with its date, size and passage IDs in order")
    func entry() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        let entry = try #require(try store.fileEntry(for: "handbook/vacation.md"))
        #expect(entry.modified == vacationDate)
        #expect(entry.size == 5120)
        #expect(entry.chunkIDs == ["\(id):handbook/vacation.md#0", "\(id):handbook/vacation.md#1"])
        #expect(try store.fileEntry(for: "missing.md") == nil)
    }

    @Test("Dates read back exactly, so unchanged files stay unchanged")
    func exactDates() throws {
        let date = try #require(
            FileManager.default.attributesOfItem(atPath: #filePath)[.modificationDate] as? Date
        )
        let store = try Store.inMemory(for: root)
        try store.replaceFile("file.md", modified: date, size: 1, chunks: [])
        #expect(try store.fileEntry(for: "file.md")?.modified == date)
    }

    @Test("Paths are listed sorted")
    func filePaths() throws {
        let store = try Store.inMemory(for: root)
        for path in ["z.md", "a/b.md", "B.md", "a.md"] {
            try store.replaceFile(path, modified: .now, size: 1, chunks: [])
        }
        #expect(try store.filePaths() == ["B.md", "a.md", "a/b.md", "z.md"])
    }

    @Test("Replacing a file swaps its record and all its passages")
    func replace() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        try store.replaceFile("handbook/vacation.md", modified: opsDate, size: 7,
                              chunks: passages("handbook/vacation.md", "Now 26 days."))

        let entry = try #require(try store.fileEntry(for: "handbook/vacation.md"))
        #expect(entry.size == 7)
        #expect(entry.chunkIDs == ["\(id):handbook/vacation.md#0"])
        #expect(try store.chunks(ids: ["\(id):handbook/vacation.md#1"]).isEmpty)
        #expect(try store.chunkCount == 2)
        #expect(try store.chunks(ids: entry.chunkIDs).first?.chunk.text == "Now 26 days.")
    }

    @Test("A failed replace leaves the previous record untouched")
    func replaceIsAtomic() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        // Two passages with the same ID violate the primary key halfway through.
        let duplicate = passages("ops.pdf", "first") + passages("ops.pdf", "second")
        #expect(throws: SQLiteDatabase.Error.self) {
            try store.replaceFile("ops.pdf", modified: .now, size: 1, chunks: duplicate)
        }
        #expect(try store.fileEntry(for: "ops.pdf")?.size == 90_210)
        #expect(try store.chunks(ids: ["\(id):ops.pdf#0"]).first?.chunk.text == "Backups are kept for 30 days.")
    }

    @Test("Removing a file removes its passages too")
    func removeFile() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        try store.removeFile("handbook/vacation.md")
        #expect(try store.filePaths() == ["ops.pdf"])
        #expect(try store.chunkCount == 1)
        try store.removeFile("never-indexed.md") // no error
    }

    @Test("Removing everything empties the store")
    func removeAll() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        try store.removeAll()
        #expect(try store.fileCount == 0)
        #expect(try store.chunkCount == 0)
    }

    // MARK: - Passages

    @Test("Passages are returned in the order of the requested IDs; unknown IDs are left out")
    func chunksByID() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        let ids = ["\(id):ops.pdf#0", "\(id):gone.md#0", "\(id):handbook/vacation.md#1"]
        let found = try store.chunks(ids: ids)
        #expect(found.map(\.id) == [ids[0], ids[2]])
        #expect(found[1].chunk == Store.Chunk(path: "handbook/vacation.md", ordinal: 1, text: "Carry-over until März."))
        #expect(try store.chunks(ids: []).isEmpty)
    }

    @Test("More IDs than one SQL statement allows are looked up in batches")
    func manyIDs() throws {
        let store = try Store.inMemory(for: root)
        let texts = (0..<1_200).map { "Passage \($0)" }
        let chunks = texts.enumerated().map { ordinal, text in
            ("\(id):big.md#\(ordinal)", Store.Chunk(path: "big.md", ordinal: ordinal, text: text))
        }
        try store.replaceFile("big.md", modified: .now, size: 1, chunks: chunks)
        let found = try store.chunks(ids: chunks.map(\.0).reversed())
        #expect(found.count == 1_200)
        #expect(found.first?.chunk.text == "Passage 1199")
    }

    @Test("Text with emoji, umlauts and NUL characters is stored unchanged")
    func textRoundTrip() throws {
        let store = try Store.inMemory(for: root)
        let text = "Grüsse 👋🏽 aus Zürich\u{0}und weiter — 日本語"
        try store.replaceFile("a.md", modified: .now, size: 1, chunks: passages("a.md", text))
        #expect(try store.chunks(ids: ["\(id):a.md#0"]).first?.chunk.text == text)
    }

    // MARK: - All stores

    @Test("Indexed folders are listed by ID with their recorded roots; other files are ignored")
    func listsIndexedFolders() throws {
        let other = URL(filePath: "/Users/me/Notes")
        do {
            _ = try Store(for: root, in: directory)
            _ = try Store(for: other, in: directory)
        }
        try Data().write(to: directory.appending(path: "notes.sqlite"))
        try Data().write(to: directory.appending(path: "README.txt"))

        let folders = try Store.indexedFolders(in: directory)
        let expected = [Store.IndexedFolder(id: id, root: root.path),
                        Store.IndexedFolder(id: Store.id(for: other), root: other.path)]
        #expect(folders == expected.sorted { $0.id < $1.id })
    }

    @Test("A missing directory has no indexed folders")
    func missingDirectoryIsEmpty() throws {
        #expect(try Store.indexedFolders(in: directory.appending(path: "missing")).isEmpty)
    }

    @Test("Deleting a database removes it with its -wal and -shm files and leaves others")
    func deletesDatabase() throws {
        let other = URL(filePath: "/Users/me/Notes")
        do {
            let store = try Store(for: root, in: directory)
            try fill(store)
            _ = try Store(for: other, in: directory)
        }
        for suffix in ["-wal", "-shm"] {
            try Data().write(to: directory.appending(path: "\(id).sqlite\(suffix)"))
        }

        try Store.deleteDatabase(id: id, in: directory)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!left.contains { $0.hasPrefix(id) })
        #expect(try Store.indexedFolders(in: directory).map(\.id) == [Store.id(for: other)])
        try Store.deleteDatabase(id: id, in: directory)  // already gone: no error
    }

    // MARK: - Search

    /// IDs of the passages a search returns, best first.
    func searchIDs(_ store: Store, _ terms: [String], limit: Int = 10) throws -> [String] {
        try store.search(terms, limit: limit).map(\.id)
    }

    @Test("A search finds passages by word, ignoring case and diacritics")
    func searchFolds() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["marz"]) == ["\(id):handbook/vacation.md#1"])
        #expect(try searchIDs(store, ["BACKUPS"]) == ["\(id):ops.pdf#0"])
        let hit = try #require(try store.search(["vacation"], limit: 1).first)
        #expect(hit.chunk == Store.Chunk(path: "handbook/vacation.md", ordinal: 0, text: "# Vacation\n\n25 days."))
    }

    @Test("A term also matches words that start with it")
    func searchPrefix() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["backup"]) == ["\(id):ops.pdf#0"])
    }

    @Test("Terms are joined with OR: a term no passage contains hides nothing")
    func searchOr() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["backups", "zebra"]) == ["\(id):ops.pdf#0"])
        #expect(Set(try searchIDs(store, ["backups", "carry"])).count == 2)
    }

    @Test("A passage with more of the terms ranks first")
    func searchRanking() throws {
        let store = try Store.inMemory(for: root)
        try store.replaceFile("a.md", modified: .now, size: 1, chunks: passages(
            "a.md", "The tower stood in the plain.", "The tower of Babel reached to heaven.", "Babylon was a city."
        ))
        #expect(try searchIDs(store, ["tower", "babel"]).first == "\(id):a.md#1")
    }

    @Test("At most limit passages are returned; no terms or no limit gives none")
    func searchLimit() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["days"], limit: 1).count == 1)
        #expect(try searchIDs(store, ["days"]).count == 2)
        #expect(try searchIDs(store, []).isEmpty)
        #expect(try searchIDs(store, ["  "]).isEmpty)
        #expect(try searchIDs(store, ["days"], limit: 0).isEmpty)
    }

    @Test("Replacing, removing and emptying keep the search in step with the passages")
    func searchStaysInStep() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        try store.replaceFile("handbook/vacation.md", modified: .now, size: 1,
                              chunks: passages("handbook/vacation.md", "Now 26 days."))
        #expect(try searchIDs(store, ["carry"]).isEmpty)
        #expect(try searchIDs(store, ["now"]) == ["\(id):handbook/vacation.md#0"])
        try store.removeFile("ops.pdf")
        #expect(try searchIDs(store, ["backups"]).isEmpty)
        try store.removeAll()
        #expect(try searchIDs(store, ["now"]).isEmpty)
    }

    @Test("Characters that are FTS5 syntax are searched as text", arguments: [
        "a\"b", "-days", "AND", "NEAR(", "col:days", "*", "^days",
    ])
    func searchSyntax(term: String) throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        _ = try store.search([term], limit: 5)  // must not throw
    }

    @Test("The match expression quotes each term as a prefix and joins them with OR")
    func matchExpression() {
        #expect(Store.matchExpression(for: ["turm", "babel"]) == "\"turm\"* OR \"babel\"*")
        #expect(Store.matchExpression(for: ["a\"b"]) == "\"a\"\"b\"*")
        #expect(Store.matchExpression(for: [" ", ""]) == nil)
        #expect(Store.matchExpression(for: []) == nil)
    }

    @Test("A database from before the full-text index gets it filled on open")
    func fillsOldDatabase() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let old = try SQLiteDatabase(path: Store.location(for: root, in: directory).path)
            try old.execute("""
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE files (path TEXT PRIMARY KEY, modified REAL NOT NULL, size INTEGER NOT NULL);
                CREATE TABLE chunks (id TEXT PRIMARY KEY, path TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
                                     ordinal INTEGER NOT NULL, text TEXT NOT NULL, length INTEGER NOT NULL);
                """)
            try old.run("INSERT INTO meta VALUES ('root', ?)", .text(root.standardizedFileURL.path))
            try old.run("INSERT INTO files VALUES ('ops.pdf', 0, 1)")
            try old.run("INSERT INTO chunks VALUES (?, 'ops.pdf', 0, 'Backups are kept for 30 days.', 29)",
                        .text("\(id):ops.pdf#0"))
        }
        #expect(try searchIDs(Store(for: root, in: directory), ["backups"]) == ["\(id):ops.pdf#0"])
        // Opening again doesn't fill it a second time.
        #expect(try searchIDs(Store(for: root, in: directory), ["backups"]) == ["\(id):ops.pdf#0"])
    }
}
