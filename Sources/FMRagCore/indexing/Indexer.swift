import Foundation

/// Keeps a folder's ``Store`` in step with the files on disk.
///
/// ## Overview
///
/// `Indexer` is the "indexing" half of the RAG pipeline. One call to
/// ``run(store:rebuild:)`` brings the store, and with it its full-text index, up to date:
///
/// 1. **Walk.** ``FileWalker`` lists every file under ``root`` that ``Extractor`` can read,
///    sorted by relative path, so runs are deterministic.
/// 2. **Remove.** For each file in the store that no longer exists, delete it and its
///    passages from the store.
/// 3. **Compare.** For each file on disk, compare its modification date and size with the
///    store's record. If both match, the file is left alone.
/// 4. **Re-index.** Otherwise extract the text, split it with ``Chunker`` and replace the
///    file's record and passages in the store in one transaction. Files with no
///    extractable text are counted as skipped.
///
/// With `rebuild: true` the store is emptied first, so every file is treated as new.
///
/// ## Identifiers
///
/// Each passage is identified as `<folder id>:<relative path>#<ordinal>`, for example
/// `3fa1c0de…:docs/setup.md#2`, where the folder ID is ``Store/id(for:)``.
///
/// ## Change detection
///
/// Date and size are cheap to read and catch almost every edit. A tool that rewrites a
/// file while keeping both identical will go unnoticed; `--rebuild` handles that case.
/// Re-indexing is per file: one edited line replaces all of that file's passages, because
/// passage boundaries can shift anywhere after the edit.
///
/// ## Errors
///
/// An unreadable file never stops the run. A failing store call does: the error is thrown.
/// Every file is committed to the store on its own, so the files finished before the error
/// stay indexed and the next run continues with the rest.
///
/// ## Example
///
/// ```swift
/// let store = try Store(for: root)
/// let report = try await Indexer(root: root).run(store: store, rebuild: false)
/// print("\(report.added) new, \(report.updated) changed, \(report.removed) removed")
/// ```
///
/// - SeeAlso: ``FileWalker``, ``Extractor``, ``Chunker``, ``Store``.
public struct Indexer: Sendable {
    /// The folder to index.
    public let root: URL
    /// Print each indexed file and its passage count on stderr.
    public var verbose = false

    /// Creates an indexer for `root`.
    public init(root: URL, verbose: Bool = false) {
        self.root = root
        self.verbose = verbose
    }

    /// What one ``Indexer/run(store:rebuild:)`` call did, for the summary line printed afterwards.
    ///
    /// - `added`: files indexed for the first time.
    /// - `updated`: files whose date or size changed, so their passages were replaced.
    /// - `removed`: files that disappeared from disk; their passages were deleted.
    /// - `unchanged`: files skipped because date and size matched the store.
    /// - `skipped`: files of a supported type that yielded no text (for example scanned PDFs).
    /// - `chunks`: passages written in this run, not the total in the store.
    public struct Report: Sendable {
        public var added = 0, updated = 0, removed = 0, unchanged = 0, skipped = 0, chunks = 0
    }

    /// Brings `store` up to date with the folder.
    ///
    /// `async` so front ends run it off the main actor; the work itself is synchronous.
    /// - Parameter rebuild: Empty the store first, then index every file again.
    /// - Throws: ``SQLiteDatabase/Error`` when the store can't be written.
    public func run(store: Store, rebuild: Bool) async throws -> Report {
        var report = Report()
        if rebuild { try store.removeAll() }

        let files = FileWalker(root: root).files()
        let seen = Set(files.map(\.relative))

        // Files that disappeared since the last run.
        for path in try store.filePaths() where !seen.contains(path) {
            try store.removeFile(path)
            report.removed += 1
        }

        let folderID = Store.id(for: root)
        let chunker = Chunker()
        for file in files {
            let values = try? file.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            let size = values?.fileSize ?? 0
            let previous = try store.fileEntry(for: file.relative)
            if let previous, previous.modified == modified, previous.size == size {
                report.unchanged += 1
                continue
            }

            guard let text = Extractor.extract(file.url) else {
                report.skipped += 1
                continue
            }

            let chunks = chunker.chunk(text).enumerated().map { i, piece in
                (id: "\(folderID):\(file.relative)#\(i)", chunk: Store.Chunk(path: file.relative, ordinal: i, text: piece))
            }
            try store.replaceFile(file.relative, modified: modified, size: size, chunks: chunks)
            report.chunks += chunks.count
            if previous == nil { report.added += 1 } else { report.updated += 1 }
            if verbose { log("  indexed \(file.relative) (\(chunks.count) chunks)") }
        }
        return report
    }

    // MARK: - Removing every index

    /// Removes every folder fm-rag has indexed by deleting its store.
    ///
    /// The folders are found through their stores in `directory` (``Store/indexedFolders(in:)``).
    /// No ``Store`` for these folders should be open while this runs.
    ///
    /// Spotlight items written by versions of fm-rag that used Core Spotlight are not
    /// removed here.
    ///
    /// - Parameter directory: The directory that holds the stores; defaults to
    ///   ``Store/defaultDirectory``.
    /// - Returns: The folders that were removed, sorted by ID.
    /// - Throws: A file system error; folders removed before it stay removed.
    @discardableResult
    public static func removeAllIndexes(in directory: URL = Store.defaultDirectory) async throws -> [Store.IndexedFolder] {
        let folders = try Store.indexedFolders(in: directory)
        for folder in folders {
            try Store.deleteDatabase(id: folder.id, in: directory)
        }
        return folders
    }
}
