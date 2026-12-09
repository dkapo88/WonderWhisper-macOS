import Foundation
import OSLog

struct OpenRouterHTTPClient {
    let apiKeyProvider: () -> String?
    private let customSession: URLSession?
    private let retryBaseDelay: TimeInterval
    /// Also receives each chat request's network timings (they are always logged).
    private let metricsSink: OpenRouterMetricsCollector.Sink?
    static let log = OSLog(subsystem: AppConfig.bundleIdentifier, category: "OpenRouter")

    init(
        apiKeyProvider: @escaping () -> String?,
        session: URLSession? = nil,
        retryBaseDelay: TimeInterval = 0.5,
        metricsSink: OpenRouterMetricsCollector.Sink? = nil
    ) {
        self.apiKeyProvider = apiKeyProvider
        self.customSession = session
        self.retryBaseDelay = retryBaseDelay
        self.metricsSink = metricsSink
    }

    static let session: URLSession = {
        let cfg = NetworkConfiguration.createConfiguration(timeout: 15, maxConnections: 8)
        // Individual requests still enforce their own timeout. Keep the session-wide resource
        // limit above the longest supported LLM request so it cannot cut a 120-second meeting
        // summary request short.
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    /// Opens the connection a request to `url` will use, ahead of that request (see
    /// `ConnectionPrewarmer`). Only the shared session is warmed: an injected one belongs to
    /// a test or to a caller with its own connections.
    func prewarm(_ url: URL) {
        guard customSession == nil else { return }
        ConnectionPrewarmer.shared.warm(url) { Self.session }
    }

    private func authHeader() throws -> String {
        guard let key = apiKeyProvider(), !key.isEmpty else { throw ProviderError.missingAPIKey }
        return "Bearer \(key)"
    }

    /// Key and app headers; a local model server gets neither.
    private func setGatewayHeaders(on req: inout URLRequest, local: Bool) throws {
        guard !local else { return }
        req.setValue(try authHeader(), forHTTPHeaderField: "Authorization")
        req.setValue(AppConfig.openrouterTitle, forHTTPHeaderField: "X-Title")
        req.setValue(AppConfig.openrouterReferer, forHTTPHeaderField: "Referer")
    }

    // Fetch full model information from OpenRouter
    func fetchModels() async throws -> [OpenRouterModel] {
        var req = URLRequest(url: AppConfig.openrouterModels, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        // Authorization is optional for /models; include if we have a key
        if let key = apiKeyProvider(), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(AppConfig.openrouterTitle, forHTTPHeaderField: "X-Title")
        req.setValue(AppConfig.openrouterReferer, forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ProviderError.networkError("No HTTP response") }
        guard (200...299).contains(http.statusCode) else { throw ProviderError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "<no body>") }
        
        let decoder = JSONDecoder()
        let response = try decoder.decode(OpenRouterModelsResponse.self, from: data)
        return response.data
    }

    /// Vercel AI Gateway catalog, mapped into the same `OpenRouterModel` shape with
    /// `vercel:`-prefixed IDs. `/v1/models` is public and — unlike OpenRouter — rejects a
    /// request carrying an invalid Authorization header, so no key is ever sent here.
    func fetchVercelModels() async throws -> [OpenRouterModel] {
        var req = URLRequest(url: AppConfig.vercelGatewayModels,
                             cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ProviderError.networkError("No HTTP response") }
        guard (200...299).contains(http.statusCode) else {
            throw ProviderError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "<no body>")
        }
        return try JSONDecoder().decode(VercelModelsResponse.self, from: data).asOpenRouterModels
    }

    func fetchTranscriptionModels() async throws -> [OpenRouterModel] {
        guard var components = URLComponents(url: AppConfig.openrouterModels, resolvingAgainstBaseURL: false) else {
            throw ProviderError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "output_modalities", value: "transcription")]
        guard let url = components.url else { throw ProviderError.invalidURL }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        if let key = apiKeyProvider(), !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(AppConfig.openrouterTitle, forHTTPHeaderField: "X-Title")
        req.setValue(AppConfig.openrouterReferer, forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw ProviderError.networkError("No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ProviderError.http(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? "<no body>"
            )
        }

        let response = try JSONDecoder().decode(OpenRouterModelsResponse.self, from: data)
        return response.data
    }

    struct ChatRequest: Encodable {
        struct Message: Encodable {
            struct ContentBlock: Encodable {
                struct ImageURL: Encodable { let url: String; let detail: String? }
                let type: String
                let text: String?
                let image_url: ImageURL?
            }

            enum Content: Encodable {
                case text(String)
                case blocks([ContentBlock])

                func encode(to encoder: Encoder) throws {
                    var container = encoder.singleValueContainer()
                    switch self {
                    case .text(let value):
                        try container.encode(value)
                    case .blocks(let parts):
                        try container.encode(parts)
                    }
                }
            }

            let role: String
            let content: Content

            init(role: String, text: String, attachment: LLMImageAttachment?) {
                self.role = role
                if let attachment {
                    var blocks: [ContentBlock] = []
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        blocks.append(.init(type: "text", text: text, image_url: nil))
                    }
                    let base64 = attachment.data.base64EncodedString()
                    let url = "data:\(attachment.mimeType);base64,\(base64)"
                    let imageURL = ContentBlock.ImageURL(url: url, detail: attachment.detail.rawValue)
                    blocks.append(.init(type: "image_url", text: nil, image_url: imageURL))
                    self.content = .blocks(blocks)
                } else {
                    self.content = .text(text)
                }
            }
        }
        struct ProviderOptions: Encodable { let sort: String }
        struct ReasoningOptions: Encodable {
            static let disabled = ReasoningOptions(effort: "none", enabled: nil, exclude: true)

            let effort: String?
            let enabled: Bool?
            let exclude: Bool?

            init(effort: String? = nil, enabled: Bool? = nil, exclude: Bool? = nil) {
                self.effort = effort
                self.enabled = enabled
                self.exclude = exclude
            }
        }

        let model: String
        let messages: [Message]
        /// Left out of the JSON when nil: newer reasoning models reject any `temperature`.
        let temperature: Double?
        let provider: ProviderOptions?
        let reasoning: ReasoningOptions?
        /// Only set for `streamChat`; left out of the JSON otherwise, so existing requests are
        /// unchanged.
        let stream: Bool?

        init(
            model: String,
            messages: [Message],
            temperature: Double?,
            provider: ProviderOptions?,
            reasoning: ReasoningOptions? = nil,
            stream: Bool? = nil
        ) {
            self.model = model
            self.messages = messages
            self.temperature = temperature
            self.provider = provider
            self.reasoning = reasoning
            self.stream = stream
        }

        func with(temperature: Double?, stream: Bool?) -> ChatRequest {
            ChatRequest(
                model: model,
                messages: messages,
                temperature: temperature,
                provider: provider,
                reasoning: reasoning,
                stream: stream
            )
        }
    }

    /// The request as sent: `temperature` left out when this model already rejected it.
    private func encoded(_ body: ChatRequest, for url: URL) throws -> Data {
        let data = try JSONEncoder().encode(body)
        guard body.temperature != nil,
              ChatTemperatureSupport.rejects(url: url, model: body.model) else { return data }
        return try Self.removingTemperature(from: data)
    }

    /// The same encoded request without `temperature`; every other field is kept as sent.
    static func removingTemperature(from data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        object.removeValue(forKey: "temperature")
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// An HTTP 400 whose body mentions `temperature`, to a request that sent one: retried once
    /// without it. A false positive costs one extra request and then surfaces that one's error.
    private struct TemperatureRejected: Error {}

    private static func checkTemperatureRejection(status: Int, body: Data, request: Data) throws {
        let sent = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any]
        guard status == 400, sent?["temperature"] != nil,
              String(decoding: body, as: UTF8.self).range(of: "temperature", options: .caseInsensitive) != nil
        else { return }
        throw TemperatureRejected()
    }

    // Non-streaming chat. `local`: the model's route is a local server (no key or app headers,
    // no redirects followed).
    func postChat(
        to url: URL, body: ChatRequest, timeout: TimeInterval, local: Bool = false
    ) async throws -> Data {
        let request = try encoded(body, for: url)
        do {
            return try await sendChat(to: url, body: request, timeout: timeout, local: local)
        } catch is TemperatureRejected {
            let data = try await sendChat(
                to: url, body: Self.removingTemperature(from: request), timeout: timeout,
                local: local
            )
            // Remembered only once the request without it has worked.
            ChatTemperatureSupport.markRejected(url: url, model: body.model)
            return data
        }
    }

    private func sendChat(
        to url: URL, body: Data, timeout: TimeInterval, local: Bool
    ) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        try setGatewayHeaders(on: &req, local: local)
        req.httpBody = body
        // The delegate only reads the task's timings; a local one also refuses redirects.
        let metrics = OpenRouterMetricsCollector.delegate(
            kind: .chat, url: url, local: local, sink: metricsSink
        )
        let (data, resp) = try await (customSession ?? Self.session).data(for: req, delegate: metrics)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try Self.checkTemperatureRejection(status: http.statusCode, body: data, request: body)
            throw ProviderError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "<no body>")
        }
        return data
    }

    /// Streaming chat (server-sent events). Yields each piece of the answer's text as it
    /// arrives. Cancelling the consuming task cancels the request.
    func streamChat(to url: URL, body: ChatRequest, timeout: TimeInterval) -> AsyncThrowingStream<String, Error> {
        let streamingBody = body.with(temperature: body.temperature, stream: true)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try encoded(streamingBody, for: url)
                    let bytes: URLSession.AsyncBytes
                    var retried = false
                    do {
                        bytes = try await openStream(to: url, body: request, timeout: timeout)
                    } catch is TemperatureRejected {
                        // Only the HTTP status is retried, before any text has been yielded.
                        retried = true
                        bytes = try await openStream(
                            to: url, body: Self.removingTemperature(from: request), timeout: timeout
                        )
                    }
                    try await OpenRouterStreamParser.relay(bytes.lines) { continuation.yield($0) }
                    // Remembered only once the answer without it has finished.
                    if retried { ChatTemperatureSupport.markRejected(url: url, model: body.model) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Sends the streaming request and returns its body once the status is a success.
    private func openStream(
        to url: URL,
        body: Data,
        timeout: TimeInterval
    ) async throws -> URLSession.AsyncBytes {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        try setGatewayHeaders(on: &req, local: false)
        req.httpBody = body
        let metrics = OpenRouterMetricsCollector.delegate(
            kind: .stream, url: url, local: false, sink: metricsSink
        )
        let (bytes, resp) = try await (customSession ?? Self.session).bytes(for: req, delegate: metrics)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count >= 4_096 { break }
            }
            try Self.checkTemperatureRejection(status: http.statusCode, body: data, request: body)
            throw ProviderError.http(
                status: http.statusCode,
                body: OpenRouterStreamParser.errorMessage(in: data)
            )
        }
        return bytes
    }

    struct TranscriptionRequest: Encodable {
        struct InputAudio: Encodable {
            let data: String
            let format: String
        }

        let input_audio: InputAudio
        let model: String
        let language: String?
        let temperature: Double?
    }

    func postTranscription(to url: URL, body: TranscriptionRequest, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(try authHeader(), forHTTPHeaderField: "Authorization")
        req.setValue(AppConfig.openrouterTitle, forHTTPHeaderField: "X-Title")
        req.setValue(AppConfig.openrouterReferer, forHTTPHeaderField: "Referer")
        req.httpBody = try JSONEncoder().encode(body)

        return try await CloudHTTPRetry.perform(
            request: req,
            session: customSession ?? Self.session,
            spLog: Self.log,
            context: "openrouter-transcription",
            baseDelay: retryBaseDelay
        )
    }

}

/// Parses one line of an OpenAI-compatible server-sent event stream (OpenRouter, Vercel AI
/// Gateway).
enum OpenRouterStreamParser {
    enum Event: Equatable {
        case delta(String)
        /// The chunk carrying `finish_reason`: the answer is complete (with any last text).
        case finished(String)
        case done
        case failure(status: Int, message: String)
        case ignore
    }

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let finish_reason: String?
        }
        struct APIError: Decodable {
            let code: FlexibleCode?
            let message: String?
        }
        let choices: [Choice]?
        let error: APIError?
    }

    /// Error codes arrive as numbers or strings depending on the gateway.
    private struct FlexibleCode: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int.self) {
                value = number
            } else if let text = try? container.decode(String.self) {
                value = Int(text)
            } else {
                value = nil
            }
        }
    }

    /// A stream that closed before `[DONE]` or a `finish_reason`: the answer is truncated.
    enum StreamError: Error, LocalizedError, Equatable {
        case endedEarly

        var errorDescription: String? {
            "The AI provider closed the connection before the answer finished. Try again."
        }
    }

    static func event(for line: String) -> Event {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // Comments (": OPENROUTER PROCESSING") keep the connection alive.
        guard trimmed.hasPrefix("data:") else { return .ignore }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(Chunk.self, from: data) else {
            return .ignore
        }
        if let error = chunk.error {
            return .failure(status: error.code?.value ?? 500, message: error.message ?? "Provider error")
        }
        let choice = chunk.choices?.first
        let text = choice?.delta?.content ?? ""
        if let reason = choice?.finish_reason, !reason.isEmpty {
            if reason == "error" {
                return .failure(status: 502, message: "The provider stopped the answer with an error.")
            }
            return .finished(text)
        }
        guard !text.isEmpty else { return .ignore }
        return .delta(text)
    }

    /// Reads stream lines, handing each delta to `onDelta`. Complete only on `[DONE]` or a
    /// `finish_reason` (some providers close without `[DONE]`); a close before either throws
    /// `StreamError.endedEarly` so a truncated answer is never taken as finished.
    static func relay<Lines: AsyncSequence>(
        _ lines: Lines,
        onDelta: (String) -> Void
    ) async throws where Lines.Element == String {
        var finished = false
        for try await line in lines {
            switch event(for: line) {
            case .delta(let text):
                onDelta(text)
            case .finished(let text):
                if !text.isEmpty { onDelta(text) }
                finished = true
            case .done:
                return
            case .failure(let status, let message):
                throw ProviderError.http(status: status, body: message)
            case .ignore:
                continue
            }
        }
        if !finished { throw StreamError.endedEarly }
    }

    /// A short, readable message from an error body; never the whole body.
    static func errorMessage(in data: Data) -> String {
        if let chunk = try? JSONDecoder().decode(Chunk.self, from: data),
           let message = chunk.error?.message, !message.isEmpty {
            return String(message.prefix(300))
        }
        let text = String(decoding: data.prefix(300), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "<no body>" : text
    }
}
