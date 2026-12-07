import Foundation

/// Keeps a folder's Core Spotlight index and its ``Store`` in step with the files on disk.
///
/// ## Overview
///
/// `Indexer` is the "indexing" half of the RAG pipeline. One call to
/// ``run(store:rebuild:)`` brings the index up to date and saves the store:
///
/// 1. **Enumerate.** Collect every file under ``root`` that ``TextExtractor`` can read,
///    skipping hidden files, package contents (`.app`, `.pages`, …) and the build and
///    dependency folders in `skippedDirectories`. Files are sorted by relative path, so
///    runs are deterministic.
/// 2. **Remove.** For each file in the store that no longer exists, delete its passages
///    from Spotlight and from the store.
/// 3. **Compare.** For each file on disk, compare its modification date and size with the
///    store's record. If both match, the file is left alone.
/// 4. **Re-index.** Otherwise extract the text, delete the file's old passages (if any),
///    split the text with ``Chunker``, write the new passages to ``spotlight`` and record
///    them in the store. Files with no extractable text are counted as skipped.
/// 5. **Save.** Write the store to disk, only after all Spotlight calls succeeded.
///
/// With `rebuild: true` the Spotlight index and the store are emptied first, so every file
/// is treated as new.
///
/// ## Identifiers
///
/// Each passage is identified as `<domain>:<relative path>#<ordinal>`, for example
/// `3fa1c0de…:docs/setup.md#2`. The same ID is used as the Spotlight `uniqueIdentifier`
/// and as the key in ``Store/chunks``, which is how search results are mapped back to text.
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
/// An unreadable file never stops the run. A failing Spotlight call does: the error is
/// thrown and the store is not saved, so the next run retries the same files.
///
/// ## Example
///
/// ```swift
/// var store = Store.load(for: root)
/// let indexer = Indexer(root: root, spotlight: SpotlightIndex(domain: Store.id(for: root)))
/// let report = try await indexer.run(store: &store, rebuild: false)
/// print("\(report.added) new, \(report.updated) changed, \(report.removed) removed")
/// ```
///
/// - SeeAlso: ``TextExtractor``, ``Chunker``, ``SpotlightIndex``, ``Store``.
struct Indexer {
    let root: URL
    let spotlight: SpotlightIndex
    var verbose = false

    private static let skippedDirectories: Set<String> = [
        "node_modules", ".build", "build", "DerivedData", "Pods", ".git", ".svn", "venv", ".venv", "__pycache__",
    ]

    /// What one ``Indexer/run(store:rebuild:)`` call did, for the summary line printed afterwards.
    ///
    /// - `added`: files indexed for the first time.
    /// - `updated`: files whose date or size changed, so their passages were replaced.
    /// - `removed`: files that disappeared from disk; their passages were deleted.
    /// - `unchanged`: files skipped because date and size matched the store.
    /// - `skipped`: files of a supported type that yielded no text (for example scanned PDFs).
    /// - `chunks`: passages written to Spotlight in this run, not the total in the index.
    struct Report { var added = 0, updated = 0, removed = 0, unchanged = 0, skipped = 0, chunks = 0 }

    /// Brings the index and `store` up to date with the folder and saves the store.
    /// - Parameter rebuild: Empty the index and store first, then index every file again.
    func run(store: inout Store, rebuild: Bool) async throws -> Report {
        var report = Report()
        if rebuild {
            try await spotlight.deleteAll()
            store.files = [:]
            store.chunks = [:]
        }

        let files = enumerateFiles()
        let seen = Set(files.map(\.relative))

        // Files that disappeared since the last run.
        for (path, entry) in store.files where !seen.contains(path) {
            try await forget(entry, in: &store)
            store.files[path] = nil
            report.removed += 1
        }

        let chunker = Chunker()
        for file in files {
            let values = try? file.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            let size = values?.fileSize ?? 0
            let previous = store.files[file.relative]
            if let previous, previous.modified == modified, previous.size == size {
                report.unchanged += 1
                continue
            }

            guard let text = TextExtractor.extract(file.url) else {
                report.skipped += 1
                continue
            }
            if let previous { try await forget(previous, in: &store) }

            let pieces = chunker.chunk(text)
            var batch: [(id: String, chunk: Store.Chunk, fileURL: URL)] = []
            for (i, piece) in pieces.enumerated() {
                let id = "\(spotlight.domain):\(file.relative)#\(i)"
                let chunk = Store.Chunk(path: file.relative, ordinal: i, text: piece)
                store.chunks[id] = chunk
                batch.append((id, chunk, file.url))
            }
            try await spotlight.add(batch)
            store.files[file.relative] = .init(modified: modified, size: size, chunkIDs: batch.map(\.id))
            report.chunks += batch.count
            if previous == nil { report.added += 1 } else { report.updated += 1 }
            if verbose { log("  indexed \(file.relative) (\(batch.count) chunks)") }
        }
        try store.save()
        return report
    }

    /// Deletes a file's passages from Spotlight and from the store's chunks.
    private func forget(_ entry: Store.FileEntry, in store: inout Store) async throws {
        try await spotlight.delete(ids: entry.chunkIDs)
        entry.chunkIDs.forEach { store.chunks[$0] = nil }
    }

    /// Every supported, non-hidden file under `root`, skipping packages and `skippedDirectories`,
    /// sorted by relative path so runs are deterministic.
    private func enumerateFiles() -> [(url: URL, relative: String)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        let rootPath = root.standardizedFileURL.path
        var result: [(URL, String)] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if Self.skippedDirectories.contains(url.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true, TextExtractor.canExtract(url) else { continue }
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
            result.append((url, relative))
        }
        return result.sorted { $0.1 < $1.1 }
    }
}
