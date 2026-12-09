import Foundation
import NaturalLanguage

/// Finds the passages most relevant to a question in the folder's ``Store``.
///
/// ## Overview
///
/// `Retriever` is the "retrieval" step between indexing and answering. For each question,
/// ``retrieve(_:topK:)`` takes the question's ``keywords(in:)`` and runs one full-text
/// search over the store (``Store/search(_:limit:)``: SQLite FTS5, ranked by BM25). The
/// keywords are joined with `OR`, so a word no passage contains doesn't hide the others,
/// and BM25 ranks passages with more and rarer keywords first. ``Answerer`` fills the
/// prompt in that order, so the best passages are the first to reach the model.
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
/// // hits:     [Hit(id: "…:ops/backups.md#0", …), …]   best first
/// ```
///
/// - Note: A store error is treated like finding nothing.
/// - SeeAlso: ``Answerer``, which turns the hits into an answer.
public struct Retriever: Sendable {
    /// The folder's store, which holds and searches the passages.
    public let store: Store

    /// Creates a retriever over a folder's store, after indexing.
    public init(store: Store) {
        self.store = store
    }

    /// One retrieved passage: its passage ID and the passage itself.
    public struct Hit: Sendable { public let id: String; public let chunk: Store.Chunk }

    /// Most keywords sent to one search; the rest of a long question adds noise, not recall.
    static let maxKeywords = 8

    /// Returns up to `topK` passages, best first, plus the keywords used.
    ///
    /// Searches the store for the first ``maxKeywords`` keywords. The function is `async`
    /// so front ends call it off the main actor; the search itself is synchronous SQLite.
    public func retrieve(_ question: String, topK: Int) async -> (hits: [Hit], keywords: [String]) {
        let keywords = Array(Self.keywords(in: question).prefix(Self.maxKeywords))
        let found = (try? store.search(keywords, limit: topK)) ?? []
        return (found.map { Hit(id: $0.id, chunk: $0.chunk) }, keywords)
    }

    // MARK: - Text processing

    /// Keywords for the full-text search: the question's nouns and names as typed,
    /// with case and diacritics folded and stop words removed. Falls back to all content
    /// words when `NLTagger` finds no noun.
    ///
    /// Verbs are left out: they rarely appear in the answering passage in the same form, and
    /// a rare verb would get a high BM25 weight and pull in unrelated passages ("Was geschah
    /// mit dem Turm zu Babel?" → `turm`, `babel`, not `geschah`).
    static func keywords(in question: String) -> [String] {
        var nouns: [String] = [], words: [String] = []
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = question
        tagger.enumerateTags(in: question.startIndex..<question.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            let w = question[range].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            guard w.count >= 3, !stopWords.contains(w), !words.contains(w) else { return true }
            words.append(w)
            if tag == .noun || tag == .personalName || tag == .placeName || tag == .organizationName {
                nouns.append(w)
            }
            return true
        }
        return nouns.isEmpty ? words : nouns
    }

    private static let stopWords: Set<String> = [
        // English
        "the", "and", "for", "are", "but", "not", "you", "all", "any", "can", "had", "her", "was", "one", "our",
        "out", "has", "him", "his", "how", "its", "may", "who", "did", "get", "does", "what", "when", "where",
        "which", "while", "with", "this", "that", "these", "those", "there", "their", "they", "them", "then",
        "than", "from", "have", "into", "about", "would", "could", "should", "will", "your", "been", "were",
        "being", "some", "such", "also", "only", "other", "more", "most", "very", "just", "tell", "explain",
        "describe", "please", "give", "list", "show", "why", "whom", "whose", "do", "be", "is",
        // German
        "der", "die", "das", "und", "ist", "sind", "ein", "eine", "einen", "einem", "einer", "eines", "den",
        "dem", "des", "mit", "von", "zu", "zum", "zur", "auf", "fur", "nicht", "auch", "sich", "wie", "was",
        "wer", "wo", "wann", "warum", "welche", "welcher", "welches", "gibt", "es", "im", "in", "an", "am",
        "aus", "bei", "nach", "uber", "unter", "oder", "aber", "wenn", "dass", "kann", "konnen", "wird",
        "werden", "hat", "haben", "sein", "bitte", "erklare", "beschreibe", "mir", "mich", "ich", "du", "sie",
    ]
}
