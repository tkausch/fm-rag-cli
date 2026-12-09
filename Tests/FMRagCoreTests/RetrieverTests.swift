import Foundation
import Testing
@testable import FMRagCore

/// Tests for the keywords the retriever sends to the store's full-text search.
@Suite("Retriever keywords")
struct RetrieverKeywordTests {
    @Test("A German question keeps its nouns and drops the verb")
    func germanNouns() {
        let keywords = Retriever.keywords(in: "Was geschah mit dem Turm zu Babel?")
        #expect(keywords.contains("turm"))
        #expect(keywords.contains("babel"))
        #expect(!keywords.contains("geschah"))
    }

    @Test("An English question keeps its nouns, folded to lowercase")
    func englishNouns() {
        let keywords = Retriever.keywords(in: "How long are Backups kept on the NAS server?")
        #expect(keywords.contains("backups"))
        #expect(keywords.contains("server"))
        #expect(!keywords.contains("kept"))
    }

    @Test("Diacritics are folded and duplicates removed")
    func folding() {
        let keywords = Retriever.keywords(in: "Wann öffnet das Büro, und wo ist das Büro?")
        #expect(keywords.contains("buro"))
        #expect(keywords.filter { $0 == "buro" }.count == 1)
    }

    @Test("Stop words and short words never become keywords")
    func stopWords() {
        let keywords = Retriever.keywords(in: "What is the IT plan?")
        #expect(!keywords.contains("what"))
        #expect(!keywords.contains("the"))
        #expect(!keywords.contains("it"))
    }

    @Test("A question without content words gives no keywords")
    func empty() {
        #expect(Retriever.keywords(in: "Was ist das?").isEmpty)
    }
}

/// Tests for a whole retrieval over an in-memory store.
@Suite("Retriever retrieval")
struct RetrieverRetrievalTests {
    let root = URL(filePath: "/Users/me/Docs")

    func store(_ texts: String...) throws -> Store {
        let store = try Store.inMemory(for: root)
        let id = Store.id(for: root)
        try store.replaceFile("a.md", modified: .now, size: 1, chunks: texts.enumerated().map { ordinal, text in
            ("\(id):a.md#\(ordinal)", Store.Chunk(path: "a.md", ordinal: ordinal, text: text))
        })
        return store
    }

    @Test("A question finds the passage with its keywords first, even with a keyword no passage has")
    func findsBestFirst() async throws {
        let retriever = Retriever(store: try store(
            "Und der Turm war hoch.",
            "Da sprachen sie: Wohlauf, lasst uns einen Turm bauen. Darum heisst ihr Name Babel.",
            "Abraham zog nach Kanaan."
        ))
        let (hits, keywords) = await retriever.retrieve("Was geschah mit dem Turm zu Babel und Ninive?", topK: 2)
        #expect(keywords.contains("babel"))
        #expect(hits.map(\.chunk.ordinal) == [1, 0])
    }

    @Test("No keywords or a top-k of 0 find nothing")
    func nothing() async throws {
        let retriever = Retriever(store: try store("Und der Turm war hoch."))
        #expect(await retriever.retrieve("Was ist das?", topK: 6).hits.isEmpty)
        #expect(await retriever.retrieve("Turm", topK: 0).hits.isEmpty)
    }
}
