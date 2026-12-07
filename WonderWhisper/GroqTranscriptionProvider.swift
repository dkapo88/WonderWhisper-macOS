import Foundation
import OSLog
import os.signpost

final class GroqTranscriptionProvider: TranscriptionProvider {
    private let spLog = OSLog(subsystem: AppConfig.bundleIdentifier, category: "GroqFile-SP")
    private let client: GroqHTTPClient

    init(client: GroqHTTPClient) {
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

    /// Whisper prompt limit is 224 tokens; 896 UTF-8 bytes stays comfortably under that ceiling.
    static let maxPromptUTF8Bytes = 896

    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
        let ext = fileURL.pathExtension.lowercased()
        let apiModel = Self.apiModel(for: settings.model)
        let resolvedLanguage = Self.resolvedLanguage(for: settings)
        let cacheKey = TranscriptionCache.shared.key(
            for: fileURL,
            provider: "groq",
            model: apiModel,
            language: resolvedLanguage,
            preprocessing: false,
            vocabularyTerms: settings.vocabularyTerms
        )
        if let cacheKey, let cached = TranscriptionCache.shared.lookup(cacheKey) {
            return cached
        }
        let upload = try AudioUploadEncoder.prepareUpload(
            fileURL: fileURL,
            originalMimeType: mimeType(for: ext)
        )

        return try await transcribeData(
            data: upload.data,
            filename: upload.filename,
            mimeType: upload.mimeType,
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
        let file = GroqHTTPClient.MultipartFile(
            fieldName: "file",
            filename: filename,
            mimeType: mimeType,
            data: data
        )
        var fields: [String: String] = ["model": settings.model]
        if let language = Self.resolvedLanguage(for: settings) {
            fields["language"] = language
        }
        if let prompt = Self.vocabularyPrompt(from: settings.vocabularyTerms) {
            fields["prompt"] = prompt
        }
        fields["temperature"] = "0"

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

    static func vocabularyPrompt(from terms: [String], maxUTF8Bytes: Int = maxPromptUTF8Bytes) -> String? {
        var result = ""
        var seen: Set<String> = []
        for raw in terms {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            guard seen.insert(term.lowercased()).inserted else { continue }
            let candidate = result.isEmpty ? term : "\(result), \(term)"
            if candidate.utf8.count > maxUTF8Bytes {
                break
            }
            result = candidate
        }
        return result.isEmpty ? nil : result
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
