import Foundation

/// Keeps a folder's Core Spotlight index and its ``Store`` in step with the files on disk.
///
/// ## Overview
///
/// `Indexer` is the "indexing" half of the RAG pipeline. One call to
/// ``run(store:rebuild:)`` brings the index and the store up to date:
///
/// 1. **Walk.** ``FileWalker`` lists every file under ``root`` that ``Extractor`` can read,
///    sorted by relative path, so runs are deterministic.
/// 2. **Remove.** For each file in the store that no longer exists, delete its passages
///    from Spotlight and from the store.
/// 3. **Compare.** For each file on disk, compare its modification date and size with the
///    store's record. If both match, the file is left alone.
/// 4. **Re-index.** Otherwise extract the text, delete the file's old passages from
///    Spotlight (if any), split the text with ``Chunker``, write the new passages to
///    ``spotlight`` and then replace the file's record in the store in one transaction.
///    Files with no extractable text are counted as skipped.
///
/// With `rebuild: true` the Spotlight index and the store are emptied first, so every file
/// is treated as new.
///
/// ## Identifiers
///
/// Each passage is identified as `<domain>:<relative path>#<ordinal>`, for example
/// `3fa1c0de…:docs/setup.md#2`. The same ID is used as the Spotlight `uniqueIdentifier`
/// and as the passage's key in the ``Store``, which is how search results are mapped back to text.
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
/// An unreadable file never stops the run. A failing Spotlight or store call does: the error
/// is thrown. Every file is committed to the store on its own, after its Spotlight call
/// succeeded, so the files finished before the error stay indexed and the next run
/// continues with the rest.
///
/// ## Example
///
/// ```swift
/// let store = try Store(for: root)
/// let indexer = Indexer(root: root, spotlight: SpotlightIndex(domain: Store.id(for: root)))
/// let report = try await indexer.run(store: store, rebuild: false)
/// print("\(report.added) new, \(report.updated) changed, \(report.removed) removed")
/// ```
///
/// - SeeAlso: ``FileWalker``, ``Extractor``, ``Chunker``, ``SpotlightIndex``, ``Store``.
struct Indexer {
    /// The folder to index.
    let root: URL
    /// The folder's Spotlight index, written alongside the store.
    let spotlight: SpotlightIndex
    /// Print each indexed file and its passage count on stderr.
    var verbose = false

    /// What one ``Indexer/run(store:rebuild:)`` call did, for the summary line printed afterwards.
    ///
    /// - `added`: files indexed for the first time.
    /// - `updated`: files whose date or size changed, so their passages were replaced.
    /// - `removed`: files that disappeared from disk; their passages were deleted.
    /// - `unchanged`: files skipped because date and size matched the store.
    /// - `skipped`: files of a supported type that yielded no text (for example scanned PDFs).
    /// - `chunks`: passages written to Spotlight in this run, not the total in the index.
    struct Report { var added = 0, updated = 0, removed = 0, unchanged = 0, skipped = 0, chunks = 0 }

    /// Brings the index and `store` up to date with the folder.
    /// - Parameter rebuild: Empty the index and store first, then index every file again.
    func run(store: Store, rebuild: Bool) async throws -> Report {
        var report = Report()
        if rebuild {
            try await spotlight.deleteAll()
            try store.removeAll()
        }

        let files = FileWalker(root: root).files()
        let seen = Set(files.map(\.relative))

        // Files that disappeared since the last run.
        for path in try store.filePaths() where !seen.contains(path) {
            if let entry = try store.fileEntry(for: path) { try await spotlight.delete(ids: entry.chunkIDs) }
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
                report.skipped += 1
                continue
            }
            if let previous { try await spotlight.delete(ids: previous.chunkIDs) }

            let pieces = chunker.chunk(text)
            var batch: [(id: String, chunk: Store.Chunk, fileURL: URL)] = []
            for (i, piece) in pieces.enumerated() {
                let id = "\(spotlight.domain):\(file.relative)#\(i)"
                batch.append((id, Store.Chunk(path: file.relative, ordinal: i, text: piece), file.url))
            }
            try await spotlight.add(batch)
            try store.replaceFile(file.relative, modified: modified, size: size, chunks: batch.map { ($0.id, $0.chunk) })
            report.chunks += batch.count
            if previous == nil { report.added += 1 } else { report.updated += 1 }
            if verbose { log("  indexed \(file.relative) (\(batch.count) chunks)") }
        }
        return report
    }
}
