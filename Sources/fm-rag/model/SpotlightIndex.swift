import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

/// An async, Swift-friendly wrapper around one folder's Core Spotlight index.
///
/// ## Overview
///
/// Core Spotlight is the system's full-text search engine. fm-rag uses it as the
/// retrieval index: every passage is stored as a `CSSearchableItem`, and questions become
/// `CSSearchQuery` predicates. `SpotlightIndex` hides the callback-based APIs behind four
/// async methods: ``add(_:)``, ``delete(ids:)``, ``deleteAll()`` and ``search(terms:limit:)``.
///
/// ## Isolation between folders
///
/// Each folder has its own named index, `CSSearchableIndex(name: "fm-rag-<domain>")`, where
/// ``domain`` is ``Store/id(for:)`` of the folder. Every item also carries ``domain`` as its
/// `domainIdentifier`, and every query filters on it. Searching one folder can therefore
/// never return another folder's passages, and ``deleteAll()`` only clears this folder.
///
/// ## What is stored per passage
///
/// | Attribute | Value | Purpose |
/// |---|---|---|
/// | `uniqueIdentifier` | `<domain>:<path>#<ordinal>` | Key back into ``Store`` |
/// | `textContent` | passage text | What queries search |
/// | `title` | relative path | Searchable, so file names match too |
/// | `displayName` | `<path> #<n>` | Readable label |
/// | `contentURL` | source file URL | Points at the original document |
///
/// Queries fetch only identifiers; the passage text is read back from ``Store``, because
/// Core Spotlight does not reliably return `textContent` to queries.
///
/// ## Query semantics
///
/// ``search(terms:limit:)`` ORs the terms together and matches each as a word prefix
/// (`*`), ignoring case (`c`) and diacritics (`d`), on word boundaries (`w`). Spotlight
/// returns matches unranked; ranking is ``Retriever``'s job.
///
/// ## Requirements and caveats
///
/// - The calling process needs a bundle identifier. A command-line tool has none, so
///   `Package.swift` links `Support/Info.plist` into the binary.
/// - Indexing is asynchronous inside Spotlight: a query issued right after ``add(_:)``
///   returns may not see the new items yet. ``Retriever`` falls back to the local store then.
/// - Writes are sent in batches of 200 items to keep each request to the indexing daemon small.
///
/// ## Example
///
/// ```swift
/// let index = SpotlightIndex(domain: Store.id(for: root))
/// let ids = try await index.search(terms: ["backup", "retention"], limit: 200)
/// let passages = try store.chunks(ids: ids)
/// ```
struct SpotlightIndex {
    /// The folder's ID (``Store/id(for:)``); names the index and tags every item.
    let domain: String
    private let index: CSSearchableIndex

    /// Opens the named index `fm-rag-<domain>` for one folder.
    init(domain: String) {
        self.domain = domain
        self.index = CSSearchableIndex(name: "fm-rag-\(domain)")
    }

    /// Indexes passages, one `CSSearchableItem` per passage, in batches of 200.
    /// The passage text goes into `textContent` (searched); the relative path into `title`.
    func add(_ chunks: [(id: String, chunk: Store.Chunk, fileURL: URL)]) async throws {
        let items = chunks.map { entry in
            let attrs = CSSearchableItemAttributeSet(contentType: .text)
            attrs.title = entry.chunk.path
            attrs.displayName = "\(entry.chunk.path) #\(entry.chunk.ordinal + 1)"
            attrs.textContent = entry.chunk.text
            attrs.contentURL = entry.fileURL
            return CSSearchableItem(uniqueIdentifier: entry.id, domainIdentifier: domain, attributeSet: attrs)
        }
        // Index in batches to keep each XPC message reasonably small.
        for start in stride(from: 0, to: items.count, by: 200) {
            try await index.indexSearchableItems(Array(items[start..<min(start + 200, items.count)]))
        }
    }

    /// Removes the given passage IDs from the index.
    func delete(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await index.deleteSearchableItems(withIdentifiers: ids)
    }

    /// Removes every item from this folder's index. Used by `--rebuild`.
    func deleteAll() async throws {
        try await index.deleteAllSearchableItems()
    }

    /// Returns IDs of chunks whose title or text matches any of the terms (prefix, case- and diacritic-insensitive).
    ///
    /// Results are in no particular order; `Retriever` ranks them. The query stops once `limit` IDs arrive.
    /// A cancelled query is not an error. Builds a query like:
    /// `domainIdentifier == "<domain>" && (textContent == "term*"cdw || title == "term*"cdw || …)`
    func search(terms: [String], limit: Int) async throws -> [String] {
        guard !terms.isEmpty else { return [] }
        let clauses = terms.flatMap { term -> [String] in
            let t = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return ["textContent == \"\(t)*\"cdw", "title == \"\(t)*\"cdw"]
        }
        let queryString = "domainIdentifier == \"\(domain)\" && (\(clauses.joined(separator: " || ")))"

        let context = CSSearchQueryContext()
        context.fetchAttributes = ["title"]
        let query = CSSearchQuery(queryString: queryString, queryContext: context)

        return try await withCheckedThrowingContinuation { continuation in
            let collector = Collector()
            query.foundItemsHandler = { items in
                collector.append(items.map(\.uniqueIdentifier))
                if collector.count >= limit { query.cancel() }
            }
            query.completionHandler = { error in
                if let error = error as NSError?,
                   !(error.domain == CSSearchQueryErrorDomain && error.code == CSSearchQueryError.cancelled.rawValue) {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: Array(collector.ids.prefix(limit)))
                }
            }
            query.start()
        }
    }

    /// Thread-safe accumulator for IDs delivered by `foundItemsHandler`, which Core Spotlight
    /// may call several times on background queues before `completionHandler` runs.
    /// A lock makes the `@unchecked Sendable` conformance sound.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var _ids: [String] = []
        var ids: [String] { lock.withLock { _ids } }
        var count: Int { lock.withLock { _ids.count } }
        func append(_ new: [String]) { lock.withLock { _ids += new } }
    }
}
