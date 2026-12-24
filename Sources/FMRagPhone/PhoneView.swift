import FMRagCore
import QuickLook
import SwiftUI
import UIKit

/// The iPhone app's single screen: the answer and its sources, with the question bar below.
///
/// ## Overview
///
/// The iPhone counterpart of the Mac app's `ContentView`, over the same ``AppModel``. The folder's
/// name and index size are the navigation title and subtitle, and the menu in the toolbar holds
/// the model picker, Rebuild Index and Choose Folder. The content area shows one of four
/// states: no folder yet, indexing, ready for a question, or the last question with its answer.
///
/// Citations in the answer are links: tapping `[n]` scrolls to source `n` and highlights it.
/// Tapping a source's file shows the document in Quick Look, inside the app, because that works
/// with the access the app holds to the folder.
///
/// With Private Cloud Compute selected, a notice under the question field says that data is
/// sent to Apple; it must stay.
struct PhoneView: View {
    @State private var model = AppModel()
    @State private var choosingFolder = false
    /// Why the folder picker failed, shown in an alert.
    @State private var pickerError: String?
    /// The source last jumped to from a citation, highlighted briefly.
    @State private var highlightedSource: Int?
    /// The document shown in Quick Look.
    @State private var previewedFile: URL?
    @FocusState private var questionFocused: Bool

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) { questionBar }
                .navigationTitle(model.folder?.lastPathComponent ?? "fm-rag")
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): Task { await model.open(url) }
            case .failure(let error): pickerError = error.localizedDescription
            }
        }
        .alert("The Folder Could Not Be Opened", isPresented: .constant(pickerError != nil)) {
            Button("OK") { pickerError = nil }
        } message: {
            Text(pickerError ?? "")
        }
        .quickLookPreview($previewedFile)
        // iOS suspends the app when the screen locks, which would interrupt a long first run.
        .onChange(of: model.isIndexing, initial: true) { _, indexing in
            UIApplication.shared.isIdleTimerDisabled = indexing
        }
    }

    // MARK: - States

    /// The main area for the current state.
    @ViewBuilder
    private var content: some View {
        if model.folder == nil {
            ContentUnavailableView {
                Label("Choose a Folder", systemImage: "folder.badge.questionmark")
            } description: {
                Text("fm-rag indexes the documents in a folder on your iPhone or in iCloud Drive and answers your questions about them, citing its sources.")
            } actions: {
                Button("Choose Folder…") { choosingFolder = true }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        } else if model.isIndexing {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(model.status)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
        } else if !model.isReady {
            ContentUnavailableView {
                Label("The Index Could Not Be Built", systemImage: "exclamationmark.triangle")
            } description: {
                Text(model.error ?? model.status)
            } actions: {
                Button("Try Again") { rebuild() }
                Button("Choose Another Folder…") { choosingFolder = true }
            }
        } else if model.askedQuestion == nil {
            ContentUnavailableView {
                Label("Ask About \(model.folder?.lastPathComponent ?? "Your Documents")", systemImage: "text.bubble")
            } description: {
                Text(model.status)
            }
        } else {
            conversation
        }
    }

    /// The asked question, the search keywords, the answer and its sources.
    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let question = model.askedQuestion {
                        Text(question)
                            .font(.title3.weight(.semibold))
                            .textSelection(.enabled)
                    }
                    if let search = model.search {
                        KeywordsView(keywords: search.keywords, passages: search.passages)
                    }
                    if let error = model.error {
                        ErrorBanner(message: error)
                    }
                    answerCard
                    if !model.sources.isEmpty {
                        sourceList
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            .environment(\.openURL, OpenURLAction { url in
                guard let number = CitationLink.number(in: url) else { return .systemAction }
                withAnimation { proxy.scrollTo(number, anchor: .top) }
                flash(number)
                return .handled
            })
        }
    }

    /// The answer as it streams in, or what the pipeline is doing before the first words.
    @ViewBuilder
    private var answerCard: some View {
        if !model.answer.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(AnswerText.attributed(model.answer))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    if model.isAnswering {
                        ProgressView().controlSize(.small)
                        Text("Writing…").foregroundStyle(.secondary)
                    } else if model.sources.isEmpty && model.error == nil {
                        Label("The answer cites no passages from your documents.", systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !model.isAnswering {
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = model.answer }
                            .labelStyle(.iconOnly)
                    }
                }
                .font(.callout)
            }
            .padding(16)
            .background(.background.secondary, in: .rect(cornerRadius: 14))
        } else if model.isAnswering {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.search == nil ? "Searching your documents…" : "Reading \(model.search?.passages ?? 0) passages…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The cited sources, numbered like the citations.
    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sources")
                .font(.headline)
            ForEach(model.sources, id: \.number) { citation in
                PhoneSourceCard(citation: citation, isHighlighted: highlightedSource == citation.number) {
                    previewedFile = model.folder?.appending(path: citation.hit.chunk.path)
                }
                .id(citation.number)
            }
        }
    }

    // MARK: - Question bar

    /// The question field with Ask, or Stop while an answer is generated, and the Private
    /// Cloud Compute notice under it.
    private var questionBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(model.isReady ? "Ask about your documents" : "Choose a folder first",
                          text: $model.question, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($questionFocused)
                    .disabled(!model.isReady || model.isIndexing)
                    .padding(.vertical, 7)
                if model.isAnswering {
                    Button("Stop", systemImage: "stop.fill") { model.stop() }
                } else {
                    Button("Ask", systemImage: "arrow.up") { ask() }
                        .disabled(!model.canAsk)
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))

            if model.backend == .privateCloud {
                Label("Questions and the retrieved passages are sent to Apple's Private Cloud Compute servers.",
                      systemImage: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Toolbar

    /// Choose Folder, and a menu with the model picker and Rebuild Index.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button("Choose Folder…", systemImage: "folder") { choosingFolder = true }
                .disabled(model.isIndexing || model.isAnswering)
            Menu("Options", systemImage: "ellipsis") {
                Picker("Model", selection: $model.backend) {
                    Label("On-device", systemImage: "iphone").tag(Answerer.Backend.onDevice)
                    Label("Private Cloud", systemImage: "icloud").tag(Answerer.Backend.privateCloud)
                }
                .disabled(model.isAnswering)
                Button("Rebuild Index", systemImage: "arrow.clockwise") { rebuild() }
                    .disabled(model.folder == nil || model.isIndexing || model.isAnswering)
            }
        }
    }

    // MARK: - Helpers

    /// The navigation subtitle: the index size, or what is happening to the index.
    private var subtitle: String {
        if model.isIndexing { return "Indexing…" }
        guard let size = model.indexSize else { return "" }
        return "\(size.files) files · \(size.passages) passages"
    }

    /// Asks the question and puts the keyboard away, so the answer has the whole screen.
    private func ask() {
        questionFocused = false
        model.ask()
    }

    private func rebuild() {
        if let folder = model.folder {
            Task { await model.open(folder, rebuild: true) }
        }
    }

    /// Highlights source `number` for a moment after a citation was tapped.
    private func flash(_ number: Int) {
        withAnimation { highlightedSource = number }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if highlightedSource == number { withAnimation { highlightedSource = nil } }
        }
    }
}

/// One cited source: its number, file and passage.
///
/// ## Overview
///
/// Tapping the file's name shows the document. The passage is cut to a few lines and can be
/// expanded.
struct PhoneSourceCard: View {
    let citation: Answerer.Citation
    let isHighlighted: Bool
    /// Shows the source's document.
    let open: () -> Void
    @State private var expanded = false

    private var path: String { citation.hit.chunk.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                HStack(spacing: 10) {
                    Text("\(citation.number)")
                        .font(.callout.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 26, minHeight: 26)
                        .background(Color.accentColor, in: .circle)
                    VStack(alignment: .leading, spacing: 1) {
                        Text((path as NSString).lastPathComponent)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        let directory = (path as NSString).deletingLastPathComponent
                        Text(directory.isEmpty ? "Part \(citation.hit.chunk.ordinal + 1)"
                                               : "\(directory) · Part \(citation.hit.chunk.ordinal + 1)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the document")

            Text(citation.plainText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 3)
                .textSelection(.enabled)
            Button(expanded ? "Show Less" : "Show More") {
                withAnimation(.snappy) { expanded.toggle() }
            }
            .font(.caption)
        }
        .padding(14)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, lineWidth: isHighlighted ? 2 : 0)
        }
    }
}
