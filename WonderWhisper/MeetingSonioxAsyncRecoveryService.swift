import AVFoundation
import Foundation

actor MeetingSonioxAsyncRecoveryService {
  enum RecoveryError: LocalizedError {
    case failed(String)
    case http(Int, String)

    var errorDescription: String? {
      switch self {
      case .failed(let message): return message
      case .http(let status, let message): return "Soniox HTTP \(status): \(message)"
      }
    }
  }

  private struct RawSegment: Sendable {
    let filename: String
    let source: MeetingAudioSource
    let index: Int
    let startTime: TimeInterval
  }

  private struct IdentifierResponse: Decodable {
    let id: String
  }

  private struct StatusResponse: Decodable {
    let status: String
    let errorType: String?
    let errorMessage: String?

    enum CodingKeys: String, CodingKey {
      case status
      case errorType = "error_type"
      case errorMessage = "error_message"
    }
  }

  private struct TranscriptResponse: Decodable {
    let tokens: [TranscriptToken]
  }

  private struct TranscriptToken: Decodable {
    let text: String
    let startMs: Int?
    let endMs: Int?
    let speaker: String?

    enum CodingKeys: String, CodingKey {
      case text
      case startMs = "start_ms"
      case endMs = "end_ms"
      case speaker
    }
  }

  static let asyncModel = "stt-async-v6"

  /// The user's vocabulary as saved in Settings, read when a recovery starts.
  struct VocabularySettings: Sendable {
    let customVocabulary: String
    let spellingCorrections: String

    static func current() -> VocabularySettings {
      VocabularySettings(
        customVocabulary: AppConfig.defaults.string(forKey: "vocab.custom") ?? "",
        spellingCorrections: AppConfig.defaults.string(forKey: "vocab.spelling") ?? ""
      )
    }
  }

  private struct CreateRequest: Encodable {
    struct Context: Encodable {
      let terms: [String]
    }

    let model = MeetingSonioxAsyncRecoveryService.asyncModel
    let fileID: String
    let languageHints: [String]?
    let enableSpeakerDiarization: Bool
    let context: Context?

    enum CodingKeys: String, CodingKey {
      case model
      case fileID = "file_id"
      case languageHints = "language_hints"
      case enableSpeakerDiarization = "enable_speaker_diarization"
      case context
    }
  }

  private let apiKeyProvider: @Sendable () -> String?
  private let vocabularyProvider: @Sendable () -> VocabularySettings
  private let languageProvider: @Sendable () -> String?
  private let session: URLSession
  /// Whether `session` was made here (and so must be invalidated here) rather than passed in.
  private let ownsSession: Bool

  init(
    apiKeyProvider: @escaping @Sendable () -> String? = {
      KeychainService().getSecret(forKey: AppConfig.sonioxAPIKeyAlias)
    },
    vocabularyProvider: @escaping @Sendable () -> VocabularySettings = {
      VocabularySettings.current()
    },
    languageProvider: @escaping @Sendable () -> String? = {
      AppConfig.defaults.string(forKey: "transcription.language")
    },
    session: URLSession? = nil
  ) {
    self.apiKeyProvider = apiKeyProvider
    self.vocabularyProvider = vocabularyProvider
    self.languageProvider = languageProvider
    ownsSession = session == nil
    if let session {
      self.session = session
    } else {
      let configuration = NetworkConfiguration.createConfiguration(
        timeout: 300,
        maxConnections: 2
      )
      configuration.timeoutIntervalForResource = 3_600
      self.session = URLSession(configuration: configuration)
    }
  }

  deinit {
    // A session keeps its connection pool (and itself) alive until invalidated; let any
    // recovery still uploading finish, then release it. A passed-in session is the caller's.
    if ownsSession { session.finishTasksAndInvalidate() }
  }

  /// Recovers both sources with Soniox async. `participantNames` (the user, then the
  /// attendees) bias recognition like the live streams: the terms come from the same
  /// builder as the live streams, evaluated once here so both requests share one snapshot.
  func recover(
    sessionDirectory: URL,
    audioFilenames: [String],
    participantNames: [String] = [],
    microphoneGate: MeetingMicrophoneGateSettings = .passThrough
  ) async throws -> [MeetingTranscriptToken] {
    guard let rawKey = apiKeyProvider() else {
      throw RecoveryError.failed("A Soniox API key is required for async recovery.")
    }
    let apiKey = KeychainService.normalizedSecret(rawKey)
    guard !apiKey.isEmpty else {
      throw RecoveryError.failed("A Soniox API key is required for async recovery.")
    }

    let segments = try Self.orderedSegments(audioFilenames: audioFilenames)
    let vocabulary = vocabularyProvider()
    let request = RequestOptions(
      languageHints: Self.languageHint(from: languageProvider()).map { [$0] },
      terms: MeetingTranscriptionService.vocabularyTerms(
        participantNames: participantNames,
        customVocabulary: vocabulary.customVocabulary,
        spellingCorrections: vocabulary.spellingCorrections
      )
    )
    let temporaryDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("WonderWhisper-Soniox-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: temporaryDirectory,
      withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

    let summary = "model=\(Self.asyncModel) terms=\(request.terms.count) "
      + "participants=\(participantNames.count)"
    AppLog.dictation.log("MeetingTranscriptRecovery: Soniox async \(summary, privacy: .public)")
    async let microphoneTokens = recover(
      source: .microphone,
      segments: segments[.microphone] ?? [],
      sessionDirectory: sessionDirectory,
      temporaryDirectory: temporaryDirectory,
      apiKey: apiKey,
      request: request,
      microphoneGate: microphoneGate
    )
    async let systemTokens = recover(
      source: .systemAudio,
      segments: segments[.systemAudio] ?? [],
      sessionDirectory: sessionDirectory,
      temporaryDirectory: temporaryDirectory,
      apiKey: apiKey,
      request: request
    )
    let (microphone, system) = try await (microphoneTokens, systemTokens)
    return MeetingTranscriptFormatter.chronologicalTokens(microphone + system)
  }

  nonisolated static func orderedSegmentFilenames(
    audioFilenames: [String]
  ) throws -> [MeetingAudioSource: [String]] {
    Dictionary(
      uniqueKeysWithValues: try orderedSegments(audioFilenames: audioFilenames).map {
        ($0.key, $0.value.map(\.filename))
      }
    )
  }

  nonisolated static func transcriptTokens(
    from data: Data,
    source: MeetingAudioSource
  ) throws -> [MeetingTranscriptToken] {
    let response = try JSONDecoder().decode(TranscriptResponse.self, from: data)
    var previousEnd: TimeInterval = 0
    return response.tokens.compactMap { token in
      guard !token.text.isEmpty,
            !SonioxStreamingProvider.isControlToken(token.text) else { return nil }
      let start = token.startMs.map { Double($0) / 1_000 } ?? previousEnd
      let end = max(start, token.endMs.map { Double($0) / 1_000 } ?? start)
      previousEnd = end
      return MeetingTranscriptToken(
        source: source,
        startTime: start,
        endTime: end,
        text: token.text,
        speaker: source == .systemAudio ? token.speaker : nil
      )
    }
  }

  /// What every create request of one recovery shares.
  private struct RequestOptions: Sendable {
    let languageHints: [String]?
    let terms: [String]
  }

  private func recover(
    source: MeetingAudioSource,
    segments: [RawSegment],
    sessionDirectory: URL,
    temporaryDirectory: URL,
    apiKey: String,
    request options: RequestOptions,
    microphoneGate: MeetingMicrophoneGateSettings = .passThrough
  ) async throws -> [MeetingTranscriptToken] {
    let wavURL = temporaryDirectory.appendingPathComponent("\(source.filenamePrefix).wav")
    let multipartURL = temporaryDirectory
      .appendingPathComponent("\(source.filenamePrefix).multipart")
    var fileID: String?
    var transcriptionID: String?

    do {
      try concatenate(
        segments: segments,
        sessionDirectory: sessionDirectory,
        outputURL: wavURL,
        microphoneGate: source == .microphone ? microphoneGate : .passThrough
      )
      let boundary = "WonderWhisper-\(UUID().uuidString)"
      try makeMultipartBody(
        audioURL: wavURL,
        outputURL: multipartURL,
        boundary: boundary
      )
      fileID = try await upload(
        bodyURL: multipartURL,
        boundary: boundary,
        apiKey: apiKey
      )
      transcriptionID = try await createTranscription(
        fileID: fileID ?? "",
        diarize: source == .systemAudio,
        options: options,
        apiKey: apiKey
      )
      try await waitUntilComplete(transcriptionID: transcriptionID ?? "", apiKey: apiKey)
      let data = try await request(
        method: "GET",
        path: "transcriptions/\(transcriptionID ?? "")/transcript",
        apiKey: apiKey
      )
      let tokens = try Self.transcriptTokens(from: data, source: source)
      await cleanup(fileID: fileID, transcriptionID: transcriptionID, apiKey: apiKey)
      return tokens
    } catch {
      await cleanup(fileID: fileID, transcriptionID: transcriptionID, apiKey: apiKey)
      throw error
    }
  }

  private nonisolated static func orderedSegments(
    audioFilenames: [String]
  ) throws -> [MeetingAudioSource: [RawSegment]] {
    let parsed = audioFilenames.compactMap { filename -> RawSegment? in
      guard let segment = MeetingTranscriptRecoveryService.segment(
        filename: filename,
        duration: 1
      ), MeetingAudioSource.captureSources.contains(segment.source) else { return nil }
      return RawSegment(
        filename: segment.filename,
        source: segment.source,
        index: segment.index,
        startTime: segment.startTime
      )
    }
    var result: [MeetingAudioSource: [RawSegment]] = [:]
    for source in MeetingAudioSource.captureSources {
      let segments = parsed.filter { $0.source == source }.sorted { $0.index < $1.index }
      guard !segments.isEmpty else {
        throw RecoveryError.failed("Retained \(source.displayName.lowercased()) audio is missing.")
      }
      let expectedIndexes = Array(1...segments.count)
      guard segments.map(\.index) == expectedIndexes else {
        throw RecoveryError.failed(
          "Retained \(source.displayName.lowercased()) audio has missing or duplicate segments."
        )
      }
      result[source] = segments
    }
    return result
  }

  private func concatenate(
    segments: [RawSegment],
    sessionDirectory: URL,
    outputURL: URL,
    microphoneGate: MeetingMicrophoneGateSettings
  ) throws {
    guard let processingFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: 16_000,
      channels: 1,
      interleaved: false
    ) else {
      throw RecoveryError.failed("Could not create the Soniox recovery audio format.")
    }
    let output = try AVAudioFile(
      forWriting: outputURL,
      settings: [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000.0,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false
      ],
      commonFormat: .pcmFormatFloat32,
      interleaved: false
    )

    let gatedWriter = microphoneGate.changesAudio
      ? MeetingMicrophoneGatedWriter(output: output, settings: microphoneGate)
      : nil
    var outputFrames: AVAudioFramePosition = 0
    for segment in segments {
      let targetFrame = AVAudioFramePosition(
        (segment.startTime * processingFormat.sampleRate).rounded()
      )
      while outputFrames < targetFrame {
        let silenceFrameCount = min(16_000, targetFrame - outputFrames)
        guard let silence = AVAudioPCMBuffer(
          pcmFormat: processingFormat,
          frameCapacity: AVAudioFrameCount(silenceFrameCount)
        ) else {
          throw RecoveryError.failed("Could not allocate a Soniox recovery silence buffer.")
        }
        silence.frameLength = AVAudioFrameCount(silenceFrameCount)
        if let channel = silence.floatChannelData?.pointee {
          channel.initialize(repeating: 0, count: Int(silenceFrameCount))
        }
        if let gatedWriter {
          try gatedWriter.write(
            Array(repeating: 0, count: Int(silenceFrameCount)),
            startTime: Double(outputFrames) / processingFormat.sampleRate
          )
        } else {
          try output.write(from: silence)
        }
        outputFrames += silenceFrameCount
      }
      let inputURL = sessionDirectory.appendingPathComponent(segment.filename)
      let input = try AVAudioFile(
        forReading: inputURL,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
      )
      guard input.processingFormat.sampleRate == processingFormat.sampleRate,
            input.processingFormat.channelCount == processingFormat.channelCount else {
        throw RecoveryError.failed("Meeting audio format changed during async recovery.")
      }
      guard let buffer = AVAudioPCMBuffer(
        pcmFormat: processingFormat,
        frameCapacity: 16_000
      ) else {
        throw RecoveryError.failed("Could not allocate a Soniox recovery audio buffer.")
      }
      while input.framePosition < input.length {
        let remaining = min(16_000, input.length - input.framePosition)
        try input.read(into: buffer, frameCount: AVAudioFrameCount(remaining))
        guard buffer.frameLength > 0 else { break }
        if let gatedWriter, let channel = buffer.floatChannelData?.pointee {
          try gatedWriter.write(
            Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))),
            startTime: Double(outputFrames) / processingFormat.sampleRate
          )
        } else {
          try output.write(from: buffer)
        }
        outputFrames += AVAudioFramePosition(buffer.frameLength)
      }
    }
    try gatedWriter?.finish()
  }

  private func makeMultipartBody(
    audioURL: URL,
    outputURL: URL,
    boundary: String
  ) throws {
    guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
      throw RecoveryError.failed("Could not create the Soniox upload body.")
    }
    let output = try FileHandle(forWritingTo: outputURL)
    let input = try FileHandle(forReadingFrom: audioURL)
    defer {
      try? input.close()
      try? output.close()
    }
    let header = "--\(boundary)\r\n"
        + "Content-Disposition: form-data; name=\"file\"; "
        + "filename=\"\(audioURL.lastPathComponent)\"\r\n"
        + "Content-Type: audio/wav\r\n\r\n"
    try output.write(contentsOf: Data(header.utf8))
    while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
      try output.write(contentsOf: chunk)
    }
    try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
  }

  private func upload(
    bodyURL: URL,
    boundary: String,
    apiKey: String
  ) async throws -> String {
    var request = try authorizedRequest(method: "POST", path: "files", apiKey: apiKey)
    request.setValue(
      "multipart/form-data; boundary=\(boundary)",
      forHTTPHeaderField: "Content-Type"
    )
    let (data, response) = try await session.upload(for: request, fromFile: bodyURL)
    try validate(response: response, data: data)
    return try JSONDecoder().decode(IdentifierResponse.self, from: data).id
  }

  private func createTranscription(
    fileID: String,
    diarize: Bool,
    options: RequestOptions,
    apiKey: String
  ) async throws -> String {
    var request = try authorizedRequest(
      method: "POST",
      path: "transcriptions",
      apiKey: apiKey
    )
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(CreateRequest(
      fileID: fileID,
      languageHints: options.languageHints,
      enableSpeakerDiarization: diarize,
      context: options.terms.isEmpty ? nil : CreateRequest.Context(terms: options.terms)
    ))
    let (data, response) = try await session.data(for: request)
    try validate(response: response, data: data)
    return try JSONDecoder().decode(IdentifierResponse.self, from: data).id
  }

  private func waitUntilComplete(transcriptionID: String, apiKey: String) async throws {
    var lastPollingError: Error?
    for _ in 0..<900 {
      let status: StatusResponse
      do {
        let data = try await request(
          method: "GET",
          path: "transcriptions/\(transcriptionID)",
          apiKey: apiKey
        )
        status = try JSONDecoder().decode(StatusResponse.self, from: data)
      } catch {
        if Task.isCancelled { throw CancellationError() }
        if let recoveryError = error as? RecoveryError,
           case .http(let status, _) = recoveryError,
           status != 429,
           !(500...599).contains(status) {
          throw recoveryError
        }
        lastPollingError = error
        try await Task.sleep(nanoseconds: 2_000_000_000)
        continue
      }
      switch status.status.lowercased() {
      case "completed": return
      case "error", "failed":
        throw RecoveryError.failed(
          status.errorMessage ?? status.errorType ?? "Soniox async transcription failed."
        )
      default:
        try await Task.sleep(nanoseconds: 2_000_000_000)
      }
    }
    if let lastPollingError {
      throw RecoveryError.failed(
        "Soniox async status remained unavailable: \(lastPollingError.localizedDescription)"
      )
    }
    throw RecoveryError.failed("Soniox async transcription did not finish within 30 minutes.")
  }

  private func cleanup(
    fileID: String?,
    transcriptionID: String?,
    apiKey: String
  ) async {
    let deleted = await deleteResources(
      fileID: fileID,
      transcriptionID: transcriptionID,
      apiKey: apiKey
    )
    guard !deleted else { return }
    Task { [weak self] in
      await self?.retryCleanup(
        fileID: fileID,
        transcriptionID: transcriptionID,
        apiKey: apiKey
      )
    }
  }

  private func retryCleanup(
    fileID: String?,
    transcriptionID: String?,
    apiKey: String
  ) async {
    for _ in 0..<360 {
      if await transcriptionIsTerminal(transcriptionID, apiKey: apiKey),
         await deleteResources(
           fileID: fileID,
           transcriptionID: transcriptionID,
           apiKey: apiKey
         ) {
        return
      }
      try? await Task.sleep(nanoseconds: 10_000_000_000)
    }
    AppLog.dictation.error("MeetingTranscriptRecovery: Soniox cleanup did not complete")
  }

  private func transcriptionIsTerminal(_ id: String?, apiKey: String) async -> Bool {
    guard let id else { return true }
    do {
      let data = try await request(
        method: "GET",
        path: "transcriptions/\(id)",
        apiKey: apiKey
      )
      let status = try JSONDecoder().decode(StatusResponse.self, from: data)
      return ["completed", "error", "failed"].contains(status.status.lowercased())
    } catch RecoveryError.http(let status, _) where status == 404 {
      return true
    } catch {
      return false
    }
  }

  private func deleteResources(
    fileID: String?,
    transcriptionID: String?,
    apiKey: String
  ) async -> Bool {
    if let transcriptionID {
      let deleted = await delete(
        path: "transcriptions/\(transcriptionID)",
        apiKey: apiKey
      )
      if !deleted { return false }
    }
    guard let fileID else { return true }
    return await delete(path: "files/\(fileID)", apiKey: apiKey)
  }

  private func delete(path: String, apiKey: String) async -> Bool {
    do {
      _ = try await request(method: "DELETE", path: path, apiKey: apiKey)
      return true
    } catch RecoveryError.http(let status, _) where status == 404 {
      return true
    } catch {
      return false
    }
  }

  @discardableResult
  private func request(method: String, path: String, apiKey: String) async throws -> Data {
    let request = try authorizedRequest(method: method, path: path, apiKey: apiKey)
    let (data, response) = try await session.data(for: request)
    try validate(response: response, data: data)
    return data
  }

  private func authorizedRequest(
    method: String,
    path: String,
    apiKey: String
  ) throws -> URLRequest {
    guard let url = URL(string: "https://api.soniox.com/v1/\(path)") else {
      throw RecoveryError.failed("Could not create the Soniox API URL.")
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
  }

  private func validate(response: URLResponse, data: Data) throws {
    guard let http = response as? HTTPURLResponse else {
      throw RecoveryError.failed("Soniox returned no HTTP response.")
    }
    guard (200...299).contains(http.statusCode) else {
      let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
        .flatMap { ($0["message"] ?? $0["error_message"]) as? String }
        ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
      throw RecoveryError.http(http.statusCode, message)
    }
  }

  private nonisolated static func languageHint(from raw: String?) -> String? {
    let value = raw?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    return value.isEmpty || value == "auto" ? nil : value
  }
}
