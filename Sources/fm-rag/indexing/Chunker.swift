import Foundation
import NaturalLanguage

/// Splits a document's text into overlapping passages ("chunks") that are small enough
/// for several of them to fit into the language model's context window at once.
///
/// ## Overview
///
/// Retrieval works on passages, not whole files: a question about backup retention should
/// surface the paragraph that states it, not a 40-page operations manual. `Chunker` produces
/// those passages, aiming for coherent pieces of text of roughly ``targetSize`` characters.
///
/// Every boundary comes from `NLTokenizer`, so a passage starts and ends on a paragraph,
/// sentence or word, in any language the tokenizer supports, including languages written
/// without spaces such as Japanese. The tokenizers are set to the text's dominant language
/// (`NLLanguageRecognizer`) so that they know its abbreviations: "Dr." and "e.g." in English,
/// "z. B." in German.
///
/// ## Algorithm
///
/// ``chunk(_:)`` works on ranges of the original text and only copies strings at the end.
///
/// 1. **Split into units** (`split`). The text is cut into contiguous units of at most
///    ``targetSize`` characters, going down the tokenizer levels only as far as needed:
///    - `.paragraph` first. `NLTokenizer` ends a paragraph at every line break, so each
///      line of a Markdown list or table is its own paragraph.
///    - `.sentence` for a paragraph that is still too long.
///    - `.word` for a sentence that is still too long (text without punctuation).
///    - A hard cut every ``targetSize`` characters for a single "word" that is still too
///      long, such as a base64 blob.
///
///    Each unit runs from the start of its token to the start of the next one, so the
///    units cover the text without gaps and keep punctuation, spaces and line breaks.
/// 2. **Pack units into passages** (`pack`). Units are appended to the current passage
///    while it stays within ``targetSize``. When the next unit doesn't fit, the passage is
///    closed and a new one is started.
/// 3. **Overlap** (`overlapStart`). The new passage doesn't start with the unit that didn't
///    fit but earlier, at the first sentence that begins within the last ``overlap``
///    characters of the closed passage, or, if no sentence starts there, at the first word
///    there. A fact that straddles a boundary therefore appears whole in at least one passage.
///    With an ``overlap`` of 0, passages don't share any text.
///
/// Finally each passage is trimmed of surrounding whitespace, and empty ones are dropped.
///
/// ## Guarantees
///
/// These properties are checked by `ChunkerTests`:
/// - Each passage is a verbatim slice of the input (apart from trimming), in document order.
/// - Each passage has at most ``targetSize`` + ``overlap`` characters: the overlap plus one
///   unit. The target is a guide, not a hard cap.
/// - Passages always move forward: none contains its neighbour.
/// - Text of at most ``targetSize`` characters is one passage; whitespace-only text is none.
/// - The same input always gives the same passages.
///
/// ## Sizing
///
/// The defaults (1,000 characters, 150 overlap) are about 250–350 tokens per passage, so
/// 6–10 passages fit into the on-device model's context next to the instructions and the
/// answer. Smaller passages are more precise but lose surrounding context; larger ones crowd
/// out other sources. Changing either value only affects files indexed afterwards; run the
/// tool with `--rebuild` to re-split existing documents.
///
/// ## Limitations
///
/// The sentence tokenizer doesn't know every abbreviation: German "bzw." or "Ziff." can
/// still end a sentence early. That only moves a boundary; no text is lost, and the overlap
/// usually keeps both halves together in one passage.
///
/// ## Example
///
/// ```swift
/// let passages = Chunker().chunk(try String(contentsOf: url, encoding: .utf8))
/// // ["# Vacation policy\n\nEmployees get 25 days…", "Unused days can be carried over…"]
///
/// let small = Chunker(targetSize: 300, overlap: 0)   // shorter, non-overlapping passages
/// ```
///
/// - Note: `Chunker` is a value type with no shared state and is safe to use from any thread.
///   The tokenizers are created per call to ``chunk(_:)``.
/// - SeeAlso: ``Indexer``, which calls it once per file, and ``Extractor``, which
///   supplies the text.
struct Chunker {
    /// The size a passage aims for, in characters (`Character`, not bytes or tokens).
    var targetSize = 1000

    /// How many characters at the end of a passage may be repeated at the start of the next.
    /// The actual overlap is shorter, because it starts on a sentence or word.
    var overlap = 150

    /// Splits `text` into overlapping passages.
    ///
    /// - Parameter text: The plain text of one document, as ``Extractor`` returns it.
    /// - Returns: The passages in document order, trimmed and non-empty. Empty when `text`
    ///   contains only whitespace.
    func chunk(_ text: String) -> [String] {
        let document = TokenizedText(text)
        let units = split(document.whole, of: document, by: [.paragraph, .sentence, .word])
        return pack(units, of: document)
            .map { text[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Step 1: units

    /// Splits `range` into contiguous units of at most ``targetSize`` characters.
    ///
    /// Recursive: a range that fits is returned as is; otherwise it is cut at the first level
    /// in `levels` and each piece is split again with the remaining levels. When no level is
    /// left, the range is cut hard.
    private func split(
        _ range: TextRange, of document: TokenizedText, by levels: ArraySlice<NLTokenUnit>
    ) -> [TextRange] {
        guard document.length(of: range) > targetSize else { return [range] }
        guard let level = levels.first else { return document.hardCut(range, every: targetSize) }
        return document.pieces(of: range, at: level).flatMap {
            split($0, of: document, by: levels.dropFirst())
        }
    }

    // MARK: - Step 2: packing

    /// Joins consecutive units into passages.
    ///
    /// A passage grows while it stays within ``targetSize``. When the next unit doesn't fit,
    /// the passage is closed and the next one starts at ``overlapStart(of:in:)`` (or at the
    /// unit itself if there is no overlap), so it can reach ``targetSize`` + ``overlap``.
    private func pack(_ units: [TextRange], of document: TokenizedText) -> [TextRange] {
        var passages: [TextRange] = []
        var passage: TextRange?
        for unit in units {
            guard let current = passage else {
                passage = unit
                continue
            }
            if document.length(of: current.lowerBound..<unit.upperBound) <= targetSize {
                passage = current.lowerBound..<unit.upperBound
            } else {
                passages.append(current)
                let start = overlapStart(of: current, in: document) ?? unit.lowerBound
                passage = start..<unit.upperBound
            }
        }
        if let passage { passages.append(passage) }
        return passages
    }

    // MARK: - Step 3: overlap

    /// Where the passage after `passage` starts: the first sentence, else the first word,
    /// that begins within its last ``overlap`` characters.
    ///
    /// - Returns: `nil` when no sentence or word starts there (``overlap`` is 0, or a single
    ///   unit fills the whole tail); the next passage then starts without overlap.
    private func overlapStart(of passage: TextRange, in document: TokenizedText) -> String.Index? {
        let tail = document.suffix(of: passage, length: overlap)
        return document.firstTokenStart(at: .sentence, in: passage, notBefore: tail)
            ?? document.firstTokenStart(at: .word, in: passage, notBefore: tail)
    }
}

/// A range of characters in the text being chunked.
private typealias TextRange = Range<String.Index>

/// A text with one `NLTokenizer` per unit (paragraph, sentence, word), all set to the text's
/// dominant language so they recognise its abbreviations (German "z. B." is otherwise split
/// into two sentences).
///
/// It answers the questions ``Chunker`` asks about ranges of the text (how long, where
/// tokens start) so that the chunking steps don't deal with tokenizers or string indices.
private struct TokenizedText {
    let text: String
    private let tokenizers: [NLTokenUnit: NLTokenizer]

    init(_ text: String) {
        self.text = text
        let language = NLLanguageRecognizer.dominantLanguage(for: text)
        var tokenizers: [NLTokenUnit: NLTokenizer] = [:]
        for unit in [NLTokenUnit.paragraph, .sentence, .word] {
            let tokenizer = NLTokenizer(unit: unit)
            tokenizer.string = text
            if let language { tokenizer.setLanguage(language) }
            tokenizers[unit] = tokenizer
        }
        self.tokenizers = tokenizers
    }

    /// The range of the whole text.
    var whole: TextRange { text.startIndex..<text.endIndex }

    /// The number of characters in `range`.
    func length(of range: TextRange) -> Int { text[range].count }

    /// The start of the last `length` characters of `range` (or of all of it, if shorter).
    func suffix(of range: TextRange, length: Int) -> String.Index {
        text.index(range.upperBound, offsetBy: -length, limitedBy: range.lowerBound) ?? range.lowerBound
    }

    /// Cuts `range` at every token start of `unit`, so the pieces cover it without gaps.
    func pieces(of range: TextRange, at unit: NLTokenUnit) -> [TextRange] {
        var cuts = [range.lowerBound]
        tokenizers[unit]!.enumerateTokens(in: range) { token, _ in
            if token.lowerBound > cuts.last! { cuts.append(token.lowerBound) }
            return true
        }
        cuts.append(range.upperBound)
        return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
    }

    /// Cuts `range` every `size` characters, for text no tokenizer can split.
    func hardCut(_ range: TextRange, every size: Int) -> [TextRange] {
        var pieces: [TextRange] = []
        var start = range.lowerBound
        while start < range.upperBound {
            let end = text.index(start, offsetBy: size, limitedBy: range.upperBound) ?? range.upperBound
            pieces.append(start..<end)
            start = end
        }
        return pieces
    }

    /// The first token of `unit` inside `range` that starts at or after `earliest`, not
    /// counting one at the very start of `range` (that would repeat the whole range).
    func firstTokenStart(at unit: NLTokenUnit, in range: TextRange, notBefore earliest: String.Index) -> String.Index? {
        var found: String.Index?
        tokenizers[unit]!.enumerateTokens(in: range) { token, _ in
            guard token.lowerBound > range.lowerBound, token.lowerBound >= earliest else { return true }
            found = token.lowerBound
            return false
        }
        return found
    }
}
