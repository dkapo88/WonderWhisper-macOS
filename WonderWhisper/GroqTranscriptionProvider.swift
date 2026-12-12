import Foundation
import OSLog
import os.signpost

final class GroqTranscriptionProvider: TranscriptionProvider {
    private let spLog = OSLog(subsystem: AppConfig.bundleIdentifier, category: "GroqFile-SP")
    private let client: MultipartHTTPClient

    init(client: MultipartHTTPClient) {
        self.client = client
    }

    /// Recovery must check credentials before a cached result can bypass authentication.
    var hasAPIKey: Bool {
        guard let key = client.apiKeyProvider() else { return false }
        return !KeychainService.normalizedSecret(key).isEmpty
    }

    struct Response: Decodable {
        let text: String?
    }

    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
        let ext = fileURL.pathExtension.lowercased()
        let apiModel = Self.apiModel(for: settings.model)
        let resolvedLanguage = Self.resolvedLanguage(for: settings)
        let lookupKey = TranscriptionCache.shared.lookupKey(
            for: fileURL,
            provider: "groq",
            model: apiModel,
            language: resolvedLanguage,
            vocabularyTerms: settings.vocabularyTerms,
            context: settings.context
        )
        if let lookupKey, let cached = TranscriptionCache.shared.lookup(lookupKey) {
            return cached
        }
        let fileData = try Data(contentsOf: fileURL)
        // A fresh recording skipped the lookup; its key comes from the bytes just read.
        let cacheKey = lookupKey ?? TranscriptionCache.shared.key(
            for: fileURL,
            data: fileData,
            provider: "groq",
            model: apiModel,
            language: resolvedLanguage,
            vocabularyTerms: settings.vocabularyTerms
        )

        // Groq Whisper accepts FLAC; the cache key above stays on the source WAV.
        let upload = ext == "wav" ? AudioUploadEncoder.upload(forWAV: fileURL, data: fileData) : nil

        return try await transcribeData(
            data: upload?.data ?? fileData,
            filename: upload?.filename ?? fileURL.lastPathComponent,
            mimeType: upload?.mimeType ?? mimeType(for: ext),
            settings: TranscriptionSettings(
                endpoint: settings.endpoint,
                model: apiModel,
                timeout: settings.timeout,
                language: settings.language,
                vocabularyTerms: settings.vocabularyTerms,
                context: settings.context
            ),
            cacheKey: cacheKey
        )
    }
    
    // New primary transcription method that works with Data objects
    func transcribeData(data: Data, filename: String, mimeType: String, settings: TranscriptionSettings, cacheKey: TranscriptionCacheKey? = nil) async throws -> String {
        let file = MultipartHTTPClient.MultipartFile(
            fieldName: "file",
            filename: filename,
            mimeType: mimeType,
            data: data
        )
        var fields: [(String, String)] = [("model", settings.model)]
        if let language = Self.resolvedLanguage(for: settings) {
            fields.append(("language", language))
        }
        fields.append(("temperature", "0"))

        // Signpost around upload+response to measure wall-clock
        let signpostID = OSSignpostID(log: spLog)
        os_signpost(.begin, log: spLog, name: "GroqFileUpload", signpostID: signpostID, "filename=%{public}s model=%{public}s bytes=%{public}lu", filename, settings.model, UInt(data.count))
        AppLog.dictation.log("Groq file upload start model=\(settings.model, privacy: .public) filename=\(filename, privacy: .public) bytes=\(data.count, privacy: .public) mime=\(mimeType, privacy: .public)")
        let t0 = Date()
        let responseData = try await client.postMultipart(
            to: settings.endpoint,
            fields: fields,
            files: [file],
            timeout: settings.timeout,
            context: settings.context
        )
        let dt = Date().timeIntervalSince(t0)
        os_signpost(.end, log: spLog, name: "GroqFileUpload", signpostID: signpostID, "elapsed=%.3f", dt)
        AppLog.dictation.log("Groq file upload response bytes=\(responseData.count, privacy: .public) elapsed=\(dt, format: .fixed(precision: 3), privacy: .public)s")

        if AppConfig.defaults.bool(forKey: "groq.file.debugResponse"),
           let snippet = String(data: responseData.prefix(2048), encoding: .utf8) {
            AppLog.dictation.log("Groq raw response (first 2KB): \(snippet)")
        }
        
        // Many OpenAI-compatible transcription endpoints return {"text": "..."}
        if let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
           let text = json["text"] as? String {
            let filtered = stripGroqThankYouSuffix(text)
            if let key = cacheKey {
                TranscriptionCache.shared.store(key, result: filtered)
            }
            return filtered
        }
        
        // Try strict decoding fallback with a shared decoder
        if let decoded = try? Self.sharedDecoder.decode(Response.self, from: responseData), let t = decoded.text {
            let filtered = stripGroqThankYouSuffix(t)
            if let key = cacheKey {
                TranscriptionCache.shared.store(key, result: filtered)
            }
            return filtered
        }
        
        throw ProviderError.decodingFailed
    }

    static func resolvedLanguage(for settings: TranscriptionSettings) -> String? {
        guard !isAutoLanguage(settings.language) else { return nil }
        if let forced = normalizedLanguage(settings.language) {
            return forced
        }
        if let forced = normalizedLanguage(AppConfig.defaults.string(forKey: "transcription.language")) {
            return forced
        }
        if let lang = Locale.preferredLanguages.first?.split(separator: "-").first {
            return String(lang)
        }
        return nil
    }

    private static func normalizedLanguage(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return nil }
        return trimmed
    }

    private static func isAutoLanguage(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
    }

    private static func apiModel(for storedModel: String) -> String {
        if storedModel == "groq-streaming" {
            return AppConfig.defaultTranscriptionModel
        }
        return storedModel
    }

    // Groq hallucination filter: strip exact trailing "Thank you." if present
    private func stripGroqThankYouSuffix(_ s: String) -> String {
        if s.hasSuffix("Thank you.") { return String(s.dropLast(10)) }
        return s
    }

    private func mimeType(for fileExtension: String) -> String {
        switch fileExtension {
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4" // m4a container
        case "aac": return "audio/aac"
        case "ogg": return "audio/ogg"
        case "caf": return "audio/x-caf"
        default: return "application/octet-stream"
        }
    }

    private static let sharedDecoder: JSONDecoder = {
        let d = JSONDecoder()
        return d
    }()

}

// MARK: - Multipart client profile and URLSession delegate
extension MultipartHTTPClient.Profile {
    static let groq = MultipartHTTPClient.Profile(
        spLog: OSLog(subsystem: AppConfig.bundleIdentifier, category: "Network-SP"),
        telemetry: .requestLog,
        defaultSession: { groqSession },
        retryableURLErrorCodes: transientURLErrorCodes,
        extraHeaders: ["Accept-Encoding": "gzip, deflate, br, lzfse"],
        validateKey: { key in
            guard KeychainService.isPlausibleGroqAPIKey(key) else {
                throw ProviderError.invalidAPIKey("Expected a Groq key beginning with gsk_ and no whitespace.")
            }
        }
    )

    private static let groqSession: URLSession = {
        let cfg = NetworkConfiguration.createConfiguration(timeout: 10, maxConnections: 8)
        cfg.timeoutIntervalForResource = 30
        cfg.connectionProxyDictionary = nil // Direct connections
        return URLSession(configuration: cfg, delegate: GroqURLSessionDelegate.shared, delegateQueue: nil)
    }()
}

final class GroqURLSessionDelegate: NSObject, URLSessionTaskDelegate {
    static let shared = GroqURLSessionDelegate()

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return }
        let proto = tx.networkProtocolName ?? "<unknown>"
        let dns = tx.domainLookupEndDate?.timeIntervalSince(tx.domainLookupStartDate ?? tx.fetchStartDate ?? Date())
        let connect = tx.connectEndDate?.timeIntervalSince(tx.connectStartDate ?? tx.domainLookupEndDate ?? tx.fetchStartDate ?? Date())
        let tls = tx.secureConnectionEndDate?.timeIntervalSince(tx.secureConnectionStartDate ?? tx.connectStartDate ?? tx.fetchStartDate ?? Date())
        let req = tx.request
        let reqId = req.value(forHTTPHeaderField: "X-WW-Request-ID") ?? "?"
        let ctx = req.value(forHTTPHeaderField: "X-WW-Context") ?? "-"
        let ttfb = tx.responseStartDate?.timeIntervalSince(tx.requestStartDate ?? tx.fetchStartDate ?? Date())
        let transfer = tx.responseEndDate?.timeIntervalSince(tx.responseStartDate ?? tx.responseEndDate ?? Date())
        AppLog.network.log("Metrics req=\(reqId) ctx=\(ctx) proto=\(proto) dns=\(dns ?? -1)s connect=\(connect ?? -1)s tls=\(tls ?? -1)s ttfb=\(ttfb ?? -1)s transfer=\(transfer ?? -1)s")
    }
}

extension GroqTranscriptionProvider: TranscriptionConnectionPrewarming {
    func prewarmConnection(settings: TranscriptionSettings) {
        client.prewarm(settings.endpoint)
    }
}
