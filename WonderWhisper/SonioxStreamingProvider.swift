import Foundation
import AVFoundation
import OSLog

struct SonioxRealtimeToken: Equatable, Sendable {
  let text: String
  let startMs: Int?
  let endMs: Int?
  let isFinal: Bool
  let speaker: String?
}

/// SonioxStreamingProvider implements real-time streaming transcription via Soniox WebSocket API.
/// Unlike batch providers, this streams audio in real-time and receives preview/final tokens continuously.
///
/// Key behavior:
/// - Connects to wss://stt-rt.soniox.com/transcribe-websocket with the key in the
///   `Authorization: Bearer` header (Soniox refuses a key sent only in the start message
///   from 15 January 2027)
/// - Sends PCM16 audio as binary frames
/// - Receives token-by-token results with is_final flag
/// - On stop: finalizes immediately, then briefly waits for catch-up tokens
/// - Supports vocabulary terms via context.terms
/// - Supports language hints for improved accuracy
actor SonioxStreamingProvider: TranscriptionProvider {
  struct RealtimeOptions: Sendable {
    let enableEndpointDetection: Bool
    let maxEndpointDelayMs: Int?
    let enableSpeakerDiarization: Bool
    let waitForFinished: Bool
    let finalizationWaitMs: Int

    init(
      enableEndpointDetection: Bool = true,
      maxEndpointDelayMs: Int? = nil,
      enableSpeakerDiarization: Bool = false,
      waitForFinished: Bool = false,
      finalizationWaitMs: Int = 1_800
    ) {
      self.enableEndpointDetection = enableEndpointDetection
      self.maxEndpointDelayMs = maxEndpointDelayMs
      self.enableSpeakerDiarization = enableSpeakerDiarization
      self.waitForFinished = waitForFinished
      self.finalizationWaitMs = finalizationWaitMs
    }

    /// Dictation: endpoint detection on, no diarization, short finalize wait.
    static let dictation = RealtimeOptions()

    /// The microphone side of a meeting: always the user, so never diarized.
    static let meeting = RealtimeOptions(
      enableEndpointDetection: true,
      maxEndpointDelayMs: 1_500,
      enableSpeakerDiarization: false,
      waitForFinished: true,
      finalizationWaitMs: 15_000
    )

    /// The call side of a meeting: the one stream whose voices are told apart.
    static let remoteMeeting = RealtimeOptions(
      enableEndpointDetection: true,
      maxEndpointDelayMs: 1_500,
      enableSpeakerDiarization: true,
      waitForFinished: true,
      finalizationWaitMs: 15_000
    )
  }

  static let defaultRealtimeModel = "stt-rt-v6"
  static let realtimeURL = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")
  private static let verboseLoggingDefaultsKey = "soniox.debugMessages"
  private static let previewUpdateInterval: TimeInterval = 0.05
  /// Keepalive is only required during silence (Soniox idle timeout is 20 s).
  private static let keepaliveIdleSeconds: TimeInterval = 12.0
  /// Shared ephemeral session preserves DNS cache and TLS 1.3 session tickets across sessions
  /// without disk cache or cookie overhead.
  private static let sharedSession: URLSession = {
    let config = NetworkConfiguration.createConfiguration(timeout: 60, maxConnections: 8)
    // Soniox supports five-hour streams. Keep URLSession from imposing its old
    // five-minute resource timeout during long meetings.
    config.timeoutIntervalForResource = 18_600
    return URLSession(configuration: config, delegate: SonioxSessionDelegate.shared, delegateQueue: nil)
  }()

  private let apiKeyProvider: () -> String?
  private let vocabularyProvider: () -> String?
  /// Exact context terms (meetings). When set, sent verbatim instead of splitting
  /// `vocabularyProvider` on commas, so a term that contains a comma survives.
  private let contextTerms: [String]?
  private let languageProvider: () -> String?
  private let realtimeOptions: RealtimeOptions
  /// The real-time endpoint; tests point it at a local server to capture the handshake.
  private let endpoint: URL?
  private nonisolated let audioChunkSource = SonioxStreamingAudioChunkSource()

  private var webSocketTask: URLSessionWebSocketTask?

  // Streaming state
  private var activeSessionID: UUID?
  private var isStreaming: Bool = false
  private var isEnding: Bool = false
  private var isConfigSent: Bool = false  // Track if config has been sent (audio must wait)
  private var isServerFinished: Bool = false // Track if server signaled end of stream
  private var didReceiveFinished: Bool = false
  private var streamFailureMessage: String?
  private var pendingAudioBuffer: [Data] = []  // Buffer audio until config is sent
  private var accumulator = SonioxTokenAccumulator()
  private var finishWaiters: [CheckedContinuation<Void, Never>] = []
  private var verboseLoggingCached: Bool = false
  private var lastWireActivityUptime: TimeInterval = 0

  // Audio progress tracking for diagnostics
  private var lastTotalAudioProcMs: Int = 0  // Last reported total_audio_proc_ms from server

  // Audio format - dynamically set based on actual input
  private var inputSampleRate: Double = 16_000 // Default to 16k, but will be updated

  // Configuration - use the active V6 realtime model per Soniox documentation.
  private var currentModel: String = SonioxStreamingProvider.defaultRealtimeModel
  private var settingsLanguage: String?
  private var settingsVocabularyTerms: [String]?

  // Callback for live transcript updates
  private var onPreviewUpdate: ((String) -> Void)?
  private var onFinalTokens: (@Sendable ([SonioxRealtimeToken]) async -> Void)?
  private var onNonFinalTokens: (@Sendable ([SonioxRealtimeToken]) async -> Void)?
  private var onStreamError: (@Sendable (String) async -> Void)?
  private var lastStreamError: (message: String, date: Date)?
  private var lastPreviewUpdateTime: TimeInterval = 0
  private var lastTokenMessageTime: Date?

  // Keepalive timer to prevent WebSocket timeout during silence
  private var keepaliveTask: Task<Void, Never>?
  private var startupTask: Task<Void, Never>?
  private var sendTask: Task<Void, Never>?

  init(apiKeyProvider: @escaping () -> String?,
       vocabularyProvider: @escaping () -> String? = { nil },
       contextTerms: [String]? = nil,
       languageProvider: @escaping () -> String? = { nil },
       realtimeOptions: RealtimeOptions = RealtimeOptions(),
       endpoint: URL? = SonioxStreamingProvider.realtimeURL) {
    self.apiKeyProvider = apiKeyProvider
    self.vocabularyProvider = vocabularyProvider
    self.contextTerms = contextTerms
    self.languageProvider = languageProvider
    self.realtimeOptions = realtimeOptions
    self.endpoint = endpoint
  }

  // MARK: - TranscriptionProvider (file-based fallback)

  nonisolated func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
    // For file-based transcription, we don't use streaming - just return empty
    // The streaming interface should be used instead
    throw ProviderError.notImplemented
  }

  // MARK: - Streaming Interface

  func setOnPreviewUpdate(_ callback: @escaping (String) -> Void) {
    self.onPreviewUpdate = callback
  }

  func setOnFinalTokens(
    _ callback: @escaping @Sendable ([SonioxRealtimeToken]) async -> Void
  ) {
    onFinalTokens = callback
  }

  func setOnNonFinalTokens(
    _ callback: @escaping @Sendable ([SonioxRealtimeToken]) async -> Void
  ) {
    onNonFinalTokens = callback
  }

  func setOnStreamError(
    _ callback: @escaping @Sendable (String) async -> Void
  ) {
    onStreamError = callback
  }

  /// Update model, language override and vocabulary terms for the next streaming session.
  func updateSettings(_ settings: TranscriptionSettings) {
    currentModel = Self.apiModel(for: settings.model)
    settingsLanguage = settings.language
    let normalizedTerms = settings.vocabularyTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && $0.count <= VoiceVocabularyKeyterms.maxCharactersPerTerm }
    settingsVocabularyTerms = normalizedTerms.isEmpty
      ? nil
      : Array(normalizedTerms.prefix(VoiceVocabularyKeyterms.maxTerms))
    AppLog.dictation.log("SonioxStreaming: Settings updated - model: \(self.currentModel, privacy: .public)")
  }

  /// Set the actual input sample rate from the audio recorder
  /// Must be called before beginRealtime() or feedPCM16()
  func setInputSampleRate(_ rate: Double) {
    inputSampleRate = rate
    AppLog.dictation.log("SonioxStreaming: Input sample rate set to \(rate) Hz")
  }

  /// Begin a streaming transcription session
  func beginRealtime() async throws {
    guard let rawKey = apiKeyProvider() else { throw ProviderError.missingAPIKey }
    let apiKey = KeychainService.normalizedSecret(rawKey)
    guard !apiKey.isEmpty else { throw ProviderError.missingAPIKey }
    let start = try startRequest(apiKey: apiKey)

    // Clean up any existing session
    if isStreaming {
      AppLog.dictation.log("SonioxStreaming: Cleaning up existing session")
      stopKeepaliveTimer()
      _ = try? await endRealtime()
      try? await Task.sleep(nanoseconds: 100_000_000)
    }

    AppLog.dictation.log("SonioxStreaming: Beginning real-time session")

    // Reset state
    startupTask?.cancel()
    startupTask = nil
    sendTask?.cancel()
    sendTask = nil
    accumulator.reset()
    await onNonFinalTokens?([])
    onPreviewUpdate?("")
    pendingAudioBuffer.removeAll(keepingCapacity: true)
    totalBytesSent = 0
    lastLogTime = Date()
    firstAudioSent = false
    isConfigSent = false
    isServerFinished = false
    didReceiveFinished = false
    streamFailureMessage = nil
    lastTotalAudioProcMs = 0
    lastPreviewUpdateTime = 0
    lastTokenMessageTime = nil
    lastStreamError = nil
    verboseLoggingCached = AppConfig.defaults.bool(forKey: Self.verboseLoggingDefaultsKey)
    lastWireActivityUptime = DictationClock.now()
    resumeFinishWaiters()
    let sessionID = UUID()
    activeSessionID = sessionID
    isStreaming = true
    isEnding = false
    let audioStream = audioChunkSource.startSession()
    sendTask = Task { [weak self] in
      guard let self else { return }
      for await chunk in audioStream {
        await self.sendQueuedPCM16(chunk)
      }
    }

    // Connect to Soniox WebSocket on the shared ephemeral URLSession.
    // The key travels in the Authorization header only.
    let task = Self.sharedSession.webSocketTask(with: start.request)
    webSocketTask = task

    // Start connection - messages sent before open are queued by URLSession
    task.resume()

    AppLog.dictation.log("SonioxStreaming: WebSocket task started (optimistic connection)")

    // Start receiving messages immediately (this will handle the open event implicitly via messages)
    Task { [weak self] in
      guard let self = self else { return }
      await self.receiveMessages(from: task, sessionID: sessionID)
    }

    // Configure in the background so the audio tap can start immediately and buffer
    // the first words while URLSession opens the WebSocket.
    startupTask = Task { [weak self] in
      guard let self else { return }
      await self.finishStartup(startMessage: start.message, task: task, sessionID: sessionID)
    }
    AppLog.dictation.log("SonioxStreaming: Session accepting audio while configuration completes")
  }

  // Track bytes sent for logging
  private var totalBytesSent: Int = 0
  private var lastLogTime: Date = Date()
  private var firstAudioSent: Bool = false

  nonisolated func enqueuePCM16(_ data: Data) {
    switch audioChunkSource.send(data) {
    case .enqueued:
      break
    case .dropped:
      Task { [weak self] in
        await self?.reportStreamError(
          "Soniox audio queue overflowed; some audio must be recovered from the saved CAF."
        )
      }
    case .terminated:
      Task { [weak self] in
        await self?.reportStreamError("Soniox audio queue closed before recording ended.")
      }
    }
  }

  /// Feed PCM16 audio data to the streaming session
  func feedPCM16(_ data: Data) async throws {
    await sendQueuedPCM16(data)
  }

  private func sendQueuedPCM16(_ data: Data) async {
    guard isStreaming else { return }
    guard !data.isEmpty else { return }

    // If config hasn't been sent yet, buffer the audio
    // Soniox requires the text config message BEFORE any binary audio
    if !isConfigSent {
      pendingAudioBuffer.append(data)
      if pendingAudioBuffer.count > 6_000 {
        pendingAudioBuffer.removeFirst(500)
        await reportStreamError(
          "Soniox startup buffering fell behind; some earliest audio was dropped."
        )
      }
      if pendingAudioBuffer.count == 1 {
        AppLog.dictation.log("SonioxStreaming: Buffering audio until config is sent...")
      }
      return
    }

    guard let task = webSocketTask else {
      AppLog.dictation.log("SonioxStreaming: feedPCM16 skipped - no WebSocket task")
      return
    }

    // Send as binary WebSocket frame
    let message = URLSessionWebSocketTask.Message.data(data)
    do {
      try await task.send(message)
      totalBytesSent += data.count
      lastWireActivityUptime = DictationClock.now()

      // Log first audio chunk for debugging
      if !firstAudioSent {
        firstAudioSent = true
        AppLog.dictation.log("SonioxStreaming: First audio chunk sent (\(data.count) bytes)")
      }

      // Log every second to avoid spam
      let now = Date()
      if now.timeIntervalSince(lastLogTime) >= 1.0 {
        let bytesPerSec = inputSampleRate * 2.0 // 16-bit = 2 bytes/sample
        let durationSec = Double(totalBytesSent) / bytesPerSec
        AppLog.dictation.log("SonioxStreaming: Sent \(self.totalBytesSent) bytes total (~\(String(format: "%.1f", durationSec))s of audio)")
        lastLogTime = now
      }
    } catch {
      AppLog.dictation.error("SonioxStreaming: Failed to send audio: \(error.localizedDescription)")
      markStreamFailed(error.localizedDescription)
      await reportStreamError(error.localizedDescription)
    }
  }

  /// End the streaming session and return the transcript.
  /// Sends end-of-audio immediately and waits via an event-driven continuation for Soniox's
  /// `finished` signal (bounded by `finalizationWaitMs`), avoiding synthetic silence padding
  /// and polling sleeps.
  func endRealtime() async throws -> String {
    guard isStreaming else {
      AppLog.dictation.log("SonioxStreaming: Not streaming, returning empty")
      return ""
    }

    AppLog.dictation.log("SonioxStreaming: Ending session - finalizing stream")
    isEnding = true
    let endingKeepaliveTask = keepaliveTask
    keepaliveTask = nil
    endingKeepaliveTask?.cancel()
    audioChunkSource.finish()
    await sendTask?.value
    sendTask = nil
    await startupTask?.value
    startupTask = nil
    await endingKeepaliveTask?.value

    // If a mid-stream transport or server error already ended the session before completion,
    // fail fast so DictationController triggers its backup-WAV recovery instead of returning
    // silently truncated text.
    if let failure = streamFailureMessage, !didReceiveFinished {
      closeTransport()
      accumulator.reset()
      await onNonFinalTokens?([])
      throw ProviderError.networkError(failure)
    }

    // Calculate how much audio we sent (in milliseconds)
    let bytesPerMs = inputSampleRate * 2.0 / 1000.0  // 16-bit = 2 bytes/sample
    let audioSentMs = Int(Double(totalBytesSent) / bytesPerMs)
    AppLog.dictation.log("SonioxStreaming: Audio sent: \(audioSentMs)ms, server processed: \(self.lastTotalAudioProcMs)ms")

    // Signal end of audio with an empty text frame. Soniox immediately finalises all buffered
    // tokens and replies with `{"finished": true}`. Empty text is used because URLSession may
    // drop a zero-byte binary Data frame on the wire.
    if let task = webSocketTask, !isServerFinished {
      do {
        try await task.send(.string(""))
        lastWireActivityUptime = DictationClock.now()
      } catch {
        let message = "Soniox could not send the final audio frame: \(error.localizedDescription)"
        markStreamFailed(message)
        await reportStreamError(message)
        closeTransport()
        accumulator.reset()
        await onNonFinalTokens?([])
        throw ProviderError.networkError(message)
      }
    }

    if !isServerFinished, webSocketTask != nil, isStreaming {
      await waitForServerFinish(timeoutMs: realtimeOptions.finalizationWaitMs)
    }

    if let failure = streamFailureMessage, !didReceiveFinished {
      closeTransport()
      accumulator.reset()
      await onNonFinalTokens?([])
      throw ProviderError.networkError(failure)
    }

    if realtimeOptions.waitForFinished, !didReceiveFinished {
      let message = "Soniox did not confirm the completed transcript within "
        + "\(realtimeOptions.finalizationWaitMs / 1_000) seconds."
      await reportStreamError(message)
      closeTransport()
      accumulator.reset()
      await onNonFinalTokens?([])
      throw ProviderError.networkError(message)
    }

    let finalProcMs = lastTotalAudioProcMs
    AppLog.dictation.log("SonioxStreaming: Processing complete - sent: \(audioSentMs)ms, processed: \(finalProcMs)ms")

    closeTransport()

    // Get the accumulated transcript (final + any provisional tail if timeout hit)
    let transcript = accumulator.getPreviewTranscript()
    accumulator.reset()
    await onNonFinalTokens?([])

    AppLog.dictation.log("SonioxStreaming: Session ended, transcript length: \(transcript.count)")
    return transcript
  }

  /// Abort streaming session immediately without processing
  func abort() async {
    isStreaming = false
    isEnding = false
    isServerFinished = true

    stopKeepaliveTimer()
    audioChunkSource.finish()
    startupTask?.cancel()
    startupTask = nil
    sendTask?.cancel()
    sendTask = nil
    webSocketTask?.cancel(with: .normalClosure, reason: nil)
    webSocketTask = nil
    resumeFinishWaiters()

    accumulator.reset()
    await onNonFinalTokens?([])
    pendingAudioBuffer.removeAll(keepingCapacity: false)
    lastTokenMessageTime = nil
    lastStreamError = nil
    streamFailureMessage = nil
    didReceiveFinished = false
    activeSessionID = nil
  }

  // MARK: - Keepalive Timer

  private func startKeepaliveTimer(for task: URLSessionWebSocketTask, sessionID: UUID) {
    stopKeepaliveTimer()
    keepaliveTask = Task {
      while !Task.isCancelled && isStreaming {
        let idleFor = DictationClock.now() - lastWireActivityUptime
        let sleepSeconds = max(1.0, Self.keepaliveIdleSeconds - idleFor)
        do {
          try await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
        } catch {
          break
        }
        guard !Task.isCancelled,
              isActiveSession(sessionID, task: task) else { break }

        // Only send keepalive when no audio/control frame has travelled recently.
        guard DictationClock.now() - lastWireActivityUptime >= Self.keepaliveIdleSeconds - 0.5 else {
          continue
        }

        let message = URLSessionWebSocketTask.Message.string(#"{"type":"keepalive"}"#)
        do {
          try await task.send(message)
          lastWireActivityUptime = DictationClock.now()
          AppLog.dictation.log("SonioxStreaming: Sent keepalive")
        } catch {
          let errMsg = "Soniox keepalive failed: \(error.localizedDescription)"
          markStreamFailed(errMsg)
          await reportStreamError(errMsg)
          break
        }
      }
    }
  }

  private func stopKeepaliveTimer() {
    keepaliveTask?.cancel()
    keepaliveTask = nil
  }

  private func closeTransport() {
    isStreaming = false
    isEnding = false
    activeSessionID = nil
    webSocketTask?.cancel(with: .normalClosure, reason: nil)
    webSocketTask = nil
    resumeFinishWaiters()
  }

  private func markStreamFailed(_ message: String) {
    if streamFailureMessage == nil {
      streamFailureMessage = message
    }
    isServerFinished = true
    resumeFinishWaiters()
  }

  private func waitForServerFinish(timeoutMs: Int) async {
    guard !isServerFinished else { return }
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutMs)) * 1_000_000)
      guard !Task.isCancelled else { return }
      await self?.wakeFinishWaitersOnTimeout(timeoutMs: timeoutMs)
    }
    defer { timeoutTask.cancel() }
    await withCheckedContinuation { continuation in
      if isServerFinished {
        continuation.resume()
      } else {
        finishWaiters.append(continuation)
      }
    }
  }

  private func wakeFinishWaitersOnTimeout(timeoutMs: Int) {
    guard !isServerFinished else { return }
    AppLog.dictation.log("SonioxStreaming: Timeout waiting for server finished signal (waited \(timeoutMs)ms)")
    resumeFinishWaiters()
  }

  private func resumeFinishWaiters() {
    guard !finishWaiters.isEmpty else { return }
    let waiters = finishWaiters
    finishWaiters.removeAll(keepingCapacity: true)
    for waiter in waiters {
      waiter.resume()
    }
  }

  // MARK: - Private Methods

  static func apiModel(for storedModel: String) -> String {
    let trimmed = storedModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = trimmed.lowercased()
    if trimmed.isEmpty
      || normalized == "soniox-streaming"
      || normalized == "stt-rt-v3"
      || normalized == "stt-rt-v4"
      || normalized == "stt-rt-v5" {
      return defaultRealtimeModel
    }
    return trimmed
  }

  nonisolated static func realtimeTokens(from text: String) -> [SonioxRealtimeToken] {
    guard let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return []
    }
    return realtimeTokens(from: json)
  }

  nonisolated static func serverError(from text: String) -> String? {
    guard let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    return serverError(from: json)
  }

  private nonisolated static func realtimeTokens(
    from json: [String: Any]
  ) -> [SonioxRealtimeToken] {
    guard let tokens = json["tokens"] as? [[String: Any]] else { return [] }
    return tokens.compactMap { token in
      guard let text = token["text"] as? String else { return nil }
      return SonioxRealtimeToken(
        text: text,
        startMs: (token["start_ms"] as? NSNumber)?.intValue,
        endMs: (token["end_ms"] as? NSNumber)?.intValue,
        isFinal: token["is_final"] as? Bool ?? false,
        speaker: token["speaker"] as? String
      )
    }
  }

  nonisolated static func isControlToken(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == "<fin>" || trimmed == "<end>"
  }

  private nonisolated static func serverError(from json: [String: Any]) -> String? {
    if let error = json["error"] as? String { return error }
    if let error = json["error"] as? [String: Any],
       let message = error["message"] as? String {
      return message
    }
    if let message = json["error_message"] as? String {
      let type = json["error_type"] as? String
      let code = (json["error_code"] as? NSNumber)?.intValue
      let prefix = [code.map(String.init), type]
        .compactMap { $0 }
        .joined(separator: " ")
      return prefix.isEmpty ? message : "\(prefix): \(message)"
    }
    if let status = json["status"] as? String, status != "ok" {
      return "Soniox status: \(status)"
    }
    return nil
  }

  private var shouldLogVerboseMessages: Bool {
    verboseLoggingCached
  }

  private func reportStreamError(_ message: String) async {
    let now = Date()
    if let lastStreamError,
       lastStreamError.message == message,
       now.timeIntervalSince(lastStreamError.date) < 5 {
      return
    }
    lastStreamError = (message, now)
    onPreviewUpdate?("[Error: \(message)]")
    await onNonFinalTokens?([])
    await onStreamError?(message)
  }

  private func finishStartup(
    startMessage: String,
    task: URLSessionWebSocketTask,
    sessionID: UUID
  ) async {
    do {
      try await sendConfiguration(startMessage)
      guard isActiveSession(sessionID, task: task) else { return }
      if !isEnding {
        startKeepaliveTimer(for: task, sessionID: sessionID)
      }
      AppLog.dictation.log("SonioxStreaming: Session initialized")
    } catch {
      if isActiveSession(sessionID, task: task) {
        AppLog.dictation.error("SonioxStreaming: Startup failed: \(error.localizedDescription)")
        markStreamFailed(error.localizedDescription)
        await reportStreamError(error.localizedDescription)
      }
    }
  }

  private func isActiveSession(_ sessionID: UUID, task: URLSessionWebSocketTask) -> Bool {
    isStreaming && activeSessionID == sessionID && webSocketTask === task
  }

  struct StartRequest {
    /// The WebSocket upgrade request, with the key in the `Authorization` header.
    let request: URLRequest
    /// The JSON start message. It carries no key, so it is safe to log as is.
    let message: String
  }

  /// The connection request and start message this provider sends for its next session.
  /// `beginRealtime` sends exactly this, so tests can inspect what goes on the wire.
  func startRequest(apiKey: String) throws -> StartRequest {
    let request = try Self.connectionRequest(apiKey: apiKey, url: endpoint)
    let resolvedTerms = contextTerms
      ?? settingsVocabularyTerms
      ?? Self.terms(fromCommaSeparated: vocabularyProvider())
    let config = Self.startConfiguration(
      model: currentModel,
      sampleRate: inputSampleRate,
      language: settingsLanguage ?? languageProvider(),
      options: realtimeOptions,
      terms: resolvedTerms
    )
    guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
          let message = String(data: data, encoding: .utf8) else {
      throw ProviderError.decodingFailed
    }
    return StartRequest(request: request, message: message)
  }

  nonisolated static func connectionRequest(
    apiKey: String,
    url: URL? = realtimeURL
  ) throws -> URLRequest {
    guard let url else { throw ProviderError.invalidURL }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    return request
  }

  nonisolated static func terms(fromCommaSeparated vocabulary: String?) -> [String] {
    VoiceVocabularyKeyterms.terms(customVocabulary: vocabulary ?? "", spellingCorrections: "")
  }

  /// The start message per the Soniox WebSocket API docs. The key is not part of it.
  nonisolated static func startConfiguration(
    model: String,
    sampleRate: Double,
    language rawLanguage: String?,
    options: RealtimeOptions,
    terms: [String]
  ) -> [String: Any] {
    var config: [String: Any] = [
      "model": model,
      "audio_format": "pcm_s16le",  // 16-bit signed little-endian PCM
      "sample_rate": Int(sampleRate),  // Use actual input sample rate!
      "num_channels": 1  // Mono audio (not num_audio_channels)
    ]

    // Add language hints if available. Leave hints unset for explicit auto-detect mode.
    let language = rawLanguage?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if let language, !language.isEmpty, language != "auto" {
      // Soniox expects an array of language codes
      config["language_hints"] = [language]
    }
    // Language identification stays on in both cases so a switch of language is followed.
    config["enable_language_identification"] = true

    config["enable_endpoint_detection"] = options.enableEndpointDetection
    if let maxEndpointDelayMs = options.maxEndpointDelayMs {
      config["max_endpoint_delay_ms"] = maxEndpointDelayMs
    }
    config["enable_speaker_diarization"] = options.enableSpeakerDiarization

    if !terms.isEmpty {
      config["context"] = ["terms": terms]
    }
    return config
  }

  private func sendConfiguration(_ jsonString: String) async throws {
    guard let task = webSocketTask else { return }

    AppLog.dictation.log("SonioxStreaming: Sending config: \(jsonString, privacy: .public)")
    let message = URLSessionWebSocketTask.Message.string(jsonString)
    try await task.send(message)
    lastWireActivityUptime = DictationClock.now()

    AppLog.dictation.log("SonioxStreaming: Configuration sent successfully")

    // Flush every buffered frame successfully before allowing direct sends. New frames can
    // arrive while each WebSocket send suspends, so drain snapshots until the actor queue is empty.
    while !pendingAudioBuffer.isEmpty {
      let buffered = pendingAudioBuffer
      pendingAudioBuffer.removeAll(keepingCapacity: true)
      AppLog.dictation.log(
        "SonioxStreaming: Flushing \(buffered.count) buffered audio chunks"
      )
      for (index, audioData) in buffered.enumerated() {
        do {
          try await task.send(.data(audioData))
          totalBytesSent += audioData.count
          lastWireActivityUptime = DictationClock.now()
        } catch {
          pendingAudioBuffer = Array(buffered[index...]) + pendingAudioBuffer
          throw error
        }
      }
    }
    isConfigSent = true
  }

  private func receiveMessages(from task: URLSessionWebSocketTask, sessionID: UUID) async {
    while isActiveSession(sessionID, task: task) {
      do {
        let message = try await task.receive()
        switch message {
        case .string(let text):
          await handleTextMessage(text, sessionID: sessionID, task: task)
        case .data(let data):
          if let text = String(data: data, encoding: .utf8) {
            await handleTextMessage(text, sessionID: sessionID, task: task)
          }
        @unknown default:
          break
        }
      } catch {
        if isActiveSession(sessionID, task: task), !isServerFinished {
          AppLog.dictation.error("SonioxStreaming: Receive error: \(error.localizedDescription)")
          // The socket is gone; unblock endRealtime immediately instead of
          // spinning the full timeout, so the pipeline falls back to file transcription fast.
          markStreamFailed(error.localizedDescription)
          await reportStreamError(error.localizedDescription)
        }
        break
      }
    }
  }

  private func handleTextMessage(_ text: String,
                                 sessionID: UUID,
                                 task: URLSessionWebSocketTask) async {
    guard isActiveSession(sessionID, task: task) else { return }

    if shouldLogVerboseMessages {
      let truncated = text.count > 500 ? String(text.prefix(500)) + "..." : text
      AppLog.dictation.log("SonioxStreaming: Received message: \(truncated, privacy: .public)")
    }

    guard let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      AppLog.dictation.error("SonioxStreaming: Failed to parse JSON")
      return
    }

    if let error = Self.serverError(from: json) {
      AppLog.dictation.error("SonioxStreaming: Server error: \(error, privacy: .public)")
      markStreamFailed(error)
      await reportStreamError(error)
      return
    }

    // Handle "started" response (config acknowledged)
    if let started = json["started"] as? Bool, started {
      AppLog.dictation.log("SonioxStreaming: Received started acknowledgment")
      return
    }

    // Handle finished response (stream complete)
    if let finished = json["finished"] as? Bool, finished {
      AppLog.dictation.log("SonioxStreaming: Received finished signal")
      didReceiveFinished = true
      isServerFinished = true
      let preview = accumulator.getPreviewTranscript()
      if !preview.isEmpty {
        onPreviewUpdate?(preview)
      }
      resumeFinishWaiters()
      await onNonFinalTokens?([])
      return
    }

    // Parse tokens array
    guard json["tokens"] is [[String: Any]] else {
      let keys = json.keys.sorted().joined(separator: ", ")
      AppLog.dictation.log("SonioxStreaming: No tokens in message, keys: [\(keys, privacy: .public)]")
      if !json.keys.isEmpty && json["tokens"] == nil && json["finished"] == nil {
        let truncated = text.count > 500 ? String(text.prefix(500)) + "..." : text
        AppLog.dictation.log("SonioxStreaming: Full response: \(truncated, privacy: .public)")
      }
      return
    }

    // Track audio processing progress
    if let totalMs = json["total_audio_proc_ms"] as? Int {
      lastTotalAudioProcMs = totalMs
      if shouldLogVerboseMessages, let finalMs = json["final_audio_proc_ms"] as? Int {
        AppLog.dictation.log("SonioxStreaming: Audio progress - final: \(finalMs)ms, total: \(totalMs)ms")
      }
    }

    // Clear non-final tokens before processing - each response gives us a fresh view
    // of the current non-final state (non-final tokens may change between responses)
    accumulator.clearNonFinal()

    let tokens = Self.realtimeTokens(from: json)
    var finalCount = 0
    var nonFinalCount = 0
    var finalTokens: [SonioxRealtimeToken] = []
    var nonFinalTokens: [SonioxRealtimeToken] = []
    if onFinalTokens != nil { finalTokens.reserveCapacity(tokens.count) }
    if onNonFinalTokens != nil { nonFinalTokens.reserveCapacity(tokens.count) }

    for token in tokens {
      if token.isFinal {
        finalCount += 1
      } else {
        nonFinalCount += 1
      }
      let isControl = Self.isControlToken(token.text)
      if !isControl {
        accumulator.addValidatedToken(text: token.text, isFinal: token.isFinal)
        if token.isFinal {
          if onFinalTokens != nil { finalTokens.append(token) }
        } else {
          if onNonFinalTokens != nil { nonFinalTokens.append(token) }
        }
      }
    }

    if !finalTokens.isEmpty {
      await onFinalTokens?(finalTokens)
    }
    if let onNonFinalTokens {
      await onNonFinalTokens(nonFinalTokens)
    }

    if !tokens.isEmpty {
      lastTokenMessageTime = Date()
      if shouldLogVerboseMessages {
        AppLog.dictation.log("SonioxStreaming: Processed \(tokens.count) tokens (final: \(finalCount), non-final: \(nonFinalCount))")
      }
    }

    // Notify about preview updates (throttled when only non-final tokens changed)
    let now = DictationClock.now()
    if onPreviewUpdate != nil,
       finalCount > 0 || (now - lastPreviewUpdateTime) >= Self.previewUpdateInterval {
      let preview = accumulator.getPreviewTranscript()
      if !preview.isEmpty && shouldLogVerboseMessages {
        AppLog.dictation.log("SonioxStreaming: Current transcript (\(preview.count) chars): \"\(preview.prefix(100), privacy: .public)\"...")
      }
      lastPreviewUpdateTime = now
      onPreviewUpdate?(preview)
    }
  }
}

// MARK: - Token Accumulator

/// Value-type token accumulator owned exclusively by `SonioxStreamingProvider`, avoiding
/// per-token actor hops while preserving exact final + provisional preview semantics.
private struct SonioxTokenAccumulator {
  private var finalizedText: String = ""
  private var currentNonFinal: String = ""

  mutating func addValidatedToken(text: String, isFinal: Bool) {
    if isFinal {
      finalizedText += text
    } else {
      currentNonFinal += text
    }
  }

  mutating func clearNonFinal() {
    currentNonFinal.removeAll(keepingCapacity: true)
  }

  func getPreviewTranscript() -> String {
    (finalizedText + currentNonFinal).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  mutating func reset() {
    finalizedText.removeAll(keepingCapacity: true)
    currentNonFinal.removeAll(keepingCapacity: true)
  }
}

// MARK: - URLSession Delegate

private final class SonioxSessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
  static let shared = SonioxSessionDelegate()
  // Simplified delegate - no manual continuation needed as we use optimistic connection
  
  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
    AppLog.dictation.log("SonioxStreaming: WebSocket opened")
  }

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "none"
    AppLog.dictation.log("SonioxStreaming: WebSocket closed - code: \(closeCode.rawValue), reason: \(reasonStr)")
  }
  
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error = error {
      AppLog.dictation.error("SonioxStreaming: Connection error: \(error.localizedDescription)")
    }
  }
}

private final class SonioxStreamingAudioChunkSource: @unchecked Sendable {
  enum SendResult {
    case enqueued
    case dropped
    case terminated
  }

  private let lock = NSLock()
  private var continuation: AsyncStream<Data>.Continuation?

  func startSession() -> AsyncStream<Data> {
    lock.lock()
    continuation?.finish()
    continuation = nil
    lock.unlock()

    return AsyncStream(bufferingPolicy: .bufferingNewest(6_000)) {
      [weak self] continuation in
      self?.lock.lock()
      self?.continuation = continuation
      self?.lock.unlock()
    }
  }

  func send(_ data: Data) -> SendResult {
    guard !data.isEmpty else { return .enqueued }
    lock.lock()
    let continuation = continuation
    lock.unlock()
    guard let continuation else { return .terminated }
    switch continuation.yield(data) {
    case .enqueued:
      return .enqueued
    case .dropped:
      return .dropped
    case .terminated:
      return .terminated
    @unknown default:
      return .terminated
    }
  }

  func finish() {
    lock.lock()
    let continuation = continuation
    self.continuation = nil
    lock.unlock()
    continuation?.finish()
  }
}
