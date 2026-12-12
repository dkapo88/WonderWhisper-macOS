import Foundation
import OSLog

enum CohereTranscriptionError: LocalizedError, Equatable {
  case recordingTooLong(bytes: Int)

  var errorDescription: String? {
    "This recording is too long for Cohere Transcribe, which accepts up to 25 MB (about "
      + "13 minutes of dictation). It is kept in History: switch engine and reprocess it there."
  }
}

/// Batch transcription through Cohere Transcribe 2 (`cohere-transcribe-2.0` and
/// `cohere-transcribe-2.0-nano`). The API has no streaming, no prompt and no custom
/// vocabulary, so vocabulary terms are never sent. Only the fields in Cohere's API
/// reference are sent (`model`, `language`, `file`); the response is `{"text": ...}`.
final class CohereTranscriptionProvider: TranscriptionProvider {
  private let client: MultipartHTTPClient
  private let maxFileBytes: Int

  /// Cohere's documented limit is 25 MB per request; at 16 kHz mono 16-bit that is about 13 min.
  static let requestLimitBytes = 25_000_000
  /// Room for the boundaries, the `model` and `language` parts and the part headers.
  static let multipartOverheadBytes = 4_096

  init(
    client: MultipartHTTPClient,
    maxFileBytes: Int = CohereTranscriptionProvider.requestLimitBytes
      - CohereTranscriptionProvider.multipartOverheadBytes
  ) {
    self.client = client
    self.maxFileBytes = maxFileBytes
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
    let lookupKey = TranscriptionCache.shared.lookupKey(
      for: fileURL,
      provider: "cohere",
      model: settings.model,
      language: language,
      context: settings.context
    )
    if let key = lookupKey, let cached = TranscriptionCache.shared.lookup(key) {
      return cached
    }

    // Fail before reading or uploading anything the API would reject with 413.
    let bytes = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    guard bytes <= maxFileBytes else {
      AppLog.dictation.log("Cohere transcription skipped: \(bytes, privacy: .public) bytes over limit")
      throw CohereTranscriptionError.recordingTooLong(bytes: bytes)
    }

    let data = try Data(contentsOf: fileURL)
    // A fresh recording skipped the lookup; its key comes from the bytes just read.
    let cacheKey = lookupKey ?? TranscriptionCache.shared.key(
      for: fileURL,
      data: data,
      provider: "cohere",
      model: settings.model,
      language: language
    )
    // Cohere accepts FLAC (audio/flac). The size guard above stays on the source WAV, so the
    // limit users see does not depend on how well a recording compresses.
    let upload = ext == "wav" ? AudioUploadEncoder.upload(forWAV: fileURL, data: data) : nil
    let file = MultipartHTTPClient.MultipartFile(
      fieldName: "file",
      filename: upload?.filename ?? fileURL.lastPathComponent,
      mimeType: upload?.mimeType ?? mimeType,
      data: upload?.data ?? data
    )
    let fields: [(String, String)] = [("model", settings.model), ("language", language)]

    AppLog.dictation.log(
      "Cohere transcription start model=\(settings.model, privacy: .public) bytes=\(file.data.count, privacy: .public) mime=\(file.mimeType, privacy: .public) language=\(language, privacy: .public)"
    )
    let t0 = Date()
    let responseData = try await client.postMultipart(
      to: settings.endpoint,
      fields: fields,
      files: [file],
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

extension MultipartHTTPClient.Profile {
  static let cohere = MultipartHTTPClient.Profile(
    spLog: OSLog(subsystem: AppConfig.bundleIdentifier, category: "Cohere-Network-SP"),
    telemetry: .uploadSignpost("CohereUpload"),
    defaultSession: { cohereSession },
    retryableURLErrorCodes: transientURLErrorCodes
  )

  private static let cohereSession: URLSession = {
    let cfg = NetworkConfiguration.createConfiguration(timeout: 20, maxConnections: 4)
    cfg.timeoutIntervalForResource = 180
    return URLSession(configuration: cfg)
  }()
}

extension CohereTranscriptionProvider: TranscriptionConnectionPrewarming {
  func prewarmConnection(settings: TranscriptionSettings) {
    client.prewarm(settings.endpoint)
  }
}
