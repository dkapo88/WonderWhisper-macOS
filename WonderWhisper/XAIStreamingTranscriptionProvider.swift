import Foundation
import OSLog

actor XAIStreamingTranscriptionProvider: TranscriptionProvider, DictationPreviewTranscriptProviding {
  private static let defaultEndpointingMs = 800
  private static let maxCreatedWaitMs = 2_500
  private static let maxFinalizeWaitMs = 10_000
  private static let previewUpdateInterval: TimeInterval = 0.05
  private static let maxPendingAudioBytes = 2_000_000

  private let apiKeyProvider: () -> String?
  private let endpointURL: URL?
  private let fallbackProvider: XAITranscriptionProvider
  private nonisolated let audioChunkSource = AudioChunkSource()

  private var webSocketTask: URLSessionWebSocketTask?
  private var activeSessionID: UUID?
  private var isStreaming = false
  private var isServerDone = false
  private var didReceiveDone = false
  private var isCreated = false
  private var streamFailureMessage: String?
  private var createdWaiters: [CheckedContinuation<Void, Never>] = []
  private var doneWaiters: [CheckedContinuation<Void, Never>] = []
  private var finalTranscript = ""
  private var lockedUtteranceBuffer = ""
  private var committedSegments: [String] = []
  private var previewTranscript = ""
  private var lastPreviewUpdateTime: Date = .distantPast
  private var totalBytesSent = 0
  private var firstAudioSent = false
  private var pendingAudioBuffer: [Data] = []
  private var pendingAudioBytes = 0
  private var receiveTask: Task<Void, Never>?
  private var sendTask: Task<Void, Never>?
  private var onPreviewUpdate: ((String) -> Void)?

  init(apiKeyProvider: @escaping () -> String?, endpointURL: URL? = nil) {
    self.apiKeyProvider = apiKeyProvider
    self.endpointURL = endpointURL
    self.fallbackProvider = XAITranscriptionProvider(client: MultipartHTTPClient(.xai, apiKeyProvider: apiKeyProvider))
  }

  /// The ephemeral session every stream runs on. It keeps the timeouts each stream used to set
  /// on a session of its own, so it is rebuilt only when the transcription timeout setting
  /// changes; a stream still running on the old one finishes there.
  final class SharedSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (timeout: TimeInterval, session: URLSession)?

    func session(timeout: TimeInterval) -> URLSession {
      lock.withLock {
        if let current, current.timeout == timeout { return current.session }
        current?.session.finishTasksAndInvalidate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = max(30, timeout)
        config.timeoutIntervalForResource = max(30, timeout + 30)
        let session = URLSession(configuration: config)
        current = (timeout, session)
        return session
      }
    }
  }

  private static let sessions = SharedSessions()

  nonisolated func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
    try await fallbackProvider.transcribe(fileURL: fileURL, settings: settings)
  }

  func setOnPreviewUpdate(_ callback: @escaping (String) -> Void) {
    onPreviewUpdate = callback
  }

  func beginRealtime(settings: TranscriptionSettings) async throws {
    guard let rawKey = apiKeyProvider() else {
      throw ProviderError.missingAPIKey
    }
    let apiKey = KeychainService.normalizedSecret(rawKey)
    guard !apiKey.isEmpty else {
      throw ProviderError.missingAPIKey
    }

    if isStreaming {
      await abort()
      try? await Task.sleep(nanoseconds: 100_000_000)
    }

    guard let url = Self.websocketURL(for: settings, baseURL: endpointURL) else {
      throw ProviderError.invalidURL
    }

    AppLog.dictation.log(
      "xAIStreaming: Connecting language=\(Self.language(for: settings) ?? "auto", privacy: .public) keyterms=\(settings.vocabularyTerms.count, privacy: .public)"
    )

    // One session for every dictation, so a new stream reuses its DNS and TLS state instead of
    // starting from nothing each time.
    let session = Self.sessions.session(timeout: settings.timeout)

    var request = URLRequest(url: url)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

    let task = session.webSocketTask(with: request)
    let sessionID = UUID()
    webSocketTask = task
    activeSessionID = sessionID
    isStreaming = true
    isServerDone = false
    didReceiveDone = false
    isCreated = false
    streamFailureMessage = nil
    resumeCreatedWaiters()
    resumeDoneWaiters()
    finalTranscript = ""
    lockedUtteranceBuffer = ""
    committedSegments.removeAll(keepingCapacity: true)
    previewTranscript = ""
    lastPreviewUpdateTime = .distantPast
    totalBytesSent = 0
    firstAudioSent = false
    pendingAudioBuffer.removeAll(keepingCapacity: true)
    pendingAudioBytes = 0
    onPreviewUpdate?("")

    task.resume()
    let chunkStream = audioChunkSource.startSession()
    sendTask = Task { [weak self] in
      guard let self else { return }
      for await chunk in chunkStream {
        await self.sendQueuedPCM16(chunk, streamID: sessionID)
      }
    }
    receiveTask = Task { [weak self] in
      guard let self else { return }
      await self.receiveMessages(from: task, sessionID: sessionID)
    }
  }

  nonisolated func enqueuePCM16(_ data: Data) {
    audioChunkSource.send(data)
  }

  func feedPCM16(_ data: Data) async throws {
    guard let streamID = activeSessionID else { return }
    await sendQueuedPCM16(data, streamID: streamID)
  }

  /// Ends the stream and returns its transcript.
  ///
  /// Every wait in here can outlast the stream: an abort ends it (a silent clip, Escape), and
  /// the next recording may already have begun another one on this provider. So the stream is
  /// identified once, at entry, and after each wait this stops if that stream is no longer the
  /// current one. From then on nothing is this call's to read, to mark failed or to close, and
  /// it returns no text (as an aborted stream always has).
  func endRealtime() async throws -> String {
    guard isStreaming, let streamID = activeSessionID else { return "" }

    audioChunkSource.finish()
    let sending = sendTask
    await sending?.value
    guard isCurrentStream(streamID) else { return "" }
    sendTask = nil

    if let failure = streamFailureMessage, !didReceiveDone {
      cleanup()
      throw ProviderError.networkError(failure)
    }

    if !isCreated && !isServerDone && pendingAudioBytes > 0 {
      await waitForTranscriptCreated(streamID: streamID)
      guard isCurrentStream(streamID) else { return "" }
    }

    if let failure = streamFailureMessage, !didReceiveDone {
      cleanup()
      throw ProviderError.networkError(failure)
    }

    guard isCreated else {
      let message = streamFailureMessage ?? "xAI streaming session did not initialize before end"
      cleanup()
      throw ProviderError.networkError(message)
    }

    if let task = webSocketTask {
      await flushPendingAudio(to: task, sessionID: streamID)
      guard isCurrentStream(streamID) else { return "" }
    }

    if let failure = streamFailureMessage, !didReceiveDone {
      cleanup()
      throw ProviderError.networkError(failure)
    }

    AppLog.dictation.log("xAIStreaming: Ending stream bytes=\(self.totalBytesSent, privacy: .public)")

    if let task = webSocketTask, !isServerDone {
      let payload = ["type": "audio.done"]
      let data = try JSONSerialization.data(withJSONObject: payload)
      if let jsonString = String(data: data, encoding: .utf8) {
        do {
          try await task.send(.string(jsonString))
        } catch {
          guard isCurrentStream(streamID) else { return "" }
          markStreamFailed("Failed to send audio.done: \(error.localizedDescription)")
          let failure = streamFailureMessage ?? error.localizedDescription
          cleanup()
          throw ProviderError.networkError(failure)
        }
        guard isCurrentStream(streamID) else { return "" }
      }
    }

    if isStreaming && !isServerDone {
      await waitForServerDone(streamID: streamID)
      guard isCurrentStream(streamID) else { return "" }
    }

    if let failure = streamFailureMessage, !didReceiveDone {
      cleanup()
      throw ProviderError.networkError(failure)
    }

    let result = currentTranscript()
    cleanup()
    AppLog.dictation.log("xAIStreaming: Session ended transcriptLength=\(result.count, privacy: .public)")
    return result
  }

  func abort() async {
    cleanup()
  }

  /// Sends (or, before `transcript.created`, buffers) one chunk of `streamID`'s audio. A chunk
  /// still in hand when its stream has ended is dropped: it never reaches, and a failed send
  /// never fails, the stream that replaced it.
  private func sendQueuedPCM16(_ data: Data, streamID: UUID) async {
    guard isCurrentStream(streamID), !data.isEmpty else { return }
    guard let task = webSocketTask else { return }

    guard isCreated else {
      bufferPendingAudio(data)
      return
    }

    do {
      try await task.send(.data(data))
      guard isActiveSession(streamID, task: task) else { return }
      totalBytesSent += data.count
      if !firstAudioSent {
        firstAudioSent = true
        AppLog.dictation.log("xAIStreaming: First audio chunk sent (\(data.count, privacy: .public) bytes)")
      }
    } catch {
      guard isActiveSession(streamID, task: task) else { return }
      AppLog.dictation.error("xAIStreaming: Failed to send audio: \(error.localizedDescription, privacy: .public)")
      markStreamFailed(error.localizedDescription)
    }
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
        if isActiveSession(sessionID, task: task), !isServerDone {
          AppLog.dictation.error("xAIStreaming: Receive error: \(error.localizedDescription, privacy: .public)")
          markStreamFailed(error.localizedDescription)
        }
        break
      }
    }
  }

  private func handleTextMessage(_ text: String,
                                 sessionID: UUID,
                                 task: URLSessionWebSocketTask) async {
    guard isActiveSession(sessionID, task: task) else { return }
    guard let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = json["type"] as? String else {
      return
    }

    switch type {
    case "transcript.created":
      isCreated = true
      resumeCreatedWaiters()
      AppLog.dictation.log("xAIStreaming: Received transcript.created")
      await flushPendingAudio(to: task, sessionID: sessionID)

    case "transcript.partial":
      guard let text = json["text"] as? String else { return }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }

      let isFinal = json["is_final"] as? Bool ?? false
      let speechFinal = json["speech_final"] as? Bool ?? false

      if speechFinal {
        appendCommittedSegment(trimmed)
        lockedUtteranceBuffer = ""
        previewTranscript = committedSegments.joined(separator: " ")
        finalTranscript = previewTranscript
      } else if isFinal {
        lockedUtteranceBuffer = Self.joinSegments(lockedUtteranceBuffer, trimmed)
        previewTranscript = Self.joinSegments(committedSegments.joined(separator: " "), lockedUtteranceBuffer)
      } else {
        let currentUtterance = Self.joinSegments(lockedUtteranceBuffer, trimmed)
        previewTranscript = Self.joinSegments(committedSegments.joined(separator: " "), currentUtterance)
      }

      let now = Date()
      if now.timeIntervalSince(lastPreviewUpdateTime) >= Self.previewUpdateInterval {
        lastPreviewUpdateTime = now
        onPreviewUpdate?(currentTranscript())
      }

    case "transcript.done":
      let text = (json["text"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !text.isEmpty {
        appendCommittedSegment(text)
        finalTranscript = committedSegments.joined(separator: " ")
      } else if finalTranscript.isEmpty {
        finalTranscript = currentTranscript()
      }
      lockedUtteranceBuffer = ""
      previewTranscript = ""
      didReceiveDone = true
      isServerDone = true
      onPreviewUpdate?(currentTranscript())
      resumeDoneWaiters()
      AppLog.dictation.log("xAIStreaming: Received transcript.done")

    case "error":
      let message = Self.errorMessage(from: json)
      AppLog.dictation.error("xAIStreaming: Server error: \(message, privacy: .public)")
      onPreviewUpdate?("[Error: \(message)]")
      markStreamFailed(message)

    default:
      break
    }
  }

  /// The transcript so far, exactly as `endRealtime` would return it now.
  func previewTranscriptSnapshot() -> String {
    currentTranscript()
  }

  private func currentTranscript() -> String {
    if !finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if !previewTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return previewTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let committed = committedSegments.joined(separator: " ")
    if !committed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return committed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return lockedUtteranceBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func isActiveSession(_ sessionID: UUID, task: URLSessionWebSocketTask) -> Bool {
    isStreaming && activeSessionID == sessionID && webSocketTask === task
  }

  /// Whether the stream that began as `streamID` is still the one this provider is running.
  /// False once it was ended or aborted, including when another stream has begun since.
  private func isCurrentStream(_ streamID: UUID) -> Bool {
    isStreaming && activeSessionID == streamID
  }

  private func cleanup() {
    isStreaming = false
    activeSessionID = nil
    audioChunkSource.finish()
    sendTask?.cancel()
    sendTask = nil
    receiveTask?.cancel()
    receiveTask = nil
    // The session is shared and outlives the stream; only this stream's task is closed.
    webSocketTask?.cancel(with: .normalClosure, reason: nil)
    webSocketTask = nil
    isCreated = false
    isServerDone = false
    didReceiveDone = false
    streamFailureMessage = nil
    resumeCreatedWaiters()
    resumeDoneWaiters()
    totalBytesSent = 0
    firstAudioSent = false
    pendingAudioBuffer.removeAll(keepingCapacity: false)
    pendingAudioBytes = 0
    finalTranscript = ""
    lockedUtteranceBuffer = ""
    committedSegments.removeAll(keepingCapacity: false)
    previewTranscript = ""
    onPreviewUpdate?("")
  }

  private func markStreamFailed(_ message: String) {
    if streamFailureMessage == nil {
      streamFailureMessage = message
    }
    isServerDone = true
    resumeCreatedWaiters()
    resumeDoneWaiters()
  }

  private func bufferPendingAudio(_ data: Data) {
    guard pendingAudioBytes < Self.maxPendingAudioBytes else {
      AppLog.dictation.error("xAIStreaming: Pending audio buffer full before transcript.created")
      return
    }

    pendingAudioBuffer.append(data)
    pendingAudioBytes += data.count
    if pendingAudioBuffer.count == 1 {
      AppLog.dictation.log("xAIStreaming: Buffering audio until transcript.created")
    }
  }

  private func flushPendingAudio(to task: URLSessionWebSocketTask, sessionID: UUID) async {
    guard !pendingAudioBuffer.isEmpty else { return }
    let chunks = pendingAudioBuffer
    pendingAudioBuffer.removeAll(keepingCapacity: true)
    pendingAudioBytes = 0

    AppLog.dictation.log("xAIStreaming: Flushing \(chunks.count, privacy: .public) buffered audio chunks")
    for chunk in chunks {
      guard isActiveSession(sessionID, task: task) else { return }
      do {
        try await task.send(.data(chunk))
        guard isActiveSession(sessionID, task: task) else { return }
        totalBytesSent += chunk.count
        if !firstAudioSent {
          firstAudioSent = true
          AppLog.dictation.log("xAIStreaming: First audio chunk sent (\(chunk.count, privacy: .public) bytes)")
        }
      } catch {
        guard isActiveSession(sessionID, task: task) else { return }
        AppLog.dictation.error("xAIStreaming: Failed to flush buffered audio: \(error.localizedDescription, privacy: .public)")
        markStreamFailed(error.localizedDescription)
        return
      }
    }
  }

  private func waitForTranscriptCreated(streamID: UUID) async {
    guard isStreaming && !isCreated && !isServerDone else { return }
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(Self.maxCreatedWaitMs) * 1_000_000)
      guard !Task.isCancelled else { return }
      await self?.wakeCreatedWaitersOnTimeout(streamID: streamID)
    }
    defer { timeoutTask.cancel() }
    await withCheckedContinuation { continuation in
      if !isStreaming || isCreated || isServerDone {
        continuation.resume()
      } else {
        createdWaiters.append(continuation)
      }
    }
  }

  /// A timeout that fires after its stream has ended wakes nobody: the waiters by then belong
  /// to the stream that replaced it.
  private func wakeCreatedWaitersOnTimeout(streamID: UUID) {
    guard isCurrentStream(streamID), !isCreated && !isServerDone else { return }
    AppLog.dictation.log("xAIStreaming: Timeout waiting for transcript.created after \(Self.maxCreatedWaitMs, privacy: .public)ms")
    resumeCreatedWaiters()
  }

  private func resumeCreatedWaiters() {
    guard !createdWaiters.isEmpty else { return }
    let waiters = createdWaiters
    createdWaiters.removeAll(keepingCapacity: true)
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func waitForServerDone(streamID: UUID) async {
    guard isStreaming && !isServerDone else { return }
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(Self.maxFinalizeWaitMs) * 1_000_000)
      guard !Task.isCancelled else { return }
      await self?.wakeDoneWaitersOnTimeout(streamID: streamID)
    }
    defer { timeoutTask.cancel() }
    await withCheckedContinuation { continuation in
      if !isStreaming || isServerDone {
        continuation.resume()
      } else {
        doneWaiters.append(continuation)
      }
    }
  }

  private func wakeDoneWaitersOnTimeout(streamID: UUID) {
    guard isCurrentStream(streamID), !isServerDone else { return }
    AppLog.dictation.log("xAIStreaming: Timeout waiting for transcript.done after \(Self.maxFinalizeWaitMs, privacy: .public)ms")
    resumeDoneWaiters()
  }

  private func resumeDoneWaiters() {
    guard !doneWaiters.isEmpty else { return }
    let waiters = doneWaiters
    doneWaiters.removeAll(keepingCapacity: true)
    for waiter in waiters {
      waiter.resume()
    }
  }

  private static func joinSegments(_ first: String, _ second: String) -> String {
    let lhs = first.trimmingCharacters(in: .whitespacesAndNewlines)
    let rhs = second.trimmingCharacters(in: .whitespacesAndNewlines)
    if lhs.isEmpty { return rhs }
    if rhs.isEmpty { return lhs }
    if rhs.hasPrefix(lhs) { return rhs }
    if lhs.hasSuffix(rhs) { return lhs }
    return "\(lhs) \(rhs)"
  }

  private func appendCommittedSegment(_ segment: String) {
    let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    let current = committedSegments.joined(separator: " ")
    if current == trimmed || current.hasSuffix(trimmed) {
      return
    }
    if trimmed.hasPrefix(current), !current.isEmpty {
      committedSegments = [trimmed]
      return
    }
    committedSegments.append(trimmed)
  }

  private static func websocketURL(for settings: TranscriptionSettings, baseURL: URL? = nil) -> URL? {
    var components = baseURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
      ?? URLComponents(string: "wss://api.x.ai/v1/stt")
    var queryItems: [URLQueryItem] = [
      URLQueryItem(name: "sample_rate", value: "16000"),
      URLQueryItem(name: "encoding", value: "pcm"),
      URLQueryItem(name: "interim_results", value: "true"),
      URLQueryItem(name: "endpointing", value: String(defaultEndpointingMs)),
      URLQueryItem(name: "filler_words", value: "false")
    ]

    if let language = language(for: settings) {
      queryItems.append(URLQueryItem(name: "language", value: language))
    }

    for term in settings.vocabularyTerms.prefix(VoiceVocabularyKeyterms.maxTerms) {
      queryItems.append(URLQueryItem(name: "keyterm", value: term))
    }

    components?.queryItems = queryItems
    return components?.url
  }

  private static func language(for settings: TranscriptionSettings) -> String? {
    let candidate = settings.language ?? AppConfig.defaults.string(forKey: "transcription.language")
    let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty || trimmed.lowercased() == "auto" {
      return nil
    }
    return trimmed
  }

  private static func errorMessage(from json: [String: Any]) -> String {
    if let message = json["message"] as? String {
      return message
    }
    if let error = json["error"] as? String {
      return error
    }
    if let error = json["error"] as? [String: Any],
       let message = error["message"] as? String {
      return message
    }
    return "xAI streaming error"
  }
}
