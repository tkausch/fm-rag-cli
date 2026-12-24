import Foundation
import PDFKit
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// Reads the plain text out of documents on disk, whatever their format.
///
/// ## Overview
///
/// `Extractor` is a namespace (a case-less `enum`) with two entry points, one for each
/// stage of indexing:
///
/// - ``canExtract(_:)`` decides cheaply, from the file extension alone and without opening
///   the file, whether it is worth reading. ``FileWalker`` uses it to filter the folder
///   listing, so unsupported files never reach the index.
/// - ``extract(_:)`` opens a file and returns its text. ``Indexer`` calls it for each
///   new or changed file and hands the result to ``Chunker``.
///
/// Both only use Apple frameworks (PDFKit, AppKit or UIKit, UniformTypeIdentifiers); nothing is
/// sent anywhere.
///
/// ## Formats
///
/// Formats are matched by lowercased extension, in this order:
///
/// | Kind | Extensions | Reader |
/// |---|---|---|
/// | PDF | `pdf` | `PDFDocument.string` from PDFKit (text layer only, no OCR) |
/// | Rich text | `rtf doc docx odt html htm webarchive` | `NSAttributedString(url:options:documentAttributes:)` |
/// | Plain text, Markdown, data | see `textExtensions` | `String(contentsOf:usedEncoding:)` |
/// | Other text types | any extension whose `UTType` conforms to `.text`, except source code | as plain text |
///
/// Source code is not indexed: fm-rag answers questions about documents, and code passages
/// crowd out the prose that explains the code. An extension is code when it is in
/// `codeExtensions` or its `UTType` conforms to `.sourceCode` (which includes scripts).
/// The explicit list catches languages the system has no code type for, such as TypeScript.
///
/// Rich text keeps only the characters: formatting and images are dropped. HTML is read as
/// rendered text, without tags. A rich-text file whose content doesn't match its extension
/// (a `.docx` that is really plain text) is read as plain text by `NSAttributedString`.
///
/// ### On iOS
///
/// There, `NSAttributedString` reads RTF but no office formats, and reads HTML only on the main
/// thread. ``OfficeText`` therefore reads `docx` and `odt`, and ``HTMLText`` reads `html`, `htm`
/// and `webarchive`. The old binary `doc` format isn't supported on iOS, and a `docx` or `odt`
/// that isn't really one has no text. The wording is the same as on the Mac, but white space can
/// differ slightly.
///
/// Plain text is decoded with encoding detection (UTF-8, UTF-16 and
/// others). If that fails, it is read as ISO Latin-1, which accepts any byte sequence, so
/// legacy files still produce text, at worst with a few wrong accented characters.
///
/// ## Results
///
/// The returned text is trimmed of leading and trailing whitespace. `nil` means the format
/// is supported but the file had no usable text: an image-only (scanned) PDF, an empty or
/// whitespace-only file, or a document the reader could not open.
/// ``Indexer`` counts those as "unreadable" and indexes nothing for them.
///
/// ## Adding a format
///
/// For another plain-text format, add its extension to `textExtensions`. For a format
/// `NSAttributedString` can read, add it to `richExtensions` and check `richText(_:_:)` for iOS. For any other binary format,
/// add a branch to ``extract(_:)`` that returns its text, and the extension to
/// ``canExtract(_:)``. Nothing else needs to change: files that weren't readable before
/// aren't in the store, so the next run indexes them without `--rebuild`.
///
/// ## Example
///
/// ```swift
/// let url = URL(filePath: "Docs/handbook.pdf")
/// if Extractor.canExtract(url), let text = Extractor.extract(url) {
///     let passages = Chunker().chunk(text)
/// }
/// ```
///
/// - Note: Package formats are directories, not files, and ``FileWalker`` skips them. That
///   covers Pages, Numbers and Keynote documents, and also `.rtfd` even though it is in
///   `richExtensions`; export them to PDF or Word to include them.
/// - Note: Extraction is synchronous and reads the whole file into memory. A very large PDF
///   takes a moment; it is only re-read when the file changes.
enum Extractor {
    /// Extensions that are plain text even when the system has no `UTType` for them, or one
    /// that doesn't conform to `.text`.
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "org", "adoc", "tex", "csv", "tsv", "json", "yaml", "yml",
        "toml", "xml", "ini", "cfg", "conf", "log",
    ]
    /// Source code and style sheets, never indexed even when their `UTType` is text.
    private static let codeExtensions: Set<String> = [
        "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "java", "kt", "kts", "scala", "groovy",
        "gradle", "c", "h", "m", "mm", "cpp", "cc", "cxx", "hpp", "hh", "cs", "fs", "go", "rs", "rb",
        "php", "pl", "pm", "lua", "r", "dart", "ex", "exs", "erl", "hs", "clj", "lisp", "el", "zig",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd", "sql", "css", "scss", "sass", "less", "vue",
        "svelte", "ipynb",
    ]
    /// Formats `richText(_:_:)` can read: rich text, Word, OpenDocument and web pages.
    #if canImport(AppKit)
    private static let richExtensions: Set<String> = [
        "rtf", "rtfd", "doc", "docx", "odt", "html", "htm", "webarchive",
    ]
    #else
    private static let richExtensions: Set<String> = [
        "rtf", "docx", "odt", "html", "htm", "webarchive",
    ]
    #endif

    /// Whether `url` has an extension fm-rag can read text from.
    ///
    /// Only looks at the extension; the file isn't opened, so a supported file can still turn
    /// out to have no text (see ``extract(_:)``).
    ///
    /// - Parameter url: A file URL. Only its path extension is used, case-insensitively.
    /// - Returns: `true` for PDF, the rich-text and plain-text extensions listed above, and any
    ///   other extension whose `UTType` conforms to `.text` or `.pdf`. `false` for source code
    ///   (`codeExtensions`, or a `UTType` that conforms to `.sourceCode`).
    static func canExtract(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" || textExtensions.contains(ext) || richExtensions.contains(ext) { return true }
        if codeExtensions.contains(ext) { return false }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .sourceCode) { return false }
            return type.conforms(to: .text) || type.conforms(to: .pdf)
        }
        return false
    }

    /// Reads the text of the file at `url`, choosing the reader by its extension.
    ///
    /// - Parameter url: A file URL that ``canExtract(_:)`` accepted. Any other file is read as
    ///   plain text, so a binary file comes back as garbage rather than `nil`: filter first.
    /// - Returns: The text, trimmed of leading and trailing whitespace, or `nil` when the file
    ///   can't be opened or contains no text.
    static func extract(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        let text: String?
        if ext == "pdf" {
            text = PDFDocument(url: url)?.string
        } else if richExtensions.contains(ext) {
            text = richText(url, ext)
        } else {
            text = readPlainText(url)
        }
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Reads a file with one of `richExtensions`; `ext` is its lowercased extension.
    /// Returns `nil` when it can't be read.
    private static func richText(_ url: URL, _ ext: String) -> String? {
        #if canImport(AppKit)
        return try? NSAttributedString(url: url, options: [:], documentAttributes: nil).string
        #else
        if ext == "rtf" {
            return try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                           documentAttributes: nil).string
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        switch ext {
        case "docx": return OfficeText.docx(data)
        case "odt": return OfficeText.odt(data)
        case "webarchive": return HTMLText.webarchive(data)
        default: return HTMLText.text(from: data)
        }
        #endif
    }

    /// Reads a text file, detecting its encoding, with ISO Latin-1 as the fallback.
    /// Returns `nil` only when the file can't be read at all.
    private static func readPlainText(_ url: URL) -> String? {
        var encoding = String.Encoding.utf8
        if let s = try? String(contentsOf: url, usedEncoding: &encoding) { return s }
        if let s = try? String(contentsOf: url, encoding: .isoLatin1) { return s }
        return nil
    }
}
