import Testing
@testable import FMRagCore

/// Tests for reading `[n]` citations from an answer and keeping only the cited sources.
@Suite("Citations")
struct CitationTests {
    private func hit(_ n: Int) -> Retriever.Hit {
        Retriever.Hit(id: "root:file\(n).md#0", chunk: Store.Chunk(path: "file\(n).md", ordinal: 0, text: "passage \(n)"))
    }

    @Test("Single, adjacent and repeated citations are found once each, sorted")
    func simple() {
        #expect(Answerer.citationNumbers(in: "Yes [3]. Also [1][2], see [3] again.") == [1, 2, 3])
    }

    @Test("Lists and ranges inside one bracket are read")
    func listsAndRanges() {
        #expect(Answerer.citationNumbers(in: "As stated [1, 4] and [6–8] and [10-11; 13].") == [1, 4, 6, 7, 8, 10, 11, 13])
    }

    @Test("Brackets that hold no numbers are not citations")
    func notCitations() {
        #expect(Answerer.citationNumbers(in: "See [note] and [a1] and array[] here.").isEmpty)
    }

    @Test("Only cited sources are kept, with their prompt numbers")
    func cited() {
        let answer = Answerer.Answer(sources: (1...5).map(hit), text: AsyncThrowingStream { $0.finish() })
        let cited = answer.cited(in: "It is in [2] and [4], not [9].")
        #expect(cited.map(\.number) == [2, 4])
        #expect(cited.map(\.hit.chunk.path) == ["file2.md", "file4.md"])
    }

    @Test("An answer without citations lists no sources")
    func none() {
        let answer = Answerer.Answer(sources: [hit(1)], text: AsyncThrowingStream { $0.finish() })
        #expect(answer.cited(in: "The documents do not cover this.").isEmpty)
    }
}

/// Tests for the plain-text form of a cited passage.
@Suite("Citation plain text")
struct CitationPlainTextTests {
    @Test("Line breaks and whitespace runs become single spaces")
    func collapse() {
        let chunk = Store.Chunk(path: "a.pdf", ordinal: 0, text: "  Unused days can be\ncarried   over\n\nuntil March 31.\n")
        let citation = Answerer.Citation(number: 1, hit: Retriever.Hit(id: "x", chunk: chunk))
        #expect(citation.plainText == "Unused days can be carried over until March 31.")
    }
}
