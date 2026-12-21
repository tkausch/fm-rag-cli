import AppKit
import FMRagCore
import SwiftUI

/// The single window: the answer and its sources, with the question bar at the bottom.
///
/// ## Overview
///
/// The view only shows ``AppModel``'s state and calls its methods. The folder's name and
/// index size are the window's title and subtitle. The content area shows one of four
/// states: no folder yet, indexing, ready for a question, or the last question with its
/// answer. After each search, the keywords used and the number of passages found are shown
/// above the answer.
///
/// Citations in the answer are links: clicking `[n]` scrolls to source `n` and highlights
/// it. A source card opens its file in the default app or shows it in the Finder.
///
/// With Private Cloud Compute selected, a notice under the question field says that data is
/// sent to Apple; it must stay. A folder can also be dropped onto the window.
struct ContentView: View {
    @State private var model = AppModel()
    @State private var choosingFolder = false
    @State private var isDropTargeted = false
    /// The source last jumped to from a citation, highlighted briefly.
    @State private var highlightedSource: Int?
    @FocusState private var questionFocused: Bool

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) { questionBar }
            .frame(minWidth: 640, minHeight: 480)
            .navigationTitle(model.folder?.lastPathComponent ?? "fm-rag")
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { open(url) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.hasDirectoryPath, !model.isIndexing, !model.isAnswering else { return false }
                open(url)
                return true
            } isTargeted: { isDropTargeted = $0 }
            .overlay { if isDropTargeted { dropHighlight } }
    }

    // MARK: - States

    /// The main area for the current state.
    @ViewBuilder
    private var content: some View {
        if model.folder == nil {
            ContentUnavailableView {
                Label("Choose a Folder", systemImage: "folder.badge.questionmark")
            } description: {
                Text("fm-rag indexes the documents in a folder and answers your questions about them, citing its sources. Drop a folder here or choose one.")
            } actions: {
                Button("Choose Folder…") { choosingFolder = true }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        } else if model.isIndexing {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(model.status).font(.title3).foregroundStyle(.secondary)
            }
        } else if !model.isReady {
            ContentUnavailableView {
                Label("The Index Could Not Be Built", systemImage: "exclamationmark.triangle")
            } description: {
                Text(model.error ?? model.status).textSelection(.enabled)
            } actions: {
                HStack {
                    Button("Try Again") { rebuild() }
                    Button("Choose Another Folder…") { choosingFolder = true }
                }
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
                VStack(alignment: .leading, spacing: 20) {
                    if let question = model.askedQuestion {
                        Text(question)
                            .font(.title2.weight(.semibold))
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
                .padding(24)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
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
                    .font(.body)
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
                        Button("Copy", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.answer, forType: .string)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy the answer")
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
                SourceCard(citation: citation, folder: model.folder,
                           isHighlighted: highlightedSource == citation.number)
                    .id(citation.number)
            }
        }
    }

    // MARK: - Question bar

    /// The question field with Ask, or Stop while an answer is generated, and the Private
    /// Cloud Compute notice under it.
    private var questionBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 10) {
                TextField(model.isReady ? "Ask a question about your documents" : "Choose a folder to ask questions",
                          text: $model.question, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .lineLimit(1...5)
                    .focused($questionFocused)
                    .onSubmit { model.ask() }
                    .disabled(!model.isReady || model.isIndexing)
                    .padding(.vertical, 4)
                if model.isAnswering {
                    Button("Stop", systemImage: "stop.fill") { model.stop() }
                        .help("Stop the answer")
                } else {
                    Button("Ask", systemImage: "arrow.up") { model.ask() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canAsk)
                        .help("Ask the question (Return)")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))

            if model.backend == .privateCloud {
                Label("Questions and the retrieved passages are sent to Apple's Private Cloud Compute servers.",
                      systemImage: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .onChange(of: model.isReady) { _, ready in if ready { questionFocused = true } }
    }

    // MARK: - Toolbar

    /// Model picker, Rebuild Index and Choose Folder.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem {
            Picker("Model", selection: $model.backend) {
                Label("On-device", systemImage: "desktopcomputer").tag(Answerer.Backend.onDevice)
                Label("Private Cloud", systemImage: "icloud").tag(Answerer.Backend.privateCloud)
            }
            .pickerStyle(.menu)
            .labelStyle(.titleAndIcon)
            .disabled(model.isAnswering)
            .help("The language model that writes the answers")
        }
        ToolbarItemGroup {
            Button("Rebuild Index", systemImage: "arrow.clockwise") { rebuild() }
                .keyboardShortcut("r")
                .disabled(model.folder == nil || model.isIndexing || model.isAnswering)
                .help("Index every file in the folder again (⌘R)")
            Button("Choose Folder…", systemImage: "folder.badge.plus") { choosingFolder = true }
                .keyboardShortcut("o")
                .disabled(model.isIndexing || model.isAnswering)
                .help("Choose the folder of documents to ask about (⌘O)")
        }
    }

    // MARK: - Helpers

    /// The window subtitle: the index size, or what is happening to the index.
    private var subtitle: String {
        if model.isIndexing { return "Indexing…" }
        guard let size = model.indexSize else { return "" }
        return "\(size.files) files · \(size.passages) passages"
    }

    /// The outline shown while a folder is dragged over the window.
    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
            .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 12))
            .padding(8)
            .allowsHitTesting(false)
    }

    private func open(_ url: URL) {
        Task { await model.open(url) }
    }

    private func rebuild() {
        if let folder = model.folder {
            Task { await model.open(folder, rebuild: true) }
        }
    }

    /// Highlights source `number` for a moment after a citation was clicked.
    private func flash(_ number: Int) {
        withAnimation { highlightedSource = number }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if highlightedSource == number { withAnimation { highlightedSource = nil } }
        }
    }
}

// MARK: - Answer text

/// Turns the model's answer into styled text with clickable citations.
///
/// ## Overview
///
/// The model often writes inline Markdown such as `**bold**`, so the text is parsed as inline
/// Markdown, keeping its line breaks. While the answer streams in, unfinished Markdown fails
/// to parse or shows its marks; both are fine because the next snapshot replaces it.
///
/// Every citation such as `[2]` or `[1, 3]` becomes a ``CitationLink`` to its first number,
/// drawn in the accent colour. The pattern matches the one `Answerer` uses to find citations.
enum AnswerText {
    static func attributed(_ answer: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var text = (try? AttributedString(markdown: answer, options: options)) ?? AttributedString(answer)
        let plain = String(text.characters)
        for match in plain.matches(of: /\[\s*(\d+)(?:\s*[,;\-–]\s*\d+)*\s*\]/) {
            guard let range = Range(match.range, in: text), let number = Int(match.1) else { continue }
            text[range].link = CitationLink.url(for: number)
            text[range].foregroundColor = .accentColor
            text[range].font = .body.weight(.semibold)
        }
        return text
    }
}

/// The internal URLs that citations in the answer link to.
///
/// ## Overview
///
/// `ContentView` handles these in its `openURL` action, so they never leave the app.
enum CitationLink {
    private static let scheme = "fmrag-citation"

    static func url(for number: Int) -> URL? {
        URL(string: "\(scheme):\(number)")
    }

    /// The citation number in `url`, or `nil` if it isn't a citation link.
    static func number(in url: URL) -> Int? {
        guard url.scheme == scheme else { return nil }
        return Int(url.absoluteString.dropFirst(scheme.count + 1))
    }
}

// MARK: - Components

/// The keywords a question was searched for, as tags, and how many passages they found.
struct KeywordsView: View {
    let keywords: [String]
    let passages: Int

    var body: some View {
        FlowLayout(spacing: 6) {
            Label("\(passages) passages", systemImage: "magnifyingglass")
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
            if keywords.isEmpty {
                Text("no keywords").foregroundStyle(.secondary)
            }
            ForEach(keywords, id: \.self) { keyword in
                Text(keyword)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: .capsule)
            }
        }
        .font(.callout)
        .help("The keywords the question was searched for")
    }
}

/// An error shown in the conversation.
struct ErrorBanner: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .textSelection(.enabled)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: .rect(cornerRadius: 10))
    }
}

/// One cited source: its number, file and passage.
///
/// ## Overview
///
/// The passage is cut to a few lines and can be expanded. The file's own icon comes from
/// `NSWorkspace`. Open uses the default app for the file; Show in Finder selects it there.
struct SourceCard: View {
    let citation: Answerer.Citation
    let folder: URL?
    let isHighlighted: Bool
    @State private var expanded = false

    private var path: String { citation.hit.chunk.path }
    private var fileURL: URL? { folder?.appending(path: path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("\(citation.number)")
                    .font(.callout.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(Color.accentColor, in: .circle)
                if let fileURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: fileURL.path))
                        .resizable()
                        .frame(width: 22, height: 22)
                }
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
                if let fileURL {
                    Button("Show in Finder", systemImage: "magnifyingglass.circle") {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    .help("Show \(path) in the Finder")
                    Button("Open", systemImage: "arrow.up.forward.app") {
                        NSWorkspace.shared.open(fileURL)
                    }
                    .help("Open \(path)")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            Text(citation.plainText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 3)
                .textSelection(.enabled)
            Button(expanded ? "Show Less" : "Show More") {
                withAnimation(.snappy) { expanded.toggle() }
            }
            .buttonStyle(.link)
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

/// Places its subviews in rows, wrapping to the next row when one is full.
///
/// ## Overview
///
/// Used for the keyword tags, whose number and widths vary with each question.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                                      proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    /// The subviews split into rows that fit `width`.
    private func rows(for subviews: Subviews, width: CGFloat) -> [(indices: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(indices: [Int], width: CGFloat, height: CGFloat)] = []
        var current: (indices: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = ([index], size.width, size.height)
            } else {
                current = (current.indices + [index], needed, max(current.height, size.height))
            }
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
