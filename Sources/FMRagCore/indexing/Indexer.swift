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
///    extractable text are counted as skipped and not recorded, so the next run tries them
///    again. If such a file was indexed before (say, a text PDF replaced by a scan), its old
///    passages are removed, so they can't be cited any more.
///
/// With `rebuild: true` the store is emptied first, so every file is treated as new.
///
/// ## Identifiers
///
/// A passage is identified by its file's relative path and its position in the file
/// (`ordinal`, from 0); the store assigns its numeric row ID.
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
    ///   A skipped file that was indexed before loses its old passages.
    /// - `chunks`: passages written in this run, not the total in the store.
    public struct Report: Sendable {
        public var added = 0, updated = 0, removed = 0, unchanged = 0, skipped = 0, chunks = 0
    }

    /// Brings `store` up to date with the folder.
    ///
    /// `async` so front ends run it off the main actor; the work itself is synchronous.
    ///
    /// - Parameters:
    ///   - store: The folder's store, opened with ``Store/init(for:in:)``.
    ///   - rebuild: Empty the store first, then index every file again.
    /// - Returns: What changed, for the summary the front end shows.
    /// - Throws: ``SQLiteDatabase/Error`` when the store can't be read or written. Files
    ///   committed before the error stay indexed.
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
                // An indexed file that lost its text must not keep its old passages.
                if previous != nil { try store.removeFile(file.relative) }
                report.skipped += 1
                continue
            }

            let chunks = chunker.chunk(text)
            try store.replaceFile(file.relative, modified: modified, size: size, passages: chunks)
            report.chunks += chunks.count
            if previous == nil { report.added += 1 } else { report.updated += 1 }
            if verbose { log("  indexed \(file.relative) (\(chunks.count) chunks)") }
        }
        return report
    }

    // MARK: - Removing every index

    /// Removes the index of every folder fm-rag has indexed by deleting its store.
    ///
    /// Every `<id>.sqlite` file in `directory` is deleted with its `-wal` and `-shm` files
    /// (``Store/storeIDs(in:)``); the databases aren't opened. No ``Store`` should be open
    /// while this runs.
    ///
    /// Spotlight items written by versions of fm-rag that used Core Spotlight are not
    /// removed here.
    ///
    /// - Parameter directory: The directory that holds the stores; defaults to
    ///   ``Store/defaultDirectory``.
    /// - Returns: The IDs of the stores that were removed, sorted.
    /// - Throws: A file system error; stores removed before it stay removed.
    @discardableResult
    public static func removeAllIndexes(in directory: URL = Store.defaultDirectory) async throws -> [String] {
        let ids = try Store.storeIDs(in: directory)
        for id in ids {
            try Store.deleteDatabase(id: id, in: directory)
        }
        return ids
    }
}
