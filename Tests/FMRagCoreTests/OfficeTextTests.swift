import AppKit
import Foundation
import Testing
@testable import FMRagCore

/// Tests the readers iOS uses for Word and OpenDocument files, on documents AppKit writes.
@Suite("OfficeText")
struct OfficeTextTests {
    /// `text` as a document of the given `NSAttributedString` type.
    func document(_ text: String, as type: NSAttributedString.DocumentType) throws -> Data {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        return try string.data(
            from: NSRange(location: 0, length: string.length), documentAttributes: [.documentType: type]
        )
    }

    /// The two bytes of `value`, least significant first, as ZIP stores numbers.
    func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
    func le32(_ value: Int) -> [UInt8] { le16(value & 0xFFFF) + le16(value >> 16) }

    /// A ZIP archive with one uncompressed entry.
    func archive(_ name: String, _ content: String) -> Data {
        let name = Array(name.utf8), content = Array(content.utf8)
        let sizes = le32(0) + le32(content.count) + le32(content.count) + le16(name.count) + le16(0)
        let local = le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le32(0) + sizes + name + content
        let central = le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le32(0) + sizes
            + le16(0) + le16(0) + le16(0) + le32(0) + le32(0) + name
        let end = le32(0x0605_4B50) + le16(0) + le16(0) + le16(1) + le16(1)
            + le32(central.count) + le32(local.count) + le16(0)
        return Data(local + central + end)
    }

    func word(_ body: String) -> Data {
        archive("word/document.xml", """
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
            <w:body>\(body)</w:body></w:document>
            """)
    }

    func openDocument(_ body: String) -> Data {
        archive("content.xml", """
            <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" \
            xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">\
            <office:body><office:text>\(body)</office:text></office:body></office:document-content>
            """)
    }

    func trimmed(_ text: String?) -> String? { text?.trimmingCharacters(in: .whitespacesAndNewlines) }

    @Test("Documents written by AppKit give the text AppKit reads")
    func appKitDocuments() throws {
        let text = "Grüsse & <Ferien>\nBackups are kept for 30 days.\tRestores take one hour. 日本語 ✓"
        #expect(trimmed(OfficeText.docx(try document(text, as: .officeOpenXML))) == text)
        #expect(trimmed(OfficeText.odt(try document(text, as: .openDocument))) == text)
    }

    @Test("A long document is unpacked completely")
    func longDocument() throws {
        let text = (1...5_000).map { "Paragraph number \($0)." }.joined(separator: "\n")
        #expect(trimmed(OfficeText.docx(try document(text, as: .officeOpenXML))) == text)
        #expect(trimmed(OfficeText.odt(try document(text, as: .openDocument))) == text)
    }

    @Test("Word: runs are joined; tab stops, deleted text and drawing fallbacks are left out")
    func wordMarkup() {
        let data = word("""
            <w:p><w:pPr><w:tabs><w:tab w:val="left"/></w:tabs></w:pPr>\
            <w:r><w:t>Back</w:t></w:r><w:r><w:t>ups</w:t><w:tab/><w:t>daily</w:t></w:r>\
            <w:del><w:r><w:delText>never</w:delText></w:r></w:del></w:p>\
            <w:p><w:r><w:t>one</w:t><w:br/><w:t>two</w:t></w:r></w:p>\
            <w:p><w:r><w:Fallback><w:t>again</w:t></w:Fallback></w:r></w:p>
            """)
        #expect(trimmed(OfficeText.docx(data)) == "Backups\tdaily\none\ntwo")
    }

    @Test("OpenDocument: headings, spaces and line breaks are kept, comments are left out")
    func openDocumentMarkup() {
        let data = openDocument("""
            <text:h>Backups</text:h>
              <text:p>kept <text:span>for</text:span><text:s text:c="2"/>30\n   days<text:line-break/>or more\
            <office:annotation><text:p>check this</text:p></office:annotation></text:p>
            """)
        #expect(trimmed(OfficeText.odt(data)) == "Backups\nkept for  30 days\nor more")
    }

    @Test("Files that aren't office documents give nil")
    func notDocuments() throws {
        #expect(OfficeText.docx(Data()) == nil)
        #expect(OfficeText.docx(Data("plain text, not a zip archive".utf8)) == nil)
        #expect(OfficeText.odt(try document("Word", as: .officeOpenXML)) == nil)
        #expect(OfficeText.docx(archive("word/document.xml", "<w:document>")) == nil)
    }

    @Test("A damaged archive gives nil or some text but never crashes")
    func damagedArchive() throws {
        let data = try document("Backups are kept for 30 days.", as: .officeOpenXML)
        for length in stride(from: 0, to: data.count, by: 97) {
            #expect(OfficeText.docx(data.prefix(length)) == nil)
        }
        for index in stride(from: 0, to: data.count, by: 13) {
            var damaged = data
            damaged[index] ^= 0xFF
            _ = OfficeText.docx(damaged)
        }
    }
}
