import Foundation
import FoundationModels

/// Generates an answer to a question from retrieved passages, using either Apple's on-device
/// foundation model or its server model on Private Cloud Compute, and streams it to the
/// caller.
///
/// ## Overview
///
/// `Answerer` is the "generation" half of the RAG pipeline. It receives ranked passages from
/// ``Retriever`` and is responsible for four things:
///
/// 1. **Model choice.** ``Backend`` selects `SystemLanguageModel.default` (``Backend/onDevice``,
///    nothing leaves the device) or `PrivateCloudComputeLanguageModel` (``Backend/privateCloud``,
///    the prompt is sent to Apple's servers). The cloud model is only created when it's selected.
/// 2. **Availability.** ``checkAvailability()`` turns the selected model's availability state
///    into a readable ``FMRagError`` before any work is done: for the on-device model
///    `deviceNotEligible`, `appleIntelligenceNotEnabled` or `modelNotReady`; for the cloud model
///    `deviceNotEligible` or `systemNotReady`, plus an exhausted usage quota. It warns on stderr
///    when the quota is close to its limit.
/// 3. **Context budgeting.** `fit` adds passages in rank order and measures the complete
///    prompt after each addition, stopping before it exceeds the context size minus 900
///    tokens, which are reserved for the ``instructions`` and the answer. The on-device context
///    (a few thousand tokens) comes from `SystemLanguageModel.contextSize`; the cloud model's
///    larger one is fetched from the service, falling back to 8,192. Prompts are measured with
///    the on-device tokenizer for both models, or estimated as characters ÷ 3.
/// 4. **Generation.** It opens a new `LanguageModelSession` with ``instructions``, sends the
///    prompt built by ``prompt(_:passages:)``, and hands the response out as it streams, as
///    ``Answer/text``. Each element holds the full text so far. Printing or displaying it is
///    the caller's job: the CLI prints only the new suffix, the app replaces its text.
///
/// ## Grounding
///
/// The ``instructions`` tell the model to answer only from the numbered passages, cite them
/// as `[n]`, say when the documents do not cover the question, answer in the question's
/// language, and be concise. When retrieval found nothing, the prompt says `(none found)`
/// so the model declines instead of answering from general knowledge.
///
/// ## Sessions
///
/// Every call to ``answer(_:hits:)`` uses a fresh session. Passages fill most of the
/// context window, so carrying a transcript across questions would overflow it on the
/// second turn. The trade-off is that follow-up questions have no memory of earlier ones.
///
/// ## Example
///
/// ```swift
/// let answerer = Answerer()
/// try answerer.checkAvailability()
/// let answer = await answerer.answer("How long are backups kept?", hits: hits)
/// for try await text in answer.text { show(text) }   // "Backups are kept for 30 days [1]."
/// // `answer.sources` holds the passages that fit into the prompt, i.e. the real sources;
/// // `answer.cited(in: finalText)` keeps the ones the answer cites, with their numbers.
/// ```
///
/// - Important: ``Answer/sources``, not the input `hits`, are what the model saw. List the
///   sources with ``Answer/cited(in:)``, which keeps their prompt numbers, so citations `[n]`
///   line up with the list.
/// - Note: The on-device model is small and can misread passages or mix up facts between
///   them. Treat answers as pointers to the cited sources.
/// - Important: Private Cloud Compute requires the managed entitlement
///   `com.apple.developer.private-cloud-compute` (see `Support/fm-rag.entitlements`). Without it
///   generation fails with `ModelManagerError` 1046, which ``Answer/text`` reports as an ``FMRagError``
///   explaining the requirement. Cloud network, quota and service errors are translated the same way.
/// - SeeAlso: ``Retriever`` for where `hits` come from.
public struct Answerer: Sendable {
    /// Which language model generates the answers.
    public enum Backend: String, CaseIterable, Sendable {
        /// Apple's on-device model (`SystemLanguageModel.default`). Nothing leaves the device.
        case onDevice = "on-device"
        /// Apple's server model on Private Cloud Compute (`PrivateCloudComputeLanguageModel`).
        /// The question and the retrieved passages are sent to Apple's servers.
        case privateCloud = "private-cloud"

        /// Passages to retrieve when the user doesn't choose a number: 6 on-device, 15 on
        /// Private Cloud Compute, whose larger context window has room for more sources.
        /// ``Answerer`` still drops any that don't fit into the prompt.
        public var defaultTopK: Int { self == .onDevice ? 6 : 15 }
    }

    /// The model this answerer uses.
    public let backend: Backend
    private let onDevice = SystemLanguageModel.default
    private let cloud: PrivateCloudComputeLanguageModel?

    /// Creates an answerer that uses `backend`.
    public init(backend: Backend = .onDevice) {
        self.backend = backend
        // Only create the cloud model when it is used.
        self.cloud = backend == .privateCloud ? PrivateCloudComputeLanguageModel() : nil
    }

    /// What the system's settings app is called, for messages.
    private static let settingsName: String = {
        #if os(macOS)
        return "System Settings"
        #else
        return "Settings"
        #endif
    }()

    /// How the user switches to the on-device model, for messages. The iPhone app has no
    /// command line to give `--model` to.
    private static let useOnDevice: String = {
        #if os(macOS)
        return "Use --model on-device"
        #else
        return "Choose the on-device model"
        #endif
    }()

    /// The system instructions: answer only from the passages, cite them, admit gaps.
    public static let instructions = """
        You answer the user's question using only the numbered context passages you are given. \
        Answer exactly the question asked; do not summarize passages that are not relevant to it. \
        The answer may be spread over several passages: combine what they say. \
        Cite the passages you used like [1] or [2]. \
        Only if no passage helps answer the question, say that the documents do not cover it. \
        Answer in the language of the question. Be concise.
        """

    /// Checks that the selected model can be used right now.
    ///
    /// For Private Cloud Compute, also logs a note on stderr when the usage quota is close
    /// to its limit.
    ///
    /// - Throws: ``FMRagError`` if the model is unavailable on this device or, for Private
    ///   Cloud Compute, its usage quota is used up.
    public func checkAvailability() throws {
        switch backend {
        case .onDevice:
            if case .unavailable(let reason) = onDevice.availability {
                throw FMRagError("The on-device foundation model is unavailable: \(reason). " +
                               "Make sure Apple Intelligence is enabled in \(Self.settingsName).")
            }
        case .privateCloud:
            guard let cloud else { return }
            if case .unavailable(let reason) = cloud.availability {
                throw FMRagError("The Private Cloud Compute model is unavailable: \(reason). " +
                               "It needs Apple Intelligence and an internet connection. " +
                               "\(Self.useOnDevice) to answer locally.")
            }
            let quota = cloud.quotaUsage
            if quota.isLimitReached {
                throw FMRagError(Self.quotaReachedMessage(resetDate: quota.resetDate))
            }
            if case .belowLimit(let below) = quota.status, below.isApproachingLimit {
                log("Note: you are approaching the Private Cloud Compute usage limit.")
            }
        }
    }

    /// An answer being generated: the passages the model sees, and the streamed text.
    public struct Answer: Sendable {
        /// The passages that fit into the prompt, numbered `[1]`, `[2]`, … like the citations.
        public let sources: [Retriever.Hit]
        /// The answer as it is generated. Each element is the full text so far, not a delta.
        /// Fails with an ``FMRagError`` for Private Cloud Compute problems, otherwise with the
        /// framework's own error (for example a guardrail violation).
        public let text: AsyncThrowingStream<String, any Error>

        /// The sources that `text`, the finished answer, cites, in the order of their numbers.
        ///
        /// Each keeps its number from the prompt, so `[3]` in the answer still matches the
        /// listed `[3]` when `[1]` and `[2]` are not cited. Numbers without a passage are ignored.
        /// When the answer cites nothing, for example because the documents did not cover the
        /// question, the result is empty.
        public func cited(in text: String) -> [Citation] {
            Answerer.citationNumbers(in: text)
                .filter { sources.indices.contains($0 - 1) }
                .map { Citation(number: $0, hit: sources[$0 - 1]) }
        }
    }

    /// A source the answer cites, with the number it has in the prompt and in the answer.
    public struct Citation: Sendable {
        /// The number used in the answer's `[n]`, counted from 1.
        public let number: Int
        /// The cited passage.
        public let hit: Retriever.Hit

        /// The passage as one plain paragraph: whitespace runs, including the line breaks
        /// that PDF extraction leaves in mid-sentence, become single spaces.
        public var plainText: String {
            hit.chunk.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    /// The passage numbers cited in `text`, sorted and without duplicates.
    ///
    /// Reads the forms the model writes: `[1]`, `[1][2]`, `[1, 3]`, `[1; 3]` and ranges such as
    /// `[2-4]` or `[2–4]`. Brackets holding anything other than numbers and these separators,
    /// such as `[note]`, are not citations.
    static func citationNumbers(in text: String) -> [Int] {
        var numbers = Set<Int>()
        for match in text.matches(of: /\[\s*(\d+(?:\s*[,;\-–]\s*\d+)*)\s*\]/) {
            for part in match.1.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                let bounds = part.split(whereSeparator: { $0 == "-" || $0 == "–" })
                    .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard let first = bounds.first, let last = bounds.last else { continue }
                // A reversed or very wide range is a typo, not a citation of every passage.
                if last >= first, last - first < 100 { numbers.formUnion(first...last) }
            }
        }
        return numbers.sorted()
    }

    /// Fits `hits` into the prompt and starts generating the answer.
    ///
    /// Nothing is generated until ``Answer/text`` is iterated; ending the iteration early
    /// cancels generation. Each call uses a new `LanguageModelSession`.
    ///
    /// - Parameters:
    ///   - question: The question as the user typed it.
    ///   - hits: Passages from ``Retriever``, best first.
    /// - Returns: The passages that fit into the prompt, as ``Answer/sources``, and the
    ///   answer stream.
    public func answer(_ question: String, hits: [Retriever.Hit]) async -> Answer {
        let used = await fit(hits, question: question)
        let prompt = Self.prompt(question, passages: used)
        let session = makeSession()
        let backend = backend
        let text = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task {
                do {
                    for try await snapshot in session.streamResponse(to: prompt) {
                        continuation.yield(snapshot.content)
                    }
                    continuation.finish()
                } catch {
                    let message = Self.cloudErrorMessage(for: error, backend: backend)
                    continuation.finish(throwing: message.map(FMRagError.init) ?? error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Answer(sources: used, text: text)
    }

    /// A new session with ``instructions`` on the selected model.
    private func makeSession() -> LanguageModelSession {
        if let cloud {
            return LanguageModelSession(model: cloud, instructions: Self.instructions)
        }
        return LanguageModelSession(model: onDevice, instructions: Self.instructions)
    }

    /// The selected model's context window in tokens. The cloud model reports it over the
    /// network; if that fails, assume a conservative 8,192.
    private func contextSize() async -> Int {
        guard let cloud else { return onDevice.contextSize }
        return (try? await cloud.contextSize) ?? 8_192
    }

    /// Keeps as many top passages as fit into the context window, leaving room for the answer.
    ///
    /// Tokens are counted with the on-device model's tokenizer, also for the cloud model,
    /// which has no local token counter; when that is unavailable, characters ÷ 3.
    private func fit(_ hits: [Retriever.Hit], question: String) async -> [Retriever.Hit] {
        let budget = await contextSize() - 900   // instructions + answer headroom
        var used: [Retriever.Hit] = []
        for hit in hits {
            let candidate = used + [hit]
            let prompt = Self.prompt(question, passages: candidate)
            let tokens = (try? await onDevice.tokenCount(for: prompt)) ?? prompt.count / 3
            if tokens > budget { break }
            used = candidate
        }
        return used
    }

    /// Whether `error` is the model manager rejecting a process that lacks the Private Cloud
    /// Compute entitlement (`ModelManagerServices.ModelManagerError` 1046, wrapped in
    /// `LanguageModelError` underlying errors).
    private static func isMissingEntitlement(_ error: any Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "ModelManagerServices.ModelManagerError" && ns.code == 1046 { return true }
        let underlying = (ns.userInfo[NSMultipleUnderlyingErrorsKey] as? [any Error] ?? [])
            + [ns.userInfo[NSUnderlyingErrorKey] as? any Error].compactMap { $0 }
        return underlying.contains(where: isMissingEntitlement)
    }

    /// A readable message for a Private Cloud Compute failure, or `nil` for any other error,
    /// which is then reported with its own description.
    private static func cloudErrorMessage(for error: any Error, backend: Backend) -> String? {
        guard backend == .privateCloud else { return nil }
        if isMissingEntitlement(error) {
            return """
                This binary is not allowed to use Private Cloud Compute. Apple requires the managed \
                entitlement com.apple.developer.private-cloud-compute, which must be requested from Apple \
                and signed into the binary with a matching provisioning profile (see "Private Cloud Compute" \
                in the README). \(Self.useOnDevice) to answer locally.
                """
        }
        switch error as? PrivateCloudComputeLanguageModel.Error {
        case nil:
            return nil
        case .networkFailure:
            return "Could not reach Private Cloud Compute. Check your internet connection. \(useOnDevice) to answer locally."
        case .quotaLimitReached(let limit):
            return quotaReachedMessage(resetDate: limit.resetDate)
        case .serviceUnavailable:
            return "Private Cloud Compute is temporarily unavailable. Try again later. \(useOnDevice) to answer locally."
        case let error?:
            return error.localizedDescription
        }
    }

    /// The message for a used-up Private Cloud Compute quota, with the reset time if known.
    private static func quotaReachedMessage(resetDate: Date?) -> String {
        let reset = resetDate.map { " It resets \($0.formatted(date: .abbreviated, time: .shortened))." } ?? ""
        return "The Private Cloud Compute usage limit is reached.\(reset) \(Self.useOnDevice) to answer locally."
    }

    /// The prompt: the question, the numbered passages with their file paths, and the
    /// question again.
    ///
    /// The question comes last as well so that it is close to where the model starts
    /// writing, after a long context. Passage `[n]` is `passages[n - 1]`, which is how
    /// ``Answer/cited(in:)`` maps citations back to sources.
    ///
    /// - Returns: The prompt text; the context reads `(none found)` when `passages` is empty.
    public static func prompt(_ question: String, passages: [Retriever.Hit]) -> String {
        let context = passages.enumerated().map { i, hit in
            "[\(i + 1)] (\(hit.chunk.path))\n\(hit.chunk.text)"
        }.joined(separator: "\n\n")
        return """
            Question: \(question)

            Context passages:
            \(context.isEmpty ? "(none found)" : context)

            Answer this question from the passages above: \(question)
            """
    }
}
