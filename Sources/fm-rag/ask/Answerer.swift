import Foundation
import FoundationModels

/// Generates an answer to a question from retrieved passages, using either Apple's on-device
/// foundation model or its server model on Private Cloud Compute, and streams it to
/// standard output.
///
/// ## Overview
///
/// `Answerer` is the "generation" half of the RAG pipeline. It receives ranked passages from
/// ``Retriever`` and is responsible for four things:
///
/// 1. **Model choice.** ``Backend`` selects `SystemLanguageModel.default` (``Backend/onDevice``,
///    nothing leaves the Mac) or `PrivateCloudComputeLanguageModel` (``Backend/privateCloud``,
///    the prompt is sent to Apple's servers). The cloud model is only created when it's selected.
/// 2. **Availability.** ``checkAvailability()`` turns the selected model's availability state
///    into a readable ``CLIError`` before any work is done: for the on-device model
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
///    prompt built by ``prompt(_:passages:)``, and prints the response as it streams. Each
///    snapshot contains the full text so far; only the new suffix is printed.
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
/// let used = try await answerer.answer("How long are backups kept?", hits: hits)
/// // stdout: "Backups are kept for 30 days [1]."
/// // `used` holds the passages that fit into the prompt, i.e. the real sources.
/// ```
///
/// - Important: The returned passages, not the input `hits`, are what the model saw. Print
///   those as sources, so citations `[n]` line up with the list.
/// - Note: The on-device model is small and can misread passages or mix up facts between
///   them. Treat answers as pointers to the cited sources.
/// - Important: Private Cloud Compute requires the managed entitlement
///   `com.apple.developer.private-cloud-compute` (see `Support/fm-rag.entitlements`). Without it
///   generation fails with `ModelManagerError` 1046, which `answer` reports as a ``CLIError``
///   explaining the requirement. Cloud network, quota and service errors are translated the same way.
/// - SeeAlso: ``Retriever`` for where `hits` come from.
struct Answerer {
    /// Which language model generates the answers.
    enum Backend: String, CaseIterable, Sendable {
        /// Apple's on-device model (`SystemLanguageModel.default`). Nothing leaves the Mac.
        case onDevice = "on-device"
        /// Apple's server model on Private Cloud Compute (`PrivateCloudComputeLanguageModel`).
        /// The question and the retrieved passages are sent to Apple's servers.
        case privateCloud = "private-cloud"

        /// Passages to retrieve when `--top-k` is not given. The cloud model's larger context
        /// window has room for more sources.
        var defaultTopK: Int { self == .onDevice ? 6 : 15 }
    }

    /// The model this answerer uses.
    let backend: Backend
    private let onDevice = SystemLanguageModel.default
    private let cloud: PrivateCloudComputeLanguageModel?

    /// Creates an answerer that uses `backend`.
    init(backend: Backend = .onDevice) {
        self.backend = backend
        // Only create the cloud model when it is used.
        self.cloud = backend == .privateCloud ? PrivateCloudComputeLanguageModel() : nil
    }

    /// The system instructions: answer only from the passages, cite them, admit gaps.
    static let instructions = """
        You answer questions using only the numbered context passages you are given. \
        Cite the passages you used like [1] or [2]. \
        If the passages do not contain the answer, say that the documents do not cover it. \
        Answer in the language of the question. Be concise.
        """

    /// Throws a readable `CLIError` if the selected model can't be used right now:
    /// unavailable on this Mac or, for Private Cloud Compute, over its usage quota.
    func checkAvailability() throws {
        switch backend {
        case .onDevice:
            if case .unavailable(let reason) = onDevice.availability {
                throw CLIError("The on-device foundation model is unavailable: \(reason). " +
                               "Make sure Apple Intelligence is enabled in System Settings.")
            }
        case .privateCloud:
            guard let cloud else { return }
            if case .unavailable(let reason) = cloud.availability {
                throw CLIError("The Private Cloud Compute model is unavailable: \(reason). " +
                               "It needs Apple Intelligence and an internet connection. " +
                               "Use --model on-device to answer locally.")
            }
            let quota = cloud.quotaUsage
            if quota.isLimitReached {
                throw CLIError(Self.quotaReachedMessage(resetDate: quota.resetDate))
            }
            if case .belowLimit(let below) = quota.status, below.isApproachingLimit {
                log("Note: you are approaching the Private Cloud Compute usage limit.")
            }
        }
    }

    /// Streams the answer to stdout and returns the passages that were put into the prompt.
    @discardableResult
    func answer(_ question: String, hits: [Retriever.Hit]) async throws -> [Retriever.Hit] {
        let used = await fit(hits, question: question)
        let prompt = Self.prompt(question, passages: used)

        var printed = ""
        do {
            for try await snapshot in makeSession().streamResponse(to: prompt) {
                let text = snapshot.content
                if text.hasPrefix(printed) {
                    print(text.dropFirst(printed.count), terminator: "")
                } else {
                    print("\n" + text, terminator: "")
                }
                fflush(stdout)
                printed = text
            }
        } catch {
            if !printed.isEmpty { print() }
            throw cloudErrorMessage(for: error).map(CLIError.init) ?? error
        }
        print()
        return used
    }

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
    private func cloudErrorMessage(for error: any Error) -> String? {
        guard backend == .privateCloud else { return nil }
        if Self.isMissingEntitlement(error) {
            return """
                This binary is not allowed to use Private Cloud Compute. Apple requires the managed \
                entitlement com.apple.developer.private-cloud-compute, which must be requested from Apple \
                and signed into the binary with a matching provisioning profile (see "Private Cloud Compute" \
                in the README). Use --model on-device to answer locally.
                """
        }
        switch error as? PrivateCloudComputeLanguageModel.Error {
        case nil:
            return nil
        case .networkFailure:
            return "Could not reach Private Cloud Compute. Check your internet connection, or use --model on-device."
        case .quotaLimitReached(let limit):
            return Self.quotaReachedMessage(resetDate: limit.resetDate)
        case .serviceUnavailable:
            return "Private Cloud Compute is temporarily unavailable. Try again later, or use --model on-device."
        case let error?:
            return error.localizedDescription
        }
    }

    private static func quotaReachedMessage(resetDate: Date?) -> String {
        let reset = resetDate.map { " It resets \($0.formatted(date: .abbreviated, time: .shortened))." } ?? ""
        return "The Private Cloud Compute usage limit is reached.\(reset) Use --model on-device to answer locally."
    }

    /// Numbered passages with their file paths, followed by the question.
    static func prompt(_ question: String, passages: [Retriever.Hit]) -> String {
        let context = passages.enumerated().map { i, hit in
            "[\(i + 1)] (\(hit.chunk.path))\n\(hit.chunk.text)"
        }.joined(separator: "\n\n")
        return """
            Context passages:
            \(context.isEmpty ? "(none found)" : context)

            Question: \(question)
            """
    }
}
