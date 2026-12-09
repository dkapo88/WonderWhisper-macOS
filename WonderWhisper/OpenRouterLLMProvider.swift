import Foundation
import OSLog

/// What makes a request dictation cleanup: the transcript's length decides its routing.
struct DictationCleanupRequest: Sendable, Equatable {
    /// Words in the dictated transcript (not in the whole prompt around it).
    var transcriptWords: Int

    init(transcriptWords: Int) { self.transcriptWords = transcriptWords }

    init(transcript: String) {
        transcriptWords = transcript.split(whereSeparator: \.isWhitespace).count
    }
}

/// A streamed request's answer, or why there is none. `report` is nil when the request was not
/// streamed (a local model server).
struct StreamedCleanup {
    let result: Result<String, Error>
    let report: ChatStreamReport?
}

final class OpenRouterLLMProvider {
    private let client: OpenRouterHTTPClient
    private let routingPrefProvider: () -> String // returns "latency" or "throughput"
    private static let log = OSLog(subsystem: AppConfig.bundleIdentifier, category: "OpenRouterLLM")

    init(client: OpenRouterHTTPClient, routingPrefProvider: @escaping () -> String = { AppConfig.defaults.string(forKey: "llm.openrouter.routing") ?? "latency" }) {
        self.client = client
        self.routingPrefProvider = routingPrefProvider
    }

    struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let role: String; let content: String }
            let index: Int
            let message: Message
        }
        let choices: [Choice]
    }

    private struct ErrorResponse: Decodable {
        struct APIError: Decodable {
            let code: Int?
            let message: String
        }

        let error: APIError
    }

    /// One chat request, ready to send.
    private struct PreparedRequest {
        let endpoint: URL
        let body: OpenRouterHTTPClient.ChatRequest
        let isLocal: Bool
        let timeout: TimeInterval
        /// The cleanup message sent, set only for dictation cleanup (see `decodeContent`).
        let dictationInput: String?
    }

    /// `stripsThinkBlocks`: dictation cleanup, whose answer loses a reasoning model's leaked
    /// leading `<think>` blocks. `dictation`: a live dictation's cleanup, whose transcript
    /// length decides the routing (`dictationRouting`).
    private func prepare(
        text: String,
        userPrompt: String,
        settings: LLMSettings,
        imageAttachment: LLMImageAttachment?,
        stripsThinkBlocks: Bool,
        dictation: DictationCleanupRequest? = nil
    ) -> PreparedRequest {
        let hasImage = imageAttachment != nil
        // The gateway travels with the model: a `vercel:` or `local:` prefix routes to the
        // Vercel AI Gateway or the local server (prefix stripped on the wire), anything else
        // uses `settings.endpoint`.
        let route = AppConfig.llmRoute(for: settings.model)
        let isLocal = settings.model.hasPrefix(LocalLLMServer.modelPrefix)
        let endpoint = Self.endpoint(for: settings)
        var typed: [OpenRouterHTTPClient.ChatRequest.Message] = []
        if let system = settings.systemPrompt, !system.isEmpty {
            typed.append(.init(role: "system", text: system, attachment: nil))
        }
        typed.append(.init(role: "user", text: text, attachment: imageAttachment))
        if !userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typed.append(.init(role: "user", text: userPrompt, attachment: nil))
        }

        let routing = dictation.map {
            Self.dictationRouting(preference: routingPrefProvider(), transcriptWords: $0.transcriptWords)
        } ?? routingPrefProvider()
        let (provider, reasoning) = Self.gatewayRequestOptions(
            endpoint: endpoint,
            routingPref: routing,
            reasoningMode: settings.openRouterReasoning,
            isLocal: isLocal
        )

        let req = OpenRouterHTTPClient.ChatRequest(
            model: route.requestModel,
            messages: typed,
            temperature: settings.temperature,
            provider: provider,
            reasoning: reasoning
        )

        // Use extended timeout for multimodal requests (image + text)
        // Image requests take longer due to base64 encoding and vision model processing
        let effectiveTimeout = hasImage ? max(settings.timeout * 1.5, 120) : settings.timeout

        os_log("LLM request started - model: %{public}@, has_image: %{public}@, timeout: %.0fs, detail_level: %{public}@, reasoning: %{public}@, routing: %{public}@",
               log: OpenRouterLLMProvider.log,
               type: .debug,
               settings.model,
               hasImage ? "yes" : "no",
               effectiveTimeout,
               imageAttachment?.detail.rawValue ?? "none",
               settings.openRouterReasoning.rawValue,
               provider?.sort ?? "auto")

        if hasImage, let imageData = imageAttachment?.data {
            let imageSizeKB = Double(imageData.count) / 1024.0
            let base64Size = (imageData.count * 4 / 3) / 1024  // Approximate base64 overhead
            os_log("Image details - size: %.1f KB, base64 payload: ~%d KB",
                   log: OpenRouterLLMProvider.log,
                   type: .debug,
                   imageSizeKB,
                   base64Size)
        }
        return PreparedRequest(
            endpoint: endpoint,
            body: req,
            isLocal: isLocal,
            timeout: effectiveTimeout,
            dictationInput: stripsThinkBlocks ? text + "\n" + userPrompt : nil
        )
    }

    /// `isDictationCleanup`: drop a reasoning model's leaked leading `<think>` blocks. Only
    /// dictation cleanup asks for it; Command, meetings and other callers keep the answer as is.
    func process(
        text: String,
        userPrompt: String,
        settings: LLMSettings,
        imageAttachment: LLMImageAttachment?,
        isDictationCleanup: Bool = false
    ) async throws -> String {
        let startTime = Date()
        let request = prepare(
            text: text, userPrompt: userPrompt, settings: settings, imageAttachment: imageAttachment,
            stripsThinkBlocks: isDictationCleanup
        )
        do {
            let aggregated = try await client.postChat(
                to: request.endpoint,
                body: request.body,
                timeout: request.timeout,
                local: request.isLocal
            )
            let elapsed = Date().timeIntervalSince(startTime)
            os_log("LLM request completed in %.2fs", log: OpenRouterLLMProvider.log, type: .debug, elapsed)
            return try Self.decodeContent(from: aggregated, dictationInput: request.dictationInput)
        } catch {
            throw report(error, for: request, since: startTime)
        }
    }

    /// Logs a failed request and returns the error to throw (a local server's is made readable).
    private func report(_ error: Error, for request: PreparedRequest, since startTime: Date) -> Error {
        let elapsed = Date().timeIntervalSince(startTime)
        let reported = request.isLocal
            ? LocalLLMServer.readable(error, base: LocalLLMServer.baseURL())
            : error
        os_log("LLM request failed after %.2fs: %{public}@", log: OpenRouterLLMProvider.log, type: .error, elapsed, reported.localizedDescription)
        return reported
    }

    /// A live dictation's request, streamed so that only silence is limited, never the length
    /// of the answer (`OpenRouterHTTPClient.completeStreamedChat`). The whole answer comes back
    /// at once, or an error: a partial answer is never returned.
    ///
    /// `dictation` is set for dictation cleanup only: its transcript length decides the routing,
    /// and leaked leading `<think>` blocks are dropped (see `prepare`). `deadlines` defaults to
    /// `settings.timeout` as the longest silence and the measured hedge delay for this model.
    /// A local model server has no streaming path and answers as `process` does.
    func processStreamed(
        text: String,
        userPrompt: String,
        settings: LLMSettings,
        dictation: DictationCleanupRequest? = nil,
        deadlines: ChatStreamDeadlines? = nil
    ) async -> StreamedCleanup {
        let startTime = Date()
        let request = prepare(
            text: text, userPrompt: userPrompt, settings: settings, imageAttachment: nil,
            stripsThinkBlocks: dictation != nil, dictation: dictation
        )
        guard !request.isLocal else {
            do {
                let data = try await client.postChat(
                    to: request.endpoint, body: request.body, timeout: request.timeout, local: true
                )
                return StreamedCleanup(
                    result: Result { try Self.decodeContent(from: data, dictationInput: request.dictationInput) },
                    report: nil
                )
            } catch {
                return StreamedCleanup(result: .failure(report(error, for: request, since: startTime)), report: nil)
            }
        }

        let model = request.body.model
        let streamed = await client.completeStreamedChat(
            to: request.endpoint,
            body: request.body,
            deadlines: deadlines ?? Self.streamDeadlines(
                timeout: request.timeout,
                hedgeDelay: ChatFirstTokenBudget.hedgeDelay(url: request.endpoint, model: model)
            )
        )
        switch streamed.result {
        case .success(let content):
            if let firstToken = streamed.report.requestFirstToken {
                ChatFirstTokenBudget.record(firstToken, url: request.endpoint, model: model)
            }
            os_log("LLM stream completed in %.2fs", log: OpenRouterLLMProvider.log, type: .debug,
                   Date().timeIntervalSince(startTime))
            return StreamedCleanup(
                result: .success(Self.extractFormattedText(from: content, dictationInput: request.dictationInput)),
                report: streamed.report
            )
        case .failure(let error):
            return StreamedCleanup(
                result: .failure(report(error, for: request, since: startTime)), report: streamed.report
            )
        }
    }

    /// The streamed request's deadlines for a `timeout`: the longest wait for the first token
    /// and the longest gap between chunks. A hedge that could not start before the first-token
    /// deadline is left out.
    static func streamDeadlines(timeout: TimeInterval, hedgeDelay: TimeInterval) -> ChatStreamDeadlines {
        ChatStreamDeadlines(
            firstToken: timeout, idle: timeout, hedgeAfter: hedgeDelay < timeout ? hedgeDelay : nil
        )
    }

    /// Above this many words in the transcript, dictation cleanup on automatic routing asks for
    /// the provider with the highest throughput instead of the lowest latency.
    static let throughputRoutingWordThreshold = 150

    /// OpenRouter routing for dictation cleanup. "auto" (nothing chosen) sorts providers by
    /// speed: the quickest first token for a short or medium dictation, the most tokens per
    /// second for a long one, where writing the answer takes longer than starting it. Any
    /// other preference is the user's own choice and is returned as it is.
    static func dictationRouting(preference: String, transcriptWords: Int) -> String {
        let chosen = preference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard chosen.isEmpty || chosen.lowercased() == "auto" else { return preference }
        return transcriptWords > throughputRoutingWordThreshold ? "throughput" : "latency"
    }

    /// Where a request for `settings` goes: the model's own gateway for a `vercel:` or `local:`
    /// model, otherwise `settings.endpoint`.
    private static func endpoint(for settings: LLMSettings) -> URL {
        let usesModelRoute = settings.model.hasPrefix(AppConfig.vercelModelPrefix)
            || settings.model.hasPrefix(LocalLLMServer.modelPrefix)
        return usesModelRoute ? AppConfig.llmRoute(for: settings.model).endpoint : settings.endpoint
    }

    /// Opens the connection `process` will use for `settings` ahead of the request. A local
    /// model server has no handshake worth warming.
    func prewarmConnection(settings: LLMSettings) {
        guard !settings.model.hasPrefix(LocalLLMServer.modelPrefix) else { return }
        client.prewarm(Self.endpoint(for: settings))
    }

    func process(
        text: String,
        userPrompt: String,
        settings: LLMSettings,
        isDictationCleanup: Bool = false
    ) async throws -> String {
        try await process(
            text: text,
            userPrompt: userPrompt,
            settings: settings,
            imageAttachment: nil,
            isDictationCleanup: isDictationCleanup
        )
    }

    private static func reasoningOptions(for mode: OpenRouterReasoningMode) -> OpenRouterHTTPClient.ChatRequest.ReasoningOptions? {
        switch mode {
        case .omit:
            return nil
        case .off:
            return .disabled
        case .minimal, .low, .medium:
            return .init(effort: mode.rawValue, exclude: true)
        }
    }

    /// The gateway-dependent request fields, as one pure decision so it is testable.
    /// Vercel AI Gateway speaks the same OpenAI-compatible protocol with the same
    /// `provider/model` IDs, but OpenRouter's `provider.sort` routing and `reasoning`
    /// objects are not part of its schema, so both are omitted there, and for a local server.
    /// Routing: "auto" sends no provider preference on OpenRouter either; dictation cleanup
    /// resolves "auto" first (`dictationRouting`).
    static func gatewayRequestOptions(
        endpoint: URL,
        routingPref: String,
        reasoningMode: OpenRouterReasoningMode,
        isLocal: Bool = false
    ) -> (provider: OpenRouterHTTPClient.ChatRequest.ProviderOptions?,
          reasoning: OpenRouterHTTPClient.ChatRequest.ReasoningOptions?) {
        guard endpoint.host != "ai-gateway.vercel.sh",
              !isLocal else { return (nil, nil) }
        let provider: OpenRouterHTTPClient.ChatRequest.ProviderOptions?
        switch routingPref.lowercased() {
        case "throughput", "latency":
            provider = .init(sort: routingPref.lowercased())
        default:
            provider = nil
        }
        return (provider, reasoningOptions(for: reasoningMode))
    }

    /// `dictationInput`: the cleanup message sent, set only for dictation cleanup. Leaked
    /// leading `<think>` blocks are dropped then, unless that message itself has a think tag.
    static func decodeContent(from data: Data, dictationInput: String? = nil) throws -> String {
        if let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data),
           let content = decoded.choices.first?.message.content {
            return extractFormattedText(from: content, dictationInput: dictationInput)
        }
        if let decoded = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
            throw ProviderError.http(
                status: decoded.error.code ?? 500,
                body: decoded.error.message
            )
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let choices = json["choices"] as? [[String: Any]],
           let first = choices.first,
           let message = first["message"] as? [String: Any],
           let content = message["content"] as? String {
            return extractFormattedText(from: content, dictationInput: dictationInput)
        }
        throw ProviderError.decodingFailed
    }

    /// Strips leading think blocks only when the sent text has no think tag, the answer starts
    /// with one or more `<think>…</think>` blocks containing no "<", and what follows is
    /// non-empty with no think tag; otherwise the answer is returned untouched.
    static func strippingLeadingThinkBlocks(from response: String, input: String) -> String {
        let tags = ["<think", "</think"]
        func hasTag(_ text: String) -> Bool {
            tags.contains { text.range(of: $0, options: .caseInsensitive) != nil }
        }
        guard !hasTag(input),
              let blocks = response.range(of: #"^\s*(<think>[^<]*</think>\s*)+"#, options: .regularExpression)
        else { return response }
        let answer = response[blocks.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return answer.isEmpty || hasTag(answer) ? response : answer
    }

    static func extractFormattedText(from rawResponse: String, dictationInput: String?) -> String {
        let response = dictationInput.map { strippingLeadingThinkBlocks(from: rawResponse, input: $0) }
            ?? rawResponse
        // Try OUTPUT tag first
        if let o = response.range(of: "<OUTPUT>", options: .caseInsensitive),
           let c = response.range(of: "</OUTPUT>", options: .caseInsensitive) {
            let inner = response[o.upperBound..<c.lowerBound]
            return String(inner).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Fallback to legacy FORMATTED_TEXT tag for backward compatibility
        if let o = response.range(of: "<FORMATTED_TEXT>", options: .caseInsensitive),
           let c = response.range(of: "</FORMATTED_TEXT>", options: .caseInsensitive) {
            let inner = response[o.upperBound..<c.lowerBound]
            return String(inner).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return response
    }
}
