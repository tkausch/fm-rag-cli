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
/// stays responsive. The last folder is saved in `UserDefaults` and reopened at launch.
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
    /// The question field's text.
    var question = ""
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
    /// The `UserDefaults` key for the last opened folder.
    private static let folderKey = "lastFolder"

    /// Reopens the folder from the last session, if it still exists.
    init() {
        guard let path = UserDefaults.standard.string(forKey: Self.folderKey) else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        Task { await open(URL(filePath: path)) }
    }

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
        self.folder = folder
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
        retriever = nil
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
            status = String(format: "%d files, %d passages. Indexed in %.1fs: %d new, %d changed, %d removed, %d unreadable.",
                            try store.fileCount, try store.chunkCount, Date().timeIntervalSince(started),
                            report.added, report.updated, report.removed, report.skipped)
        } catch {
            self.error = error.localizedDescription
            status = "The index could not be built."
        }
    }

    /// Removes the index of every folder indexed so far, including the open one, and closes it.
    ///
    /// The open folder's store is released first, so its database isn't in use while it is
    /// deleted. The folder isn't reopened at the next launch.
    func removeAllIndexes() async {
        guard !isIndexing, !isAnswering else { return }
        folder = nil
        retriever = nil
        answer = ""
        sources = []
        search = nil
        error = nil
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        isIndexing = true
        status = "Removing all indexes …"
        defer { isIndexing = false }

        do {
            let removed = try await Indexer.removeAllIndexes()
            status = removed.isEmpty ? "No indexed folders found. Choose a folder of documents to begin."
                : "Removed the index of \(removed.count) folder(s). Choose a folder of documents to begin."
        } catch {
            self.error = error.localizedDescription
            status = "Not every index could be removed."
        }
    }

    /// Answers ``question`` with the selected model.
    ///
    /// Checks the model's availability, retrieves ``Answerer/Backend/defaultTopK``
    /// passages and streams the answer into ``answer``. Errors go to ``error``.
    func ask() {
        guard canAsk, let retriever else { return }
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let answerer = Answerer(backend: backend)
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
