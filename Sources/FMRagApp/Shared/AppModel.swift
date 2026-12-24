import FMRagCore
import Foundation
import Observation

/// The app's state: the open folder, its index, and the current question and answer.
///
/// ## Overview
///
/// Mirrors what the CLI's `run()` does: ``open(_:rebuild:)`` brings the folder's index up to
/// date with ``Indexer``, and ``ask()`` runs ``Retriever`` and ``Answerer`` for one question.
/// The search keywords are shown as soon as retrieval is done. The answer text is replaced
/// with each streamed snapshot; the sources appear once the
/// answer is complete, and only those it cites, each with its `[n]`.
///
/// The class is on the main actor because SwiftUI reads it. The long work (indexing,
/// retrieval, generation) runs in the core's nonisolated async functions, so the window
/// stays responsive. The last folder is saved by ``LastFolder`` and reopened at launch.
///
/// The Mac app and the iPhone app both use this class. On iOS a folder outside the app may only
/// be read while access to it is held, so the model holds it for as long as the folder is open.
@MainActor
@Observable
final class AppModel {
    /// The folder being asked about, or `nil` before one is chosen.
    private(set) var folder: URL?
    /// One line about the index: progress, the summary, or why it failed.
    private(set) var status = "Choose a folder of documents to begin."
    /// Whether the index is being built or removed; most controls are disabled meanwhile.
    private(set) var isIndexing = false
    /// Whether an answer is being generated; the Ask button becomes Stop.
    private(set) var isAnswering = false
    /// The model that writes the answers.
    var backend: Answerer.Backend = .onDevice
    /// The question field's text; cleared when the question is asked.
    var question = ""
    /// The question the current answer belongs to; `nil` before the first question.
    private(set) var askedQuestion: String?
    /// The number of files and passages in the open folder's index; `nil` until it is ready.
    private(set) var indexSize: (files: Int, passages: Int)?
    /// The answer so far.
    private(set) var answer = ""
    /// The keywords the last question was searched for, and how many passages they found;
    /// `nil` before the first search.
    private(set) var search: (keywords: [String], passages: Int)?
    /// The passages the answer cites, with the numbers it cites them by.
    private(set) var sources: [Answerer.Citation] = []
    /// The last indexing or answering error, shown in the window.
    private(set) var error: String?

    /// The open folder's retriever; `nil` until its index is ready.
    private var retriever: Retriever?
    /// The answer being generated, kept so ``stop()`` can cancel it.
    private var answerTask: Task<Void, Never>?
    /// The URL whose security-scoped access is held for the open folder, exactly as the system
    /// gave it; `nil` when the folder needs none.
    private var accessedURL: URL?

    /// Reopens the folder from the last session, if it still exists.
    init() {
        guard let url = LastFolder.load() else { return }
        Task { await open(url) }
    }

    /// Whether the open folder's index is ready to be asked about.
    var isReady: Bool { retriever != nil }

    /// Whether a question can be asked now: the index is ready, nothing is running, and the
    /// question isn't empty.
    var canAsk: Bool {
        retriever != nil && !isIndexing && !isAnswering
            && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Opens `url` and brings its index up to date; with `rebuild`, indexes every file again.
    ///
    /// Clears the previous answer. Errors, including a folder without readable documents,
    /// go to ``error``; the folder can't be asked about then.
    func open(_ url: URL, rebuild: Bool = false) async {
        guard !isIndexing else { return }
        let folder = url.standardizedFileURL
        retriever = nil
        if !rebuild { holdAccess(to: url) }   // a rebuild is of the folder already open
        self.folder = folder
        if !rebuild { LastFolder.save(url) }
        indexSize = nil
        askedQuestion = nil
        answer = ""
        sources = []
        search = nil
        error = nil
        isIndexing = true
        status = "Indexing \(folder.lastPathComponent) …"
        defer { isIndexing = false }

        do {
            let store = try Store(for: folder)
            let started = Date()
            let report = try await Indexer(root: folder).run(store: store, rebuild: rebuild)
            guard try store.chunkCount > 0 else { throw FMRagError("No readable documents found in \(folder.path).") }
            retriever = Retriever(store: store)
            let size = (files: try store.fileCount, passages: try store.chunkCount)
            indexSize = size
            status = String(format: "%d files, %d passages. Indexed in %.1fs: %d new, %d changed, %d removed, %d unreadable.",
                            size.files, size.passages, Date().timeIntervalSince(started),
                            report.added, report.updated, report.removed, report.skipped)
        } catch {
            self.error = error.localizedDescription
            status = "The index could not be built."
        }
    }

    /// Starts access to the folder at `url` and ends access to the previous one.
    ///
    /// Folders the user picks, or that come from a bookmark, are security-scoped on iOS. For any
    /// other URL starting access fails, which is fine: it is then readable without it, or
    /// opening the store reports the error.
    private func holdAccess(to url: URL) {
        let previous = accessedURL
        accessedURL = url.startAccessingSecurityScopedResource() ? url : nil
        previous?.stopAccessingSecurityScopedResource()
    }

    /// Answers ``question`` with the selected model.
    ///
    /// Checks the model's availability, retrieves ``Answerer/Backend/defaultTopK``
    /// passages and streams the answer into ``answer``. Errors go to ``error``.
    func ask() {
        guard canAsk, let retriever else { return }
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let answerer = Answerer(backend: backend)
        askedQuestion = question
        self.question = ""
        answer = ""
        sources = []
        search = nil
        error = nil
        isAnswering = true

        answerTask = Task {
            defer { isAnswering = false }
            do {
                try answerer.checkAvailability()
                let (hits, keywords) = await retriever.retrieve(question, topK: answerer.backend.defaultTopK)
                search = (keywords, hits.count)
                let result = await answerer.answer(question, hits: hits)
                for try await text in result.text { answer = text }
                if !Task.isCancelled { sources = result.cited(in: answer) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Stops the answer being generated; the text so far stays.
    func stop() {
        answerTask?.cancel()
    }
}
