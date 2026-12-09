import Foundation
import Testing
@testable import FMRagCore

@Suite("Indexer")
final class IndexerTests {
    /// A fresh folder per test, removed afterwards.
    let root: URL
    /// An in-memory store for `root`.
    let store: Store

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "IndexerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try Store.inMemory(for: root)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes `text` to `path` relative to `root`.
    func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: root.appending(path: path))
    }

    /// Runs the indexer over `root` once.
    @discardableResult
    func index(rebuild: Bool = false) async throws -> Indexer.Report {
        try await Indexer(root: root).run(store: store, rebuild: rebuild)
    }

    @Test("New, unchanged and deleted files are counted and stored")
    func addUnchangedRemove() async throws {
        try write("Backups are kept for 30 days.", to: "a.md")
        let first = try await index()
        #expect(first.added == 1)
        #expect(try store.chunks(of: "a.md").count == 1)

        let second = try await index()
        #expect(second.unchanged == 1 && second.added == 0)

        try FileManager.default.removeItem(at: root.appending(path: "a.md"))
        let third = try await index()
        #expect(third.removed == 1)
        #expect(try store.fileCount == 0)
    }

    @Test("A moved folder keeps its index: nothing is indexed again")
    func movedFolder() async throws {
        let before = root.appending(path: "before", directoryHint: .isDirectory)
        let after = root.appending(path: "after", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
        try Data("Backups are kept for 30 days.".utf8).write(to: before.appending(path: "a.md"))
        #expect(try await Indexer(root: before).run(store: Store(for: before), rebuild: false).added == 1)

        try FileManager.default.moveItem(at: before, to: after)
        let report = try await Indexer(root: after).run(store: Store(for: after), rebuild: false)
        #expect(report.unchanged == 1)
        #expect(report.added == 0 && report.removed == 0 && report.chunks == 0)
    }

    @Test("A file without text is skipped and not recorded")
    func emptyFileSkipped() async throws {
        try write("   \n", to: "empty.md")
        let report = try await index()
        #expect(report.skipped == 1)
        #expect(try store.fileCount == 0)
    }

    @Test("An indexed file that loses its text loses its passages")
    func fileLosesText() async throws {
        try write("Backups are kept for 30 days.", to: "a.md")
        try await index()
        #expect(try store.search(["backups"], limit: 6).count == 1)

        try write("  \n\n  ", to: "a.md")   // a different size, so the change is detected
        let report = try await index()
        #expect(report.skipped == 1)
        #expect(try store.fileCount == 0)
        #expect(try store.chunks(of: "a.md").isEmpty)
        #expect(try store.search(["backups"], limit: 6).isEmpty)
    }
}
