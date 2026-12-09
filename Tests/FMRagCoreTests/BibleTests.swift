import Foundation
import Testing
@testable import FMRagCore

/// Indexer and retriever tests over a real document: `sample/Bible.pdf`, the Luther Bible
/// of 1912 (790 pages, German, public domain; text from eBible.org, `deu1912`).
///
/// ## Overview
///
/// The other indexer and retriever tests use a few short strings. These run the whole index
/// path over a large PDF and then search it, so they catch problems that only show at size:
/// passage boundaries, BM25 order among thousands of passages, and German text with
/// diacritics.
///
/// Indexing the PDF takes a few seconds, so it is done once, in ``indexed``, and shared. The
/// store is in memory and the sample folder is only read, so nothing is written to disk.
/// The suite is serialized because a ``Store`` may be used by one task at a time.
@Suite("Bible.pdf", .serialized)
struct BibleTests {
    /// The repository's `sample` folder, found from this file's path.
    static let folder = URL(filePath: #filePath)
        .deletingLastPathComponent()   // FMRagCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repository root
        .appending(path: "sample", directoryHint: .isDirectory)

    /// Indexes ``folder`` once into an in-memory store.
    ///
    /// - Returns: A fresh store and the report of its first run.
    static func index() async throws -> (store: Store, report: Indexer.Report) {
        let store = try Store.inMemory(for: folder)
        let report = try await Indexer(root: folder).run(store: store, rebuild: false)
        return (store, report)
    }

    /// The shared index, built on first use.
    static let indexed = Task { try await index() }

    /// Retrieves for `question` over the shared index.
    func retrieve(_ question: String, topK: Int = 6) async throws -> [Retriever.Hit] {
        await Retriever(store: try await Self.indexed.value.store).retrieve(question, topK: topK).hits
    }

    // MARK: - Indexer

    @Test("The sample folder holds Bible.pdf")
    func sampleExists() {
        #expect(FileManager.default.fileExists(atPath: Self.folder.appending(path: "Bible.pdf").path))
    }

    @Test("The first run adds the PDF as thousands of passages")
    func firstRun() async throws {
        let (store, report) = try await Self.indexed.value
        #expect(report.added == 1)
        #expect(report.skipped == 0 && report.updated == 0 && report.removed == 0)
        #expect(report.chunks > 3_000)
        #expect(try store.fileCount == 1)
        #expect(try store.chunkCount == report.chunks)
    }

    @Test("Passages are numbered in order and stay within target size plus overlap")
    func passageShape() async throws {
        let (store, _) = try await Self.indexed.value
        let chunks = try store.chunks(of: "Bible.pdf")
        let chunker = Chunker()
        #expect(chunks.map(\.ordinal) == Array(0..<chunks.count))
        #expect(chunks.allSatisfy { !$0.text.isEmpty && $0.text.count <= chunker.targetSize + chunker.overlap })
        #expect(chunks.first?.text.contains("Die Bibel") == true)
        #expect(chunks.contains { $0.text.contains("Am Anfang schuf Gott Himmel und Erde") })
    }

    @Test("A second run finds the PDF unchanged and writes nothing")
    func secondRunUnchanged() async throws {
        let (store, first) = try await Self.indexed.value
        let second = try await Indexer(root: Self.folder).run(store: store, rebuild: false)
        #expect(second.unchanged == 1)
        #expect(second.added == 0 && second.updated == 0 && second.chunks == 0)
        #expect(try store.chunkCount == first.chunks)
    }

    @Test("A rebuild indexes the PDF again into the same passages")
    func rebuildIsDeterministic() async throws {
        let (store, first) = try await Self.indexed.value
        let before = try store.chunks(of: "Bible.pdf")
        let rebuilt = try await Indexer(root: Self.folder).run(store: store, rebuild: true)
        #expect(rebuilt.added == 1 && rebuilt.unchanged == 0)
        #expect(rebuilt.chunks == first.chunks)
        #expect(try store.chunks(of: "Bible.pdf") == before)
    }

    // MARK: - Retriever

    @Test("The tower of Babel question finds a passage about the tower and Babel first")
    func towerOfBabel() async throws {
        // No verb in the question: whether the tagger drops "geschah" depends on the OS version.
        let hits = try await retrieve("Der Turm zu Babel")
        let first = try #require(hits.first).chunk.text
        #expect(first.contains("Turm"))
        #expect(first.contains("Babel"))
    }

    @Test("Several questions each find their story first", arguments: [
        ("Wie lange regnete es bei der Sintflut auf die Erde?", "Sintflut"),
        ("Wer wurde in der Arche gerettet?", "Arche"),
        ("Was steht in den zehn Geboten über den Sabbat?", "Sabbat"),
        ("Was geschah mit Jona im Bauch des Fisches?", "Jona"),
    ])
    func stories(question: String, word: String) async throws {
        // Keywords are joined with OR, so lower hits may match only one of them.
        let first = try #require(try await retrieve(question, topK: 3).first)
        #expect(first.chunk.text.localizedCaseInsensitiveContains(word))
    }

    @Test("Diacritics are folded: Ägypten and Agypten find the same passages")
    func diacritics() async throws {
        let withUmlaut = try await retrieve("Ägypten", topK: 5).map(\.id)
        let without = try await retrieve("Agypten", topK: 5).map(\.id)
        #expect(withUmlaut.count == 5)
        #expect(withUmlaut == without)
    }

    @Test("Top-k limits the hits, and every hit is a different passage")
    func topK() async throws {
        for k in [1, 6, 15] {
            let hits = try await retrieve("Jerusalem Tempel", topK: k)
            #expect(hits.count == k)
            #expect(Set(hits.map(\.id)).count == k)
        }
    }

    @Test("A keyword the Bible doesn't contain finds nothing")
    func noMatch() async throws {
        #expect(try await retrieve("Quantencomputer Smartphone").isEmpty)
    }
}
