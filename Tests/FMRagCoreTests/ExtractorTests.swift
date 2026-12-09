import AppKit
import CoreText
import Foundation
import Testing
@testable import FMRagCore

@Suite("Extractor")
final class ExtractorTests {
    /// A fresh folder per test, removed afterwards.
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "ExtractorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Fixtures

    func file(_ name: String) -> URL { folder.appending(path: name) }

    @discardableResult
    func write(_ text: String, to name: String, encoding: String.Encoding = .utf8) throws -> URL {
        let url = file(name)
        try text.write(to: url, atomically: true, encoding: encoding)
        return url
    }

    @discardableResult
    func write(_ data: Data, to name: String) throws -> URL {
        let url = file(name)
        try data.write(to: url)
        return url
    }

    /// Writes `text` as a document of the given `NSAttributedString` type.
    @discardableResult
    func writeRich(_ text: String, to name: String, as type: NSAttributedString.DocumentType) throws -> URL {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let data = try string.data(
            from: NSRange(location: 0, length: string.length), documentAttributes: [.documentType: type]
        )
        return try write(data, to: name)
    }

    /// Writes a one-page PDF with a text layer for each line of `lines`, or, when `lines` is
    /// empty, a page that only has a drawing (like a scanned PDF).
    @discardableResult
    func writePDF(_ lines: [String], to name: String) throws -> URL {
        let url = file(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        if lines.isEmpty {
            context.setFillColor(NSColor.gray.cgColor)
            context.fill(CGRect(x: 72, y: 72, width: 300, height: 300))
        }
        for (index, line) in lines.enumerated() {
            let attributed = NSAttributedString(string: line, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            context.textPosition = CGPoint(x: 72, y: 700 - CGFloat(index) * 20)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        }
        context.endPDFPage()
        context.closePDF()
        return url
    }

    // MARK: - canExtract

    @Test("Listed extensions are supported", arguments: [
        "pdf", "txt", "md", "markdown", "csv", "json", "yaml", "xml", "log",
        "rtf", "doc", "docx", "odt", "html", "htm", "webarchive",
    ])
    func supportedExtensions(_ ext: String) {
        #expect(Extractor.canExtract(URL(filePath: "/docs/file.\(ext)")))
    }

    @Test("Extensions are matched case-insensitively", arguments: ["README.MD", "Report.PDF", "Notes.Txt", "Letter.DOCX"])
    func caseInsensitive(_ name: String) {
        #expect(Extractor.canExtract(URL(filePath: "/docs/\(name)")))
    }

    @Test("Unlisted extensions are supported when their UTType is text", arguments: ["patch", "vcf"])
    func utTypeText(_ ext: String) {
        #expect(Extractor.canExtract(URL(filePath: "/docs/file.\(ext)")))
    }

    @Test("Binary, package and unknown files are not supported", arguments: [
        "photo.png", "photo.jpg", "song.mp3", "archive.zip", "Settings.plist", "Report.pages",
        "Makefile", "data.unknownext",
    ])
    func unsupported(_ name: String) {
        #expect(!Extractor.canExtract(URL(filePath: "/docs/\(name)")))
    }

    @Test("Source code and style sheets are not supported", arguments: [
        "swift", "py", "js", "ts", "tsx", "java", "kt", "c", "h", "cpp", "go", "rs", "rb", "php", "sh",
        "zsh", "sql", "css", "scss", "vue", "pl", "lua", "SWIFT",
    ])
    func sourceCodeUnsupported(_ ext: String) {
        #expect(!Extractor.canExtract(URL(filePath: "/docs/file.\(ext)")))
    }

    @Test("canExtract doesn't open the file: a missing file can be supported")
    func canExtractDoesNotOpen() {
        #expect(Extractor.canExtract(file("does-not-exist.md")))
    }

    // MARK: - Plain text

    @Test("UTF-8 text is read as is, including non-ASCII characters")
    func utf8() throws {
        let text = "# Ferien\n\nMitarbeitende erhalten 25 Tage. Grüsse, Zoë — 日本語 ✓"
        #expect(Extractor.extract(try write(text, to: "notes.md")) == text)
    }

    @Test("UTF-16 text is detected and decoded")
    func utf16() throws {
        let text = "Backups are kept for 30 days. Größe: 5 GB."
        #expect(Extractor.extract(try write(text, to: "utf16.txt", encoding: .utf16)) == text)
    }

    @Test("Text that isn't valid UTF-8 falls back to ISO Latin-1")
    func latin1Fallback() throws {
        let url = try write(Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x6E, 0x61, 0xEF, 0x76, 0x65]), to: "legacy.txt")
        #expect(Extractor.extract(url) == "Café naïve")
    }

    @Test("Leading and trailing whitespace is trimmed, inner line breaks are kept")
    func trimming() throws {
        let url = try write("\n\n   First line.\n\nSecond line.  \n\t\n", to: "padded.txt")
        #expect(Extractor.extract(url) == "First line.\n\nSecond line.")
    }

    @Test("Empty or whitespace-only files give nil", arguments: ["", "   ", "\n\n\t\n"])
    func emptyText(_ content: String) throws {
        #expect(Extractor.extract(try write(content, to: "empty.txt")) == nil)
    }

    @Test("A missing file gives nil", arguments: ["missing.txt", "missing.pdf", "missing.docx"])
    func missingFile(_ name: String) {
        #expect(Extractor.extract(file(name)) == nil)
    }

    // MARK: - Rich text

    @Test("Word, OpenDocument and RTF documents give their text", arguments: [
        ("letter.docx", NSAttributedString.DocumentType.officeOpenXML),
        ("letter.doc", .docFormat),
        ("letter.odt", .openDocument),
        ("letter.rtf", .rtf),
    ])
    func richDocuments(_ name: String, _ type: NSAttributedString.DocumentType) throws {
        let url = try writeRich("Backups are kept for 30 days.\nRestores take one hour.", to: name, as: type)
        #expect(Extractor.extract(url) == "Backups are kept for 30 days.\nRestores take one hour.")
    }

    @Test("HTML gives the rendered text without tags", arguments: ["page.html", "page.htm"])
    func html(_ name: String) throws {
        let html = "<html><head><title>T</title></head><body><h1>Backups</h1><p>Kept for <b>30</b> days.</p></body></html>"
        let text = try #require(Extractor.extract(try write(html, to: name)))
        #expect(text.contains("Backups"))
        #expect(text.contains("Kept for 30 days."))
        #expect(!text.contains("<"))
    }

    @Test("A rich-text file that isn't really one is read as plain text", arguments: ["fake.docx", "fake.odt"])
    func mislabelledRichText(_ name: String) throws {
        // NSAttributedString falls back to plain text when the content doesn't match the type.
        #expect(Extractor.extract(try write("plain text, not a zip archive", to: name)) == "plain text, not a zip archive")
    }

    // MARK: - PDF

    @Test("A PDF gives the text of its text layer")
    func pdf() throws {
        let url = try writePDF(["Backups are kept for 30 days.", "Restores take one hour."], to: "ops.pdf")
        let text = try #require(Extractor.extract(url))
        #expect(text.contains("Backups are kept for 30 days."))
        #expect(text.contains("Restores take one hour."))
    }

    @Test("A PDF without a text layer (like a scan) gives nil")
    func imageOnlyPDF() throws {
        #expect(Extractor.extract(try writePDF([], to: "scan.pdf")) == nil)
    }

    @Test("A file named .pdf that isn't a PDF gives nil")
    func corruptPDF() throws {
        #expect(Extractor.extract(try write("plain text, not a PDF", to: "fake.pdf")) == nil)
    }

    // MARK: - Choosing the reader

    @Test("The reader is chosen by extension, not content: Markdown with HTML stays as is")
    func readerByExtension() throws {
        let markdown = "Use <b>bold</b> sparingly."
        #expect(Extractor.extract(try write(markdown, to: "style.md")) == markdown)
    }

    @Test("An uppercase extension uses the same reader")
    func uppercaseExtension() throws {
        let url = try writePDF(["Uppercase extension works."], to: "REPORT.PDF")
        #expect(Extractor.extract(url)?.contains("Uppercase extension works.") == true)
    }
}
