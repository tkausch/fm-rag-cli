import AppKit
import FMRagCore
import SwiftUI

/// The single window: folder and index status, the question field, the answer and its sources.
///
/// ## Overview
///
/// The view only shows ``AppModel``'s state and calls its methods. After each search, the
/// keywords used and the number of passages found are shown above the answer. With Private Cloud
/// Compute selected, a notice under the question field says that data is sent to Apple;
/// it must stay. A source opens its file in the default app.
struct ContentView: View {
    @State private var model = AppModel()
    @State private var choosingFolder = false
    @State private var confirmingRemoveAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            questionField
            if model.backend == .privateCloud {
                Label("Questions and the retrieved passages are sent to Apple's Private Cloud Compute servers.",
                      systemImage: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let search = model.search {
                        Label("Search keywords: \(search.keywords.isEmpty ? "none" : search.keywords.joined(separator: ", ")) — \(search.passages) passages",
                              systemImage: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if !model.answer.isEmpty {
                        Text(model.answer)
                            .textSelection(.enabled)
                    }
                    if !model.sources.isEmpty {
                        sourceList
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .frame(minWidth: 600, minHeight: 440)
        .toolbar { toolbar }
        .confirmationDialog("Remove the index of every folder?", isPresented: $confirmingRemoveAll) {
            Button("Remove All Indexes", role: .destructive) {
                Task { await model.removeAllIndexes() }
            }
        } message: {
            Text("The stored passages of every indexed folder are deleted. Your documents are not touched; a folder is indexed again when you open it.")
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                Task { await model.open(url) }
            }
        }
    }

    /// The folder path, an indexing spinner and the index status line.
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "folder")
                Text(model.folder?.path ?? "No folder chosen")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if model.isIndexing { ProgressView().controlSize(.small) }
            }
            .font(.headline)
            Text(model.status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The question field with Ask, or Stop while an answer is generated.
    private var questionField: some View {
        HStack {
            TextField("Ask a question about your documents", text: $model.question)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.ask() }
            if model.isAnswering {
                ProgressView().controlSize(.small)
                Button("Stop") { model.stop() }
            } else {
                Button("Ask") { model.ask() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canAsk)
            }
        }
    }

    /// The cited sources, numbered like the citations, each with its passage text.
    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sources").font(.headline)
            ForEach(model.sources, id: \.number) { citation in
                let hit = citation.hit
                Button("[\(citation.number)] \(hit.chunk.path), part \(hit.chunk.ordinal + 1)") {
                    if let folder = model.folder {
                        NSWorkspace.shared.open(folder.appending(path: hit.chunk.path))
                    }
                }
                .buttonStyle(.link)
                .help("Open \(hit.chunk.path)")
                Text(citation.plainText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 16)
                    .padding(.bottom, 4)
            }
        }
    }

    /// Model picker, Rebuild Index, Remove All Indexes and Choose Folder.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem {
            Picker("Model", selection: $model.backend) {
                Text("On-device").tag(Answerer.Backend.onDevice)
                Text("Private Cloud").tag(Answerer.Backend.privateCloud)
            }
            .pickerStyle(.segmented)
            .disabled(model.isAnswering)
            .help("The language model that writes the answers")
        }
        ToolbarItem {
            Button("Rebuild Index", systemImage: "arrow.clockwise") {
                if let folder = model.folder {
                    Task { await model.open(folder, rebuild: true) }
                }
            }
            .disabled(model.folder == nil || model.isIndexing || model.isAnswering)
            .help("Index every file in the folder again")
        }
        ToolbarItem {
            Button("Remove All Indexes", systemImage: "trash") { confirmingRemoveAll = true }
                .disabled(model.isIndexing || model.isAnswering)
                .help("Remove the index of every folder indexed so far")
        }
        ToolbarItem {
            Button("Choose Folder…", systemImage: "folder.badge.plus") { choosingFolder = true }
                .disabled(model.isIndexing || model.isAnswering)
        }
    }
}
