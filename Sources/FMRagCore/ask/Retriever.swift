import Foundation
import NaturalLanguage

/// Finds the passages most relevant to a question in the folder's ``Store``.
///
/// ## Overview
///
/// `Retriever` is the "retrieval" step between indexing and answering. For each question,
/// ``retrieve(_:topK:)`` takes the question's ``keywords(in:)`` and runs one SQLite FTS5
/// search over the store (``Store/search(_:limit:)``). The keywords are joined with `OR`,
/// so a word no passage contains doesn't hide the others, and FTS5's built-in ranking
/// (BM25) puts passages with more and rarer keywords first. The retriever keeps that
/// order, and ``Answerer`` fills the prompt in it, so the best passages are the first to
/// reach the model.
///
/// ## Limitations
///
/// - Matching is lexical: "PTO" will not find "annual leave", and a German question will
///   not find English text. Each keyword also matches words that start with it.
/// - The stop-word list covers English and German only; other languages still work, with
///   slightly noisier keywords.
///
/// ## Example
///
/// ```swift
/// let retriever = Retriever(store: store)
/// let (hits, keywords) = await retriever.retrieve("How long are backups kept?", topK: 6)
/// // keywords: ["backups"]
/// // hits:     [Hit(id: 17, chunk: Chunk(path: "ops/backups.md", ordinal: 0, …)), …]   best first
/// ```
///
/// - Note: A store error is treated like finding nothing: the model then gets no passages
///   and says the documents don't cover the question.
/// - SeeAlso: ``Answerer``, which turns the hits into an answer.
public struct Retriever: Sendable {
    /// The folder's store, which holds and searches the passages.
    public let store: Store

    /// Creates a retriever over a folder's store, after indexing.
    public init(store: Store) {
        self.store = store
    }

    /// One retrieved passage: its row ID in the store and the passage itself.
    ///
    /// The ID is only valid within the folder's store and changes when its file is indexed
    /// again; front ends identify a source by its path and ordinal.
    public struct Hit: Sendable {
        /// The passage's row ID in the store (`chunks.id`).
        public let id: Int
        /// The passage, with its file path and position.
        public let chunk: Store.Chunk
        /// Creates a hit; ``retrieve(_:topK:)`` makes them from search results.
        public init(id: Int, chunk: Store.Chunk) {
            self.id = id
            self.chunk = chunk
        }
    }

    /// Most keywords sent to one search; the rest of a long question adds noise, not recall.
    static let maxKeywords = 8

    /// Returns up to `topK` passages, best first, plus the keywords used.
    ///
    /// Searches the store for the first ``maxKeywords`` keywords. The function is `async`
    /// so front ends call it off the main actor; the search itself is synchronous SQLite.
    ///
    /// - Parameters:
    ///   - question: The question as the user typed it.
    ///   - topK: Most passages to return.
    /// - Returns: The passages in FTS5 rank order, best first, and the keywords searched
    ///   for. No passages when the question has no keywords, nothing matches, or the
    ///   store can't be read.
    public func retrieve(_ question: String, topK: Int) async -> (hits: [Hit], keywords: [String]) {
        let keywords = Array(Self.keywords(in: question).prefix(Self.maxKeywords))
        let found = (try? store.search(keywords, limit: topK)) ?? []
        return (found.map { Hit(id: $0.id, chunk: $0.chunk) }, keywords)
    }

    // MARK: - Text processing

    /// Keywords for the full-text search: the question's nouns, names, adjectives and
    /// numbers as typed, with case and diacritics folded and stop words removed. Falls back
    /// to all content words when `NLTagger` finds none of these.
    ///
    /// Verbs are left out: they rarely appear in the answering passage in the same form, and
    /// a rare verb would weigh heavily in FTS5's ranking and pull in unrelated passages
    /// ("Was geschah mit dem Turm zu Babel?" → `turm`, `babel`, not `geschah`). Adjectives
    /// and numbers stay because they narrow the search ("kleine Wohnungen", "2024",
    /// "version 3.5"); the most general adjectives are stop words. Words shorter than three
    /// characters are dropped, numbers shorter than two: a single digit as a prefix term
    /// matches too much.
    ///
    /// - Returns: The keywords in question order, without duplicates.
    static func keywords(in question: String) -> [String] {
        var keywords: [String] = [], words: [String] = []
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = question
        tagger.enumerateTags(in: question.startIndex..<question.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            let w = question[range].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            // NLTagger tags "2024" as a number but "3.5" as another word; both count as numbers.
            let isNumber = tag == .number || (tag == .otherWord && w.contains(where: \.isNumber))
            guard w.count >= (isNumber ? 2 : 3), !stopWords.contains(w), !words.contains(w) else { return true }
            words.append(w)
            if isNumber || tag.map(Self.keywordClasses.contains) == true {
                keywords.append(w)
            }
            return true
        }
        return keywords.isEmpty ? words : keywords
    }

    /// Lexical classes that become keywords, besides numbers: nouns, names and adjectives.
    private static let keywordClasses: Set<NLTag> = [.noun, .personalName, .placeName, .organizationName, .adjective]

    /// Common English and German words that carry no meaning for the search, folded like
    /// the keywords (no case, no diacritics).
    private static let stopWords: Set<String> = [
        // English
        "the", "and", "for", "are", "but", "not", "you", "all", "any", "can", "had", "her", "was", "one", "our",
        "out", "has", "him", "his", "how", "its", "may", "who", "did", "get", "does", "what", "when", "where",
        "which", "while", "with", "this", "that", "these", "those", "there", "their", "they", "them", "then",
        "than", "from", "have", "into", "about", "would", "could", "should", "will", "your", "been", "were",
        "being", "some", "such", "also", "only", "other", "more", "most", "very", "just", "tell", "explain",
        "describe", "please", "give", "list", "show", "why", "whom", "whose", "do", "be", "is",
        "many", "much", "few", "same", "own", "several", "various", "certain", "possible", "different", "whole",
        // German
        "der", "die", "das", "und", "ist", "sind", "ein", "eine", "einen", "einem", "einer", "eines", "den",
        "dem", "des", "mit", "von", "zu", "zum", "zur", "auf", "fur", "nicht", "auch", "sich", "wie", "was",
        "wer", "wo", "wann", "warum", "welche", "welcher", "welches", "gibt", "es", "im", "in", "an", "am",
        "aus", "bei", "nach", "uber", "unter", "oder", "aber", "wenn", "dass", "kann", "konnen", "wird",
        "werden", "hat", "haben", "sein", "bitte", "erklare", "beschreibe", "mir", "mich", "ich", "du", "sie",
        "viel", "viele", "vielen", "wenig", "wenige", "andere", "anderen", "anderer", "anderes", "gleiche",
        "gleichen", "ganze", "ganzen", "eigene", "eigenen", "bestimmte", "bestimmten", "verschiedene",
        "verschiedenen", "moglich", "mogliche", "moglichen",
    ]
}
