import Foundation
import NaturalLanguage

/// Finds the passages most relevant to a question: Spotlight narrows the corpus to
/// candidates, and BM25 ranks them.
///
/// ## Overview
///
/// `Retriever` is the "retrieval" step between indexing and answering. For each question,
/// ``retrieve(_:topK:)`` runs three stages:
///
/// 1. **Terms.** ``terms(in:)`` reduces the question to search terms. `NLTagger` tags each
///    word with its lemma, and both the word and the lemma are kept ("backups" → `backups`,
///    `backup`). Terms are folded to lowercase without diacritics; words shorter than three
///    characters and common English and German stop words are dropped.
/// 2. **Candidates.** ``SpotlightIndex/search(terms:limit:)`` returns up to
///    ``spotlightLimit`` passage IDs containing at least one term, and only those passages
///    are read from the ``Store``. IDs the store doesn't know (left over from an interrupted
///    run) are discarded. If nothing remains, which is normal right after indexing while
///    Spotlight catches up, ``Store/chunks(matchingAnyOf:)`` scans the stored passages for
///    the terms instead. ``Source`` records which path was taken.
/// 3. **Ranking.** Candidates are scored with Okapi BM25 (`k1 = 1.2`, `b = 0.75`) and the
///    best `topK` with a positive score are returned.
///
/// ## Scoring details
///
/// - A token counts as an occurrence of a term when it *starts with* the term, mirroring
///   Spotlight's prefix match, so "index" also counts "indexing".
/// - Each passage is scored on its text plus its file path, so naming a file in the
///   question favours that file.
/// - Document frequency (for IDF) is computed over the candidate set; average passage
///   length over the whole store (``Store/averageLength``, one SQL aggregate).
///
/// ## Limitations
///
/// Matching is lexical. A question has to share words with the passage that answers it:
/// "PTO" will not find "annual leave", and a German question will not find English text.
/// The stop-word list covers English and German only; other languages still work, with
/// slightly noisier terms.
///
/// ## Example
///
/// ```swift
/// let retriever = Retriever(spotlight: spotlight, store: store)
/// let (hits, source, terms) = await retriever.retrieve("How long are backups kept?", topK: 6)
/// // terms:  ["long", "backups", "backup", "kept", "keep"]
/// // source: .spotlight
/// // hits:   [Hit(id: "…:ops/backups.md#0", score: 1.12, …), …]
/// ```
///
/// - Note: `Retriever` reads the store on every question; create it after indexing finishes.
///   A store error (a damaged database) is treated like finding nothing.
/// - SeeAlso: ``Answerer``, which turns the hits into an answer.
struct Retriever {
    /// The folder's Spotlight index, searched first.
    let spotlight: SpotlightIndex
    /// The folder's store, which turns Spotlight IDs into passage text.
    let store: Store
    /// Most Spotlight matches to rank; more are ignored.
    var spotlightLimit = 200

    /// One ranked passage: its Spotlight/store ID, the passage itself, and its BM25 score.
    /// Scores are only comparable within one query.
    struct Hit { let id: String; let chunk: Store.Chunk; let score: Double }

    /// Where the candidates of a query came from: the Spotlight index, or every passage in the
    /// local store because Spotlight returned nothing usable. Shown with `--verbose`.
    enum Source: String { case spotlight = "Spotlight", local = "local fallback" }

    /// Returns up to `topK` passages ranked by BM25, plus where the candidates came from
    /// and the search terms used. Falls back to ranking every stored passage when Spotlight
    /// returns nothing usable.
    func retrieve(_ question: String, topK: Int) async -> (hits: [Hit], source: Source, terms: [String]) {
        let terms = Self.terms(in: question)
        guard !terms.isEmpty else { return ([], .local, terms) }

        let ids = (try? await spotlight.search(terms: terms, limit: spotlightLimit)) ?? []
        var candidates = (try? store.chunks(ids: ids)) ?? []
        var source = Source.spotlight
        if candidates.isEmpty {
            // Spotlight indexes asynchronously; right after (re)indexing it may not answer yet.
            candidates = (try? store.chunks(matchingAnyOf: terms)) ?? []
            source = .local
        }

        let hits = rank(candidates, terms: terms)
        return (Array(hits.prefix(topK)), source, terms)
    }

    /// Okapi BM25 with prefix matching, so "index" also matches "indexing".
    private func rank(_ passages: [(id: String, chunk: Store.Chunk)], terms: [String]) -> [Hit] {
        let k1 = 1.2, b = 0.75
        let avgLength = max((try? store.averageLength) ?? 1, 1)

        // Count each term's occurrences once per candidate.
        let candidates = passages.map { id, chunk -> (id: String, chunk: Store.Chunk, tf: [String: Int]) in
            let tokens = Self.tokens(in: chunk.text + " " + chunk.path)
            var tf: [String: Int] = [:]
            for term in terms {
                let count = tokens.count { $0.hasPrefix(term) }
                if count > 0 { tf[term] = count }
            }
            return (id, chunk, tf)
        }
        // Document frequency estimated over the candidate set.
        var df: [String: Int] = [:]
        for candidate in candidates {
            for term in candidate.tf.keys { df[term, default: 0] += 1 }
        }
        let m = Double(max(candidates.count, 1))

        return candidates.compactMap { id, chunk, tf in
            let length = Double(chunk.text.count)
            var score = 0.0
            for term in terms {
                guard let count = tf[term], let docs = df[term] else { continue }
                let f = Double(count), d = Double(docs)
                let idf = log(1 + (m - d + 0.5) / (d + 0.5))
                score += idf * f * (k1 + 1) / (f + k1 * (1 - b + b * length / avgLength))
            }
            return score > 0 ? Hit(id: id, chunk: chunk, score: score) : nil
        }
        .sorted { $0.score > $1.score }
    }

    // MARK: - Text processing

    /// Word tokens with case and diacritics folded, matching how `terms(in:)` folds terms.
    static func tokens(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).map {
            text[$0].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
    }

    /// Search terms: content words of the question, with stop words removed and lemmas added.
    static func terms(in question: String) -> [String] {
        var result: [String] = []
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = question
        tagger.enumerateTags(in: question.startIndex..<question.endIndex, unit: .word, scheme: .lemma,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            for word in [String(question[range]), tag?.rawValue].compactMap({ $0 }) {
                let w = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                if w.count >= 3, !stopWords.contains(w), !result.contains(w) { result.append(w) }
            }
            return true
        }
        return result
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
