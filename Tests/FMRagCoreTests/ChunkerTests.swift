import Testing
@testable import FMRagCore

@Suite("Chunker")
struct ChunkerTests {
    let chunker = Chunker()

    // MARK: - Fixtures

    /// Sentence `n` of an English text, about 90 characters, with abbreviations the sentence
    /// tokenizer must not split on.
    static func sentence(_ n: Int) -> String {
        "Sentence number \(n) talks about backups, e.g. retention of 30 days and Dr. Smith's review."
    }

    static func sentences(_ count: Int) -> [String] { (1...count).map(sentence) }

    static func words(_ count: Int) -> [String] { (1...count).map { "word\($0)" } }

    /// The sentence numbers in a passage built from ``sentence(_:)``.
    static func sentenceNumbers(in passage: String) -> [Int] {
        passage.split(separator: "Sentence number ").compactMap { Int($0.prefix { $0.isNumber }) }
    }

    // MARK: - Small inputs

    @Test("Empty or whitespace-only text gives no passages", arguments: ["", " ", "\n\n", "  \n\t\n  "])
    func emptyText(_ text: String) {
        #expect(chunker.chunk(text).isEmpty)
    }

    @Test("Short text is one trimmed passage")
    func shortText() {
        #expect(chunker.chunk("\n\n  Hello world.  \n") == ["Hello world."])
    }

    @Test("Text under the target keeps its line breaks and Markdown")
    func keepsFormatting() {
        let text = "# Title\n\nIntro paragraph.\n- item one\n- item two"
        #expect(chunker.chunk(text) == [text])
    }

    @Test("Text of exactly the target size is one passage")
    func exactlyTargetSize() {
        let text = String(repeating: "a", count: chunker.targetSize)
        #expect(chunker.chunk(text) == [text])
    }

    @Test("The same text always gives the same passages")
    func deterministic() {
        let text = Self.sentences(60).joined(separator: " ")
        #expect(chunker.chunk(text) == chunker.chunk(text))
    }

    // MARK: - Invariants on long text

    @Test("Passages stay within target plus overlap")
    func sizeBound() {
        let chunks = chunker.chunk(Self.sentences(60).joined(separator: " "))
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.count <= chunker.targetSize + chunker.overlap)
        }
    }

    @Test("Passages are verbatim slices of the original text")
    func verbatim() {
        let text = (0..<8).map { _ in Self.sentences(5).joined(separator: " ") }.joined(separator: "\n\n")
        for chunk in chunker.chunk(text) {
            #expect(text.contains(chunk))
        }
    }

    @Test("Every sentence appears whole in at least one passage")
    func coverage() {
        let sentences = Self.sentences(60)
        let chunks = chunker.chunk(sentences.joined(separator: " "))
        for sentence in sentences {
            #expect(chunks.contains { $0.contains(sentence) }, "missing: \(sentence)")
        }
    }

    @Test("Passages keep document order, from the first sentence to the last")
    func order() {
        let chunks = chunker.chunk(Self.sentences(60).joined(separator: " "))
        let numbers = chunks.flatMap(Self.sentenceNumbers)
        #expect(numbers.first == 1)
        #expect(numbers.last == 60)
        #expect(numbers == numbers.sorted())
    }

    @Test("Each passage moves forward: none contains the next one")
    func progress() {
        let chunks = chunker.chunk(Self.sentences(60).joined(separator: " "))
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            #expect(!previous.contains(next))
            #expect(!next.contains(previous))
        }
    }

    // MARK: - Boundaries

    @Test("Long paragraphs are cut at sentence starts, not inside abbreviations")
    func sentenceBoundaries() {
        for chunk in chunker.chunk(Self.sentences(60).joined(separator: " ")) {
            #expect(chunk.hasPrefix("Sentence number "), "starts mid-sentence: \(chunk.prefix(40))")
            #expect(chunk.hasSuffix("review."), "ends mid-sentence: \(chunk.suffix(40))")
        }
    }

    @Test("Short paragraphs are packed together, not one passage each")
    func packsParagraphs() {
        let paragraphs = (1...30).map { "Paragraph \($0) is short." }
        #expect(chunker.chunk(paragraphs.joined(separator: "\n\n")).count == 1)
    }

    @Test("Lines of a long Markdown list are never split")
    func markdownList() {
        let items = (1...60).map { "- Item \($0): restore the nightly backup and verify the checksum" }
        let chunks = chunker.chunk("# Runbook\n\n" + items.joined(separator: "\n"))
        #expect(chunks.count > 1)
        for chunk in chunks {
            for line in chunk.split(separator: "\n") where line.hasPrefix("-") {
                #expect(items.contains(String(line)), "split line: \(line)")
            }
        }
    }

    @Test("A long paragraph between short ones is split, its neighbours stay whole")
    func mixedParagraphs() {
        let intro = "Intro paragraph about the backup policy."
        let outro = "Closing paragraph with the contact address."
        let text = [intro, Self.sentences(30).joined(separator: " "), outro].joined(separator: "\n\n")
        let chunks = chunker.chunk(text)
        #expect(chunks.first?.hasPrefix(intro) == true)
        #expect(chunks.last?.hasSuffix(outro) == true)
    }

    @Test("Windows line endings are handled like Unix ones")
    func windowsLineEndings() {
        let text = Self.sentences(30).joined(separator: "\r\n")
        let chunks = chunker.chunk(text)
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.hasPrefix("Sentence number "))
            #expect(chunk.hasSuffix("review."))
        }
    }

    @Test("Text without sentence punctuation is cut at word boundaries")
    func wordBoundaries() {
        let words = Set(Self.words(400))
        let chunks = chunker.chunk(Self.words(400).joined(separator: " "))
        #expect(chunks.count > 1)
        for chunk in chunks {
            for token in chunk.split(separator: " ") {
                #expect(words.contains(String(token)), "split word: \(token)")
            }
        }
    }

    @Test("A single over-long token is cut hard at the target size")
    func hardCut() {
        let blob = String(repeating: "x", count: 3500)
        let chunks = chunker.chunk(blob)
        #expect(chunks.map(\.count) == [1500, 1500, 500])
        #expect(chunks.joined() == blob)
    }

    // MARK: - Languages

    @Test("German abbreviations such as \"z. B.\" don't end a sentence")
    func german() {
        let sentence = "Die Datensicherung wird z. B. täglich um 02:00 Uhr erstellt und während 30 Tagen aufbewahrt."
        let chunks = chunker.chunk(Array(repeating: sentence, count: 40).joined(separator: " "))
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.hasPrefix("Die Datensicherung"))
            #expect(chunk.hasSuffix("aufbewahrt."))
        }
    }

    @Test("Japanese text without spaces is split on sentences")
    func japanese() {
        let sentence = "バックアップは毎晩作成され、三十日間保存されます。"
        let chunks = Chunker(targetSize: 200, overlap: 30)
            .chunk(Array(repeating: sentence, count: 40).joined())
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.hasPrefix("バックアップ"))
            #expect(chunk.hasSuffix("。"))
        }
    }

    // MARK: - Overlap

    @Test("The next passage starts with the last sentence of the previous one")
    func overlap() {
        let chunks = chunker.chunk(Self.sentences(60).joined(separator: " "))
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let previousNumbers = Self.sentenceNumbers(in: previous)
            let nextNumbers = Self.sentenceNumbers(in: next)
            // Sentences are ~90 characters, so only one fits into the 150-character overlap.
            #expect(nextNumbers.first == previousNumbers.last)
            #expect(nextNumbers.dropFirst().allSatisfy { !previousNumbers.contains($0) })
        }
    }

    @Test("Overlap falls back to words when no sentence starts near the end")
    func overlapFallsBackToWords() {
        let chunks = chunker.chunk(Self.words(400).joined(separator: " "))
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let firstWord = next.split(separator: " ")[0]
            #expect(previous.split(separator: " ").contains(firstWord))
            let shared = previous.split(separator: " ").drop { $0 != firstWord }.joined(separator: " ")
            #expect(shared.count <= chunker.overlap, "overlap too long: \(shared.count)")
        }
    }

    @Test("Overlap of zero gives disjoint passages that rebuild the text")
    func noOverlap() {
        let words = Self.words(400)
        let chunks = Chunker(targetSize: 300, overlap: 0).chunk(words.joined(separator: " "))
        #expect(chunks.count > 1)
        #expect(chunks.joined(separator: " ") == words.joined(separator: " "))
    }

    // MARK: - Parameters

    @Test("Custom target size is honoured", arguments: [200, 500, 2000])
    func customTargetSize(_ targetSize: Int) {
        let chunker = Chunker(targetSize: targetSize, overlap: 50)
        let chunks = chunker.chunk(Self.sentences(80).joined(separator: " "))
        for chunk in chunks {
            #expect(chunk.count <= targetSize + chunker.overlap)
        }
        #expect(chunks.count >= 80 * 90 / (targetSize + chunker.overlap))
    }
}
