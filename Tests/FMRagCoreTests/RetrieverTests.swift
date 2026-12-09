import Foundation
import NaturalLanguage
import Testing
@testable import FMRagCore

/// Tests for the keywords the retriever sends to the store's full-text search.
@Suite("Retriever keywords")
struct RetrieverKeywordTests {
    @Test("A German question keeps its nouns and drops the verb")
    func germanNouns() {
        let question = "Was geschah mit dem Turm zu Babel?"
        let keywords = Retriever.keywords(in: question)
        #expect(keywords.contains("turm"))
        #expect(keywords.contains("babel"))
        // The tagger's model ships with the OS: macOS 27.2 tags "geschah" as a verb,
        // macOS 27.0.1 (the CI runner) doesn't. Only a word tagged as a verb must be dropped.
        if tag(of: "geschah", in: question) == .verb {
            #expect(!keywords.contains("geschah"))
        }
    }

    /// The lexical class the system's `NLTagger` gives `word` in `sentence`.
    func tag(of word: String, in sentence: String) -> NLTag? {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = sentence
        let range = sentence.range(of: word)!
        return tagger.tag(at: range.lowerBound, unit: .word, scheme: .lexicalClass).0
    }

    @Test("An English question keeps its nouns, folded to lowercase")
    func englishNouns() {
        let keywords = Retriever.keywords(in: "How long are Backups kept on the NAS server?")
        #expect(keywords.contains("backups"))
        #expect(keywords.contains("server"))
        #expect(!keywords.contains("kept"))
    }

    @Test("Adjectives are kept, general ones are stop words")
    func adjectives() {
        let keywords = Retriever.keywords(in: "Wie hoch ist die maximale Miete für kleine Wohnungen?")
        #expect(keywords.contains("maximale"))
        #expect(keywords.contains("kleine"))
        #expect(keywords.contains("wohnungen"))
        #expect(!Retriever.keywords(in: "Are there many different rules?").contains("many"))
    }

    @Test("Numbers are kept, including decimals; single digits are not")
    func numbers() {
        let keywords = Retriever.keywords(in: "Who approves travel expenses over 500 CHF in version 3.5?")
        #expect(keywords.contains("500"))
        #expect(keywords.contains("3.5"))
        #expect(Retriever.keywords(in: "What changed in 2024?") == ["2024"])
        #expect(!Retriever.keywords(in: "Was gilt nach 5 Jahren?").contains("5"))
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
        try store.replaceFile("a.md", modified: .now, size: 1, passages: texts)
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

    @Test("A number in the question finds the passage that has it, including a decimal")
    func findsNumbers() async throws {
        let retriever = Retriever(store: try store(
            "Version 2.0 brought the new editor.",
            "Version 3.5 removed the old export.",
            "The release notes list every version."
        ))
        let (hits, _) = await retriever.retrieve("What changed in version 3.5?", topK: 1)
        #expect(hits.map(\.chunk.ordinal) == [1])
    }

    @Test("No keywords or a top-k of 0 find nothing")
    func nothing() async throws {
        let retriever = Retriever(store: try store("Und der Turm war hoch."))
        #expect(await retriever.retrieve("Was ist das?", topK: 6).hits.isEmpty)
        #expect(await retriever.retrieve("Turm", topK: 0).hits.isEmpty)
    }
}
