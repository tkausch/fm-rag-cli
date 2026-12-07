import Foundation
import NaturalLanguage

/// Splits a document's text into overlapping passages ("chunks") that are small enough
/// for several of them to fit into the on-device model's context window at once.
///
/// ## Overview
///
/// Retrieval works on passages, not whole files: a question about backup retention should
/// surface the paragraph that states it, not a 40-page operations manual. `Chunker` produces
/// those passages, aiming for coherent pieces of text of roughly ``targetSize`` characters.
///
/// ## Algorithm
///
/// 1. **Paragraphs.** The text is split on blank lines (`"\n\n"`) and each piece is trimmed;
///    empty pieces are dropped.
/// 2. **Sentences.** A paragraph longer than ``targetSize`` is split into sentences with
///    `NLTokenizer(unit: .sentence)`, which handles abbreviations and many languages. A single
///    "sentence" that is still too long (minified code, tables without punctuation) is cut
///    hard every ``targetSize`` characters.
/// 3. **Packing.** Pieces are appended to the current passage, separated by a blank line,
///    until the next piece would push it past ``targetSize``. Then the passage is emitted.
/// 4. **Overlap.** The next passage starts with the last ``overlap`` characters of the
///    previous one, trimmed forward to the first space so it begins on a word. A fact that
///    straddles a boundary therefore appears whole in at least one passage.
///
/// A passage can exceed ``targetSize`` by up to the overlap plus one piece when a single
/// piece is close to the limit; the target is a guide, not a hard cap.
///
/// ## Sizing
///
/// The defaults (1,000 characters, 150 overlap) are about 250–350 tokens per passage, so
/// 6–10 passages fit into the model's context next to the instructions and the answer.
/// Smaller passages are more precise but lose surrounding context; larger ones crowd out
/// other sources. Changing either value only affects files indexed afterwards; run the tool
/// with `--rebuild` to re-split existing documents.
///
/// ## Example
///
/// ```swift
/// let passages = Chunker().chunk(try String(contentsOf: url, encoding: .utf8))
/// // ["# Vacation policy\n\nEmployees get 25 days…", "…carried over until March 31…"]
/// ```
///
/// - Note: `Chunker` is a value type with no shared state and is safe to use from any thread.
/// - SeeAlso: ``Indexer``, which calls it once per file, and ``TextExtractor``, which supplies the text.
struct Chunker {
    var targetSize = 1000
    var overlap = 150

    func chunk(_ text: String) -> [String] {
        // Paragraphs first, then sentences for paragraphs that are too long.
        let paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .flatMap { $0.count > targetSize ? sentences($0) : [$0] }

        var chunks: [String] = []
        var current = ""
        for piece in paragraphs {
            if !current.isEmpty && current.count + piece.count + 2 > targetSize {
                chunks.append(current)
                current = String(current.suffix(overlap))
                if let space = current.firstIndex(of: " ") {
                    current = String(current[current.index(after: space)...])
                }
            }
            current += current.isEmpty ? piece : "\n\n" + piece
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chunks.append(current) }
        return chunks
    }

    private func sentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var result: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            var sentence = String(text[range])
            // A "sentence" longer than a chunk (e.g. minified text) is cut hard.
            while sentence.count > targetSize {
                result.append(String(sentence.prefix(targetSize)))
                sentence = String(sentence.dropFirst(targetSize))
            }
            if !sentence.isEmpty { result.append(sentence) }
            return true
        }
        return result
    }
}
