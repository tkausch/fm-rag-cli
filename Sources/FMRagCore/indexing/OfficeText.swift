import Foundation

/// Reads the text of Word (`.docx`) and OpenDocument (`.odt`) files without AppKit.
///
/// ## Overview
///
/// On the Mac, `NSAttributedString` reads these formats. On iOS it doesn't, so ``Extractor``
/// uses this type there. Both formats are ZIP archives with the document's body in one XML
/// file, which ``ZipArchive`` unpacks and `XMLParser` reads.
///
/// The result is the body text with one line per paragraph, like AppKit's. Tables give one
/// line per cell. Headers, footers, footnotes and comments of Word files are in other XML
/// files and are left out. Deleted text that is still tracked as a change is left out too.
///
/// The code is compiled on both platforms so that the tests, which run on the Mac, can compare
/// it with documents written by AppKit.
enum OfficeText {
    /// The text of a `.docx` file, or `nil` if it isn't one.
    static func docx(_ data: Data) -> String? {
        text(in: data, entry: "word/document.xml", with: WordParser())
    }

    /// The text of an `.odt` file, or `nil` if it isn't one.
    static func odt(_ data: Data) -> String? {
        text(in: data, entry: "content.xml", with: OpenDocumentParser())
    }

    private static func text(in data: Data, entry: String, with reader: DocumentParser) -> String? {
        guard let xml = ZipArchive(data).contents(of: entry) else { return nil }
        let parser = XMLParser(data: xml)
        // Element names then come without their prefix, which a document may choose freely.
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        return parser.parse() ? reader.text : nil
    }
}

/// Collects a document's text while its XML is parsed; one subclass per format.
///
/// ## Overview
///
/// It keeps the text and skips everything inside the elements in ``skipped``. Subclasses say
/// what an element adds to the text.
private class DocumentParser: NSObject, XMLParserDelegate {
    /// The text so far.
    fileprivate(set) var text = ""
    /// Elements whose whole content is ignored.
    var skipped: Set<String> { [] }
    /// How many skipped elements the parser is inside of.
    private var skipDepth = 0

    /// Called at the start of an element that isn't skipped.
    func start(_ element: String, _ attributes: [String: String]) {}
    /// Called at the end of an element that isn't skipped.
    func end(_ element: String) {}
    /// Called for text outside skipped elements; may get one piece of text in several parts.
    func characters(_ string: String) {}

    final func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                      qualifiedName: String?, attributes: [String: String]) {
        if skipDepth > 0 || skipped.contains(element) {
            skipDepth += 1
        } else {
            start(element, attributes)
        }
    }

    final func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?,
                      qualifiedName: String?) {
        if skipDepth > 0 {
            skipDepth -= 1
        } else {
            end(element)
        }
    }

    final func parser(_ parser: XMLParser, foundCharacters string: String) {
        if skipDepth == 0 { characters(string) }
    }
}

/// Reads `word/document.xml`: text is in `t` elements, paragraphs are `p`.
private final class WordParser: DocumentParser {
    /// Paragraph properties hold `tab` elements that define tab stops, not tabs. `Fallback`
    /// repeats the text of a drawing for older versions of Word.
    override var skipped: Set<String> { ["pPr", "rPr", "sectPr", "Fallback"] }
    private var textDepth = 0

    override func start(_ element: String, _ attributes: [String: String]) {
        switch element {
        case "t": textDepth += 1
        case "tab": text += "\t"
        case "br", "cr": text += "\n"
        case "noBreakHyphen": text += "-"
        default: break
        }
    }

    override func end(_ element: String) {
        switch element {
        case "t": textDepth -= 1
        case "p": text += "\n"
        default: break
        }
    }

    override func characters(_ string: String) {
        if textDepth > 0 { text += string }
    }
}

/// Reads `content.xml`: text is directly in paragraphs (`p`) and headings (`h`).
private final class OpenDocumentParser: DocumentParser {
    override var skipped: Set<String> { ["tracked-changes", "annotation"] }
    private var paragraphDepth = 0

    override func start(_ element: String, _ attributes: [String: String]) {
        switch element {
        case "p", "h": paragraphDepth += 1
        case "tab": text += "\t"
        case "line-break": text += "\n"
        case "s":   // a run of spaces; the count is left out for one
            let count = attributes.first { $0.key == "c" || $0.key.hasSuffix(":c") }.flatMap { Int($0.value) } ?? 1
            text += String(repeating: " ", count: min(max(count, 1), 100))
        default: break
        }
    }

    override func end(_ element: String) {
        guard element == "p" || element == "h" else { return }
        paragraphDepth -= 1
        text += "\n"
    }

    /// Runs of white space count as one space, and none at the start of a line.
    override func characters(_ string: String) {
        guard paragraphDepth > 0 else { return }
        for character in string {
            if !character.isWhitespace || character == "\u{A0}" {
                text.append(character)
            } else if let last = text.last, !last.isWhitespace {
                text.append(" ")
            }
        }
    }
}
