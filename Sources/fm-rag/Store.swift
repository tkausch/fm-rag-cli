import CryptoKit
import Foundation

/// The on-disk record of what has been indexed for one folder.
///
/// ## Overview
///
/// Core Spotlight is good at finding items but not at telling a client what it already
/// holds, and it doesn't reliably return the indexed text. `Store` fills both gaps. It
/// keeps, for one folder:
///
/// - ``files``: every indexed file with the modification date and size it had when indexed,
///   and the IDs of its passages. ``Indexer`` compares these with the disk to find new,
///   changed and deleted files.
/// - ``chunks``: every passage's text, keyed by the same ID used in Spotlight.
///   ``Retriever`` maps search results back to text through this dictionary, and ranks
///   from it directly when Spotlight returns nothing.
///
/// ## Identity and location
///
/// ``id(for:)`` derives a stable 16-character hex ID from the SHA-256 of the folder's
/// standardised absolute path. It names the store file
/// (`~/Library/Application Support/fm-rag/<id>.json`, see ``location(for:)``), the
/// Spotlight index, and the Spotlight domain. Moving or renaming the folder gives it a new
/// ID and therefore a fresh index.
///
/// ## Persistence
///
/// The store is plain JSON written atomically by ``save()``. ``load(for:)`` never fails: a
/// missing file, undecodable JSON, or a store recorded for a different ``root`` all yield an
/// empty store, which makes the next run index everything again. The whole store is held in
/// memory, including all passage text, which is fine for thousands of documents but not
/// for millions.
///
/// ## Example
///
/// ```swift
/// var store = Store.load(for: root)          // empty on first run
/// // … Indexer fills files and chunks …
/// try store.save()
/// let text = store.chunks["3fa1…:docs/setup.md#2"]?.text
/// ```
struct Store: Codable {
    /// What was indexed for one file: the state it was indexed in, and its passages.
    struct FileEntry: Codable {
        /// Modification date and size at the time of indexing; used to detect changes.
        var modified: Date
        var size: Int
        /// Spotlight IDs of this file's passages, `<id>:<path>#<ordinal>`.
        var chunkIDs: [String]
    }
    /// One passage of a file, as stored in Spotlight (`textContent`) and kept here for retrieval.
    struct Chunk: Codable {
        var path: String      // relative to the root directory
        var ordinal: Int      // position of the passage within its file, from 0
        var text: String
    }

    /// Absolute, standardised path of the indexed folder.
    var root: String
    /// Keyed by path relative to `root`.
    var files: [String: FileEntry] = [:]
    /// Keyed by Spotlight unique identifier.
    var chunks: [String: Chunk] = [:]

    /// Stable short ID for a directory; used as Spotlight index name and domain.
    static func id(for root: URL) -> String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// `~/Library/Application Support/fm-rag/<id>.json`
    static func location(for root: URL) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: "fm-rag/\(id(for: root)).json")
    }

    /// Loads the store for `root`, or returns an empty one if none exists, it can't be decoded,
    /// or it belongs to another folder.
    static func load(for root: URL) -> Store {
        let url = location(for: root)
        if let data = try? Data(contentsOf: url),
           let store = try? JSONDecoder().decode(Store.self, from: data),
           store.root == root.standardizedFileURL.path {
            return store
        }
        return Store(root: root.standardizedFileURL.path)
    }

    func save() throws {
        let url = Store.location(for: URL(filePath: root))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
