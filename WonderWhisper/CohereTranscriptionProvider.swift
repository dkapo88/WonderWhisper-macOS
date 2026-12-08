import Foundation
import OSLog

/// Batch transcription through Cohere Transcribe 2 (`cohere-transcribe-2.0` and
/// `cohere-transcribe-2.0-nano`). The API has no streaming, no prompt and no custom
/// vocabulary, so vocabulary terms are never sent. Only the fields in Cohere's API
/// reference are sent (`model`, `language`, `file`); the response is `{"text": ...}`.
final class CohereTranscriptionProvider: TranscriptionProvider {
  private let client: CohereHTTPClient

  init(client: CohereHTTPClient) {
    self.client = client
  }

  /// Languages Cohere Transcribe 2 accepts as an ISO-639-1 code. Anything else is sent as
  /// `auto`, which the 2.0 models detect.
  static let supportedLanguages: Set<String> = [
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"
  ]

  static let models: Set<String> = [
    AppConfig.cohereTranscribe2Model, AppConfig.cohereTranscribe2NanoModel
  ]

  static func isCohereModel(_ model: String) -> Bool {
    models.contains(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
  }

  struct Response: Decodable {
    let text: String?
  }

  func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
    let ext = fileURL.pathExtension.lowercased()
    guard let mimeType = Self.mimeType(for: ext) else {
      throw ProviderError.networkError("Cohere Transcribe does not support .\(ext) audio")
    }

    let language = Self.language(for: settings)
    let cacheKey = TranscriptionCache.shared.key(
      for: fileURL,
      provider: "cohere",
      model: settings.model,
      language: language,
      preprocessing: false,
      vocabularyTerms: []
    )
    if let key = cacheKey, let cached = TranscriptionCache.shared.lookup(key) {
      return cached
    }

    let data = try Data(contentsOf: fileURL)
    let file = CohereHTTPClient.MultipartFile(
      fieldName: "file",
      filename: fileURL.lastPathComponent,
      mimeType: mimeType,
      data: data
    )
    let fields: [(String, String)] = [("model", settings.model), ("language", language)]

    AppLog.dictation.log(
      "Cohere transcription start model=\(settings.model, privacy: .public) bytes=\(data.count, privacy: .public) language=\(language, privacy: .public)"
    )
    let t0 = Date()
    let responseData = try await client.postMultipart(
      to: settings.endpoint,
      fields: fields,
      file: file,
      timeout: settings.timeout,
      context: settings.context
    )
    let elapsed = Date().timeIntervalSince(t0)
    AppLog.dictation.log(
      "Cohere transcription response bytes=\(responseData.count, privacy: .public) elapsed=\(elapsed, format: .fixed(precision: 3), privacy: .public)s"
    )

    guard let text = try? JSONDecoder().decode(Response.self, from: responseData).text else {
      throw ProviderError.decodingFailed
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let key = cacheKey {
      TranscriptionCache.shared.store(key, result: trimmed)
    }
    return trimmed
  }

  /// The app's language when Cohere supports it, otherwise `auto` (the field is required).
  static func language(for settings: TranscriptionSettings) -> String {
    let candidate = settings.language ?? AppConfig.defaults.string(forKey: "transcription.language")
    let code = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return supportedLanguages.contains(code) ? code : "auto"
  }

  static func mimeType(for fileExtension: String) -> String? {
    switch fileExtension {
    case "wav": return "audio/wav"
    case "flac": return "audio/flac"
    case "mp3", "mpeg", "mpga": return "audio/mpeg"
    case "ogg": return "audio/ogg"
    default: return nil
    }
  }
}
