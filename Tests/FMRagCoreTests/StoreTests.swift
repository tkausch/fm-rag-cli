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

    /// Fills `store` with two files: vacation.md (two passages) and ops.pdf (one).
    func fill(_ store: Store) throws {
        try store.replaceFile("handbook/vacation.md", modified: vacationDate, size: 5120,
                              passages: ["# Vacation\n\n25 days.", "Carry-over until März."])
        try store.replaceFile("ops.pdf", modified: opsDate, size: 90_210,
                              passages: ["Backups are kept for 30 days."])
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

    @Test("A new store is empty and knows its standardised root")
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


    @Test("A file that isn't a database can't be opened")
    func corruptDatabase() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: Store.location(for: root, in: directory))
        #expect(throws: SQLiteDatabase.Error.self) { try Store(for: root, in: directory) }
    }

    // MARK: - Files

    @Test("A recorded file reads back with its date, size and passages in order")
    func entry() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        let entry = try #require(try store.fileEntry(for: "handbook/vacation.md"))
        #expect(entry.modified == vacationDate)
        #expect(entry.size == 5120)
        #expect(try store.chunks(of: "handbook/vacation.md") == [
            Store.Chunk(path: "handbook/vacation.md", ordinal: 0, text: "# Vacation\n\n25 days."),
            Store.Chunk(path: "handbook/vacation.md", ordinal: 1, text: "Carry-over until März."),
        ])
        #expect(try store.fileEntry(for: "missing.md") == nil)
        #expect(try store.chunks(of: "missing.md").isEmpty)
    }

    @Test("Dates read back exactly, so unchanged files stay unchanged")
    func exactDates() throws {
        let date = try #require(
            FileManager.default.attributesOfItem(atPath: #filePath)[.modificationDate] as? Date
        )
        let store = try Store.inMemory(for: root)
        try store.replaceFile("file.md", modified: date, size: 1, passages: [])
        #expect(try store.fileEntry(for: "file.md")?.modified == date)
    }

    @Test("Paths are listed sorted")
    func filePaths() throws {
        let store = try Store.inMemory(for: root)
        for path in ["z.md", "a/b.md", "B.md", "a.md"] {
            try store.replaceFile(path, modified: .now, size: 1, passages: [])
        }
        #expect(try store.filePaths() == ["B.md", "a.md", "a/b.md", "z.md"])
    }

    @Test("Replacing a file swaps its record and all its passages")
    func replace() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        try store.replaceFile("handbook/vacation.md", modified: opsDate, size: 7, passages: ["Now 26 days."])

        #expect(try store.fileEntry(for: "handbook/vacation.md")?.size == 7)
        #expect(try store.chunks(of: "handbook/vacation.md").map(\.text) == ["Now 26 days."])
        #expect(try store.chunkCount == 2)
    }

    @Test("A failed replace leaves the previous record untouched")
    func replaceIsAtomic() throws {
        let store = try Store(for: root, in: directory)
        try fill(store)
        // A test-only trigger makes the second insert fail, halfway through the replace.
        let other = try SQLiteDatabase(path: Store.location(for: root, in: directory).path)
        try other.execute(
            "CREATE TRIGGER fail BEFORE INSERT ON chunks WHEN new.text = 'boom' BEGIN SELECT RAISE(ABORT, 'boom'); END;"
        )
        #expect(throws: SQLiteDatabase.Error.self) {
            try store.replaceFile("ops.pdf", modified: .now, size: 1, passages: ["first", "boom"])
        }
        #expect(try store.fileEntry(for: "ops.pdf")?.size == 90_210)
        #expect(try store.chunks(of: "ops.pdf").map(\.text) == ["Backups are kept for 30 days."])
        #expect(try store.search(["first"], limit: 5).isEmpty)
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

    @Test("Passage positions follow the order given, from 0")
    func ordinals() throws {
        let store = try Store.inMemory(for: root)
        let texts = (0..<1_200).map { "Passage \($0)" }
        try store.replaceFile("big.md", modified: .now, size: 1, passages: texts)
        let found = try store.chunks(of: "big.md")
        #expect(found.map(\.ordinal) == Array(0..<1_200))
        #expect(found.map(\.text) == texts)
    }

    @Test("Text with emoji, umlauts and NUL characters is stored unchanged")
    func textRoundTrip() throws {
        let store = try Store.inMemory(for: root)
        let text = "Grüsse 👋🏽 aus Zürich\u{0}und weiter — 日本語"
        try store.replaceFile("a.md", modified: .now, size: 1, passages: [text])
        #expect(try store.chunks(of: "a.md").first?.text == text)
    }

    // MARK: - All stores

    @Test("Stores are listed by ID; other files are ignored")
    func listsStores() throws {
        let other = URL(filePath: "/Users/me/Notes")
        do {
            _ = try Store(for: root, in: directory)
            _ = try Store(for: other, in: directory)
        }
        try Data().write(to: directory.appending(path: "notes.sqlite"))
        try Data().write(to: directory.appending(path: "README.txt"))

        #expect(try Store.storeIDs(in: directory) == [id, Store.id(for: other)].sorted())
    }

    @Test("A missing directory has no stores")
    func missingDirectoryIsEmpty() throws {
        #expect(try Store.storeIDs(in: directory.appending(path: "missing")).isEmpty)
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
        #expect(try Store.storeIDs(in: directory) == [Store.id(for: other)])
        try Store.deleteDatabase(id: id, in: directory)  // already gone: no error
    }

    // MARK: - Search

    /// The passages a search returns as `path#ordinal`, best first.
    func searchIDs(_ store: Store, _ terms: [String], limit: Int = 10) throws -> [String] {
        try store.search(terms, limit: limit).map { "\($0.chunk.path)#\($0.chunk.ordinal)" }
    }

    @Test("A search finds passages by word, ignoring case and diacritics")
    func searchFolds() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["marz"]) == ["handbook/vacation.md#1"])
        #expect(try searchIDs(store, ["BACKUPS"]) == ["ops.pdf#0"])
        let hit = try #require(try store.search(["vacation"], limit: 1).first)
        #expect(hit.chunk == Store.Chunk(path: "handbook/vacation.md", ordinal: 0, text: "# Vacation\n\n25 days."))
    }

    @Test("A term also matches words that start with it")
    func searchPrefix() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["backup"]) == ["ops.pdf#0"])
    }

    @Test("Terms are joined with OR: a term no passage contains hides nothing")
    func searchOr() throws {
        let store = try Store.inMemory(for: root)
        try fill(store)
        #expect(try searchIDs(store, ["backups", "zebra"]) == ["ops.pdf#0"])
        #expect(Set(try searchIDs(store, ["backups", "carry"])).count == 2)
    }

    @Test("A passage with more of the terms ranks first")
    func searchRanking() throws {
        let store = try Store.inMemory(for: root)
        try store.replaceFile("a.md", modified: .now, size: 1, passages: [
            "The tower stood in the plain.", "The tower of Babel reached to heaven.", "Babylon was a city.",
        ])
        #expect(try searchIDs(store, ["tower", "babel"]).first == "a.md#1")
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
                              passages: ["Now 26 days."])
        #expect(try searchIDs(store, ["carry"]).isEmpty)
        #expect(try searchIDs(store, ["now"]) == ["handbook/vacation.md#0"])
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

    @Test("The full-text index keeps no copy of the text and stays consistent with the passages")
    func indexWithoutCopy() throws {
        do {
            let store = try Store(for: root, in: directory)
            try fill(store)
            try store.replaceFile("handbook/vacation.md", modified: .now, size: 1,
                                  passages: ["Now 26 days."])
            try store.removeFile("ops.pdf")
        }
        let database = try SQLiteDatabase(path: Store.location(for: root, in: directory).path)
        // An external-content FTS5 table has no shadow table holding the text.
        #expect(try database.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name = 'chunks_fts_content'") == 0)
        // FTS5 compares the index with the text in `chunks` and fails if they disagree.
        try database.execute("INSERT INTO chunks_fts (chunks_fts) VALUES ('integrity-check');")
    }
}
