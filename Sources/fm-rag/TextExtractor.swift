import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Reads the plain text out of documents on disk, whatever their format.
///
/// ## Overview
///
/// `TextExtractor` is a namespace (a case-less `enum`) with two entry points.
/// ``canExtract(_:)`` decides cheaply, from the file extension alone, whether a file is worth
/// opening; ``Indexer`` uses it to filter the folder listing. ``extract(_:)`` opens the file
/// and returns its text, or `nil` when there is none.
///
/// ## Formats
///
/// | Kind | Extensions | Reader |
/// |---|---|---|
/// | PDF | `pdf` | `PDFDocument.string` from PDFKit (text layer only, no OCR) |
/// | Rich text | `rtf rtfd doc docx odt html htm webarchive` | `NSAttributedString(url:options:documentAttributes:)` |
/// | Plain text, Markdown, data, code | see `textExtensions` | `String(contentsOf:usedEncoding:)` |
/// | Other text types | any extension whose `UTType` conforms to `.text` | as plain text |
///
/// Plain text is decoded with encoding detection; if that fails, as ISO Latin-1, which
/// accepts any byte sequence, so legacy files still produce text.
///
/// ## Results
///
/// The returned text is trimmed of leading and trailing whitespace. `nil` means the format
/// is supported but the file had no usable text: an image-only PDF, an empty file, or a
/// document the reader could not open. ``Indexer`` counts those as "unreadable".
///
/// ## Adding a format
///
/// For another plain-text format, add its extension to `textExtensions`. For a binary
/// format, add a branch to ``extract(_:)`` that returns its text, and the extension to
/// ``canExtract(_:)``. Nothing else needs to change; re-run with `--rebuild` to pick up
/// existing files.
///
/// - Note: Package formats (Pages, Numbers, Keynote) are directories and are skipped
///   during enumeration; export them to PDF or Word to include them.
enum TextExtractor {
    /// Extensions that are plain text even when the system has no UTType for them.
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "org", "adoc", "tex", "csv", "tsv", "json", "yaml", "yml",
        "toml", "xml", "ini", "cfg", "conf", "log", "swift", "py", "js", "ts", "tsx", "jsx", "java",
        "kt", "c", "h", "m", "mm", "cpp", "hpp", "cs", "go", "rs", "rb", "php", "sh", "zsh", "sql",
        "css", "scss", "vue", "svelte",
    ]
    /// Formats NSAttributedString can read.
    private static let richExtensions: Set<String> = [
        "rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive",
    ]

    static func canExtract(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" || textExtensions.contains(ext) || richExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return type.conforms(to: .text) || type.conforms(to: .pdf)
        }
        return false
    }

    static func extract(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        let text: String?
        if ext == "pdf" {
            text = PDFDocument(url: url)?.string
        } else if richExtensions.contains(ext) {
            text = try? NSAttributedString(url: url, options: [:], documentAttributes: nil).string
        } else {
            text = readPlainText(url)
        }
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func readPlainText(_ url: URL) -> String? {
        var encoding = String.Encoding.utf8
        if let s = try? String(contentsOf: url, usedEncoding: &encoding) { return s }
        if let s = try? String(contentsOf: url, encoding: .isoLatin1) { return s }
        return nil
    }
}
