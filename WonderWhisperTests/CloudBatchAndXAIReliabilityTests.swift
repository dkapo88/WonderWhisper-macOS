import AVFoundation
import Foundation
import Network
import Testing
@testable import WonderWhisper

@Suite(.serialized)
struct CloudBatchAndXAIReliabilityTests {
  // MARK: - Groq cache key isolation by language and vocabulary

  @Test func groqIsolatesCacheByLanguageAndVocabulary() async throws {
    let wavURL = try Self.makeToneWAV(sampleRate: 16_000, durationSeconds: 1.5)
    defer { try? FileManager.default.removeItem(at: wavURL) }

    let stub = CloudRetryStub(responses: [
      (200, [:], Data(#"{"text":"English transcript"}"#.utf8)),
      (200, [:], Data(#"{"text":"French transcript"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(stub)
    defer { CloudRetryStubProtocol.install(nil) }

    let validGroqKey = "gsk_" + String(repeating: "a", count: 40)
    let client = MultipartHTTPClient(
      .groq,
      apiKeyProvider: { validGroqKey },
      session: CloudRetryStubProtocol.session(),
      retryBaseDelay: 0.001
    )
    let provider = GroqTranscriptionProvider(client: client)
    let endpoint = URL(string: "https://groq.test/openai/v1/audio/transcriptions")!

    let first = try await provider.transcribe(
      fileURL: wavURL,
      settings: TranscriptionSettings(
        endpoint: endpoint,
        model: "whisper-large-v3-turbo",
        timeout: 15,
        language: "en",
        vocabularyTerms: ["WonderWhisper"]
      )
    )
    #expect(first == "English transcript")
    #expect(stub.requestCount == 1)

    // Changing language on the same file must NOT hit the previous cache entry.
    let second = try await provider.transcribe(
      fileURL: wavURL,
      settings: TranscriptionSettings(
        endpoint: endpoint,
        model: "whisper-large-v3-turbo",
        timeout: 15,
        language: "fr",
        vocabularyTerms: ["WonderWhisper"]
      )
    )
    #expect(second == "French transcript")
    #expect(stub.requestCount == 2)
  }

  // MARK: - HTTP 5xx/429 retry and 4xx fail-fast across Groq, xAI, OpenRouter

  @Test func groqRetriesTransient500And429AndReturns429ErrorOnExhaustion() async throws {
    let stub = CloudRetryStub(responses: [
      (500, [:], Data(#"{"error":"overloaded"}"#.utf8)),
      (503, [:], Data(#"{"error":"unavailable"}"#.utf8)),
      (200, [:], Data(#"{"text":"Recovered Groq"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(stub)
    defer { CloudRetryStubProtocol.install(nil) }

    let validGroqKey = "gsk_" + String(repeating: "b", count: 40)
    let client = MultipartHTTPClient(
      .groq,
      apiKeyProvider: { validGroqKey },
      session: CloudRetryStubProtocol.session(),
      retryBaseDelay: 0.001
    )
    let provider = GroqTranscriptionProvider(client: client)
    let result = try await provider.transcribeData(
      data: Data([1, 2, 3, 4]),
      filename: "sample.wav",
      mimeType: "audio/wav",
      settings: TranscriptionSettings(
        endpoint: URL(string: "https://groq.test/v1/audio/transcriptions")!,
        model: "whisper-large-v3-turbo",
        timeout: 10
      )
    )
    #expect(result == "Recovered Groq")
    #expect(stub.requestCount == 3)

    // Exhausted 429 must throw ProviderError.http(status: 429, ...), not .notImplemented.
    let rateLimited = CloudRetryStub(responses: [
      (429, ["Retry-After": "0.001"], Data("rate limited".utf8)),
      (429, ["Retry-After": "0.001"], Data("rate limited".utf8)),
      (429, ["Retry-After": "0.001"], Data("rate limited".utf8))
    ])
    CloudRetryStubProtocol.install(rateLimited)
    do {
      _ = try await provider.transcribeData(
        data: Data([1, 2, 3, 4]),
        filename: "sample.wav",
        mimeType: "audio/wav",
        settings: TranscriptionSettings(
          endpoint: URL(string: "https://groq.test/v1/audio/transcriptions")!,
          model: "whisper-large-v3-turbo",
          timeout: 10
        )
      )
      Issue.record("Expected ProviderError.http(429)")
    } catch let ProviderError.http(status, _) {
      #expect(status == 429)
      #expect(rateLimited.requestCount == 3)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  @Test func xaiAndOpenRouterRetry500AndFailFastOn400() async throws {
    let wavURL = try Self.makeToneWAV(sampleRate: 16_000, durationSeconds: 1.5)
    defer { try? FileManager.default.removeItem(at: wavURL) }

    // xAI retries 500 -> 200
    let xaiStub = CloudRetryStub(responses: [
      (500, [:], Data("internal error".utf8)),
      (200, [:], Data(#"{"text":"Recovered xAI"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(xaiStub)
    defer { CloudRetryStubProtocol.install(nil) }

    let xaiProvider = XAITranscriptionProvider(
      client: MultipartHTTPClient(
        .xai,
        apiKeyProvider: { " xai-test-key \n" },
        session: CloudRetryStubProtocol.session(),
        retryBaseDelay: 0.001
      )
    )
    let xaiText = try await xaiProvider.transcribe(
      fileURL: wavURL,
      settings: TranscriptionSettings(
        endpoint: URL(string: "https://xai.test/v1/stt")!,
        model: AppConfig.defaultXAITranscriptionModel,
        timeout: 10,
        language: "en"
      )
    )
    #expect(xaiText == "Recovered xAI")
    #expect(xaiStub.requestCount == 2)

    // OpenRouter retries 502 -> 200
    let orStub = CloudRetryStub(responses: [
      (502, [:], Data("bad gateway".utf8)),
      (200, [:], Data(#"{"text":"Recovered OpenRouter"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(orStub)

    let orProvider = OpenRouterTranscriptionProvider(
      client: OpenRouterHTTPClient(
        apiKeyProvider: { "sk-or-test-key" },
        session: CloudRetryStubProtocol.session(),
        retryBaseDelay: 0.001
      )
    )
    let orText = try await orProvider.transcribe(
      fileURL: wavURL,
      settings: TranscriptionSettings(
        endpoint: URL(string: "https://openrouter.test/api/v1/audio/transcriptions")!,
        model: "google/gemini-2.5-flash",
        timeout: 10,
        language: "en"
      )
    )
    #expect(orText == "Recovered OpenRouter")
    #expect(orStub.requestCount == 2)
    #expect(orStub.authorizations.first == "Bearer sk-or-test-key")

    // Non-retryable 400 fails immediately without retrying.
    let badReqStub = CloudRetryStub(responses: [
      (400, [:], Data("bad request".utf8)),
      (200, [:], Data(#"{"text":"should not retry"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(badReqStub)
    await #expect(throws: ProviderError.self) {
      _ = try await orProvider.transcribe(
        fileURL: wavURL,
        settings: TranscriptionSettings(
          endpoint: URL(string: "https://openrouter.test/api/v1/audio/transcriptions")!,
          model: "google/gemini-2.5-flash-badreq",
          timeout: 10,
          language: "en"
        )
      )
    }
    #expect(badReqStub.requestCount == 1)
  }

  @Test func openRouterReturns429ImmediatelyWhenRetryAfterExceedsTwoSeconds() async throws {
    let wavURL = try Self.makeToneWAV(sampleRate: 16_000, durationSeconds: 1.0)
    defer { try? FileManager.default.removeItem(at: wavURL) }

    let stub = CloudRetryStub(responses: [
      (429, ["Retry-After": "10"], Data("rate limited".utf8)),
      (200, [:], Data(#"{"text":"should not retry"}"#.utf8))
    ])
    CloudRetryStubProtocol.install(stub)
    defer { CloudRetryStubProtocol.install(nil) }

    let provider = OpenRouterTranscriptionProvider(
      client: OpenRouterHTTPClient(
        apiKeyProvider: { "sk-or-test-key" },
        session: CloudRetryStubProtocol.session(),
        retryBaseDelay: 0.5
      )
    )
    let t0 = DictationClock.now()
    do {
      _ = try await provider.transcribe(
        fileURL: wavURL,
        settings: TranscriptionSettings(
          endpoint: URL(string: "https://openrouter.test/api/v1/audio/transcriptions")!,
          model: "google/gemini-2.5-flash-cap",
          timeout: 5,
          language: "en"
        )
      )
      Issue.record("Expected ProviderError.http(429)")
    } catch let ProviderError.http(status, _) {
      let elapsedMs = (DictationClock.now() - t0) * 1_000
      #expect(status == 429)
      #expect(stub.requestCount == 1)
      #expect(elapsedMs < 500, "Retry-After > 2 s must fail immediately, took \(Int(elapsedMs)) ms")
    }
  }

  @Test func xaiAndOpenRouterDoNotRetryTimeoutsOrOfflineErrors() async throws {
    let wavURL = try Self.makeToneWAV(sampleRate: 16_000, durationSeconds: 1.0)
    defer { try? FileManager.default.removeItem(at: wavURL) }

    for code: URLError.Code in [.timedOut, .notConnectedToInternet, .cannotFindHost] {
      let stub = CloudRetryStub(urlError: URLError(code))
      CloudRetryStubProtocol.install(stub)
      defer { CloudRetryStubProtocol.install(nil) }

      let xai = XAITranscriptionProvider(
        client: MultipartHTTPClient(
          .xai,
          apiKeyProvider: { "xai-test-key" },
          session: CloudRetryStubProtocol.session(),
          retryBaseDelay: 0.001
        )
      )
      await #expect(throws: Error.self) {
        _ = try await xai.transcribe(
          fileURL: wavURL,
          settings: TranscriptionSettings(
            endpoint: URL(string: "https://xai.test/v1/stt")!,
            model: "xai-\(code.rawValue)",
            timeout: 5,
            language: "en"
          )
        )
      }
      #expect(stub.requestCount == 1, "xAI retried \(code)")

      let orStub = CloudRetryStub(urlError: URLError(code))
      CloudRetryStubProtocol.install(orStub)
      let openrouter = OpenRouterTranscriptionProvider(
        client: OpenRouterHTTPClient(
          apiKeyProvider: { "sk-or-test-key" },
          session: CloudRetryStubProtocol.session(),
          retryBaseDelay: 0.001
        )
      )
      await #expect(throws: Error.self) {
        _ = try await openrouter.transcribe(
          fileURL: wavURL,
          settings: TranscriptionSettings(
            endpoint: URL(string: "https://openrouter.test/api/v1/audio/transcriptions")!,
            model: "or-\(code.rawValue)",
            timeout: 5,
            language: "en"
          )
        )
      }
      #expect(orStub.requestCount == 1, "OpenRouter retried \(code)")
    }
  }

  // MARK: - XAIStreamingTranscriptionProvider fast-fail & event-driven completion

  @Test func xaiStreamingDropsFailFastBeforeAndAfterCreated() async throws {
    // Case 1: drop immediately before transcript.created (previously hung 2,500 ms+)
    let preDropServer = try XAIScriptedWebSocketServer(onConnect: { reply in
      reply.dropConnection()
    }, onFrame: { _, _ in })
    let prePort = try await preDropServer.start()
    defer { preDropServer.stop() }

    let preProvider = XAIStreamingTranscriptionProvider(
      apiKeyProvider: { " xai-stream-key \n" },
      endpointURL: URL(string: "ws://127.0.0.1:\(prePort)/v1/stt")
    )
    try await preProvider.beginRealtime(settings: TranscriptionSettings(
      endpoint: AppConfig.xaiSpeechToTextStreaming,
      model: AppConfig.defaultXAIStreamingTranscriptionModel,
      timeout: 15,
      language: "en"
    ))
    preProvider.enqueuePCM16(Data(repeating: 1, count: 3_200))

    let t0 = DictationClock.now()
    await #expect(throws: ProviderError.self) {
      _ = try await preProvider.endRealtime()
    }
    let preElapsedMs = (DictationClock.now() - t0) * 1_000
    #expect(preElapsedMs < 500, "Pre-created drop hung for \(Int(preElapsedMs)) ms")
    #expect(preDropServer.headers.first?["authorization"] == "Bearer xai-stream-key")

    // Case 2: drop mid-stream AFTER transcript.created (previously hung 10,000 ms)
    let midDropServer = try XAIScriptedWebSocketServer(onConnect: { reply in
      reply.sendText(#"{"type":"transcript.created"}"#)
    }, onFrame: { frame, reply in
      if case .binary = frame {
        reply.sendText(#"{"type":"transcript.partial","text":"Partial words","is_final":true}"#)
        reply.dropConnection()
      }
    })
    let midPort = try await midDropServer.start()
    defer { midDropServer.stop() }

    let midProvider = XAIStreamingTranscriptionProvider(
      apiKeyProvider: { "xai-stream-key" },
      endpointURL: URL(string: "ws://127.0.0.1:\(midPort)/v1/stt")
    )
    try await midProvider.beginRealtime(settings: TranscriptionSettings(
      endpoint: AppConfig.xaiSpeechToTextStreaming,
      model: AppConfig.defaultXAIStreamingTranscriptionModel,
      timeout: 15,
      language: "en"
    ))
    midProvider.enqueuePCM16(Data(repeating: 2, count: 3_200))
    _ = await midDropServer.wait { $0.binaryCount >= 1 }
    try? await Task.sleep(nanoseconds: 50_000_000)

    let t1 = DictationClock.now()
    await #expect(throws: ProviderError.self) {
      _ = try await midProvider.endRealtime()
    }
    let midElapsedMs = (DictationClock.now() - t1) * 1_000
    #expect(midElapsedMs < 500, "Mid-stream drop hung for \(Int(midElapsedMs)) ms")
  }

  @Test func xaiStreamingCompletesImmediatelyOnTranscriptDone() async throws {
    let server = try XAIScriptedWebSocketServer(onConnect: { reply in
      reply.sendText(#"{"type":"transcript.created"}"#)
    }, onFrame: { frame, reply in
      if case .text(let text) = frame, text.contains("audio.done") {
        reply.sendText(#"{"type":"transcript.done","text":"Complete streaming sentence."}"#)
      }
    })
    let port = try await server.start()
    defer { server.stop() }

    let provider = XAIStreamingTranscriptionProvider(
      apiKeyProvider: { "xai-stream-key" },
      endpointURL: URL(string: "ws://127.0.0.1:\(port)/v1/stt")
    )
    try await provider.beginRealtime(settings: TranscriptionSettings(
      endpoint: AppConfig.xaiSpeechToTextStreaming,
      model: AppConfig.defaultXAIStreamingTranscriptionModel,
      timeout: 15,
      language: "en"
    ))
    provider.enqueuePCM16(Data(repeating: 3, count: 3_200))
    _ = await server.wait { $0.binaryCount >= 1 }

    let t0 = DictationClock.now()
    let transcript = try await provider.endRealtime()
    let elapsedMs = (DictationClock.now() - t0) * 1_000
    #expect(transcript == "Complete streaming sentence.")
    #expect(elapsedMs < 350, "xAI endRealtime took \(Int(elapsedMs)) ms")
  }

  /// A silent clip aborts its stream without waiting for the finaliser already running. That
  /// finaliser can resume after the next recording has begun its own stream on the same
  /// provider. It must then read nothing from it, mark nothing failed and close nothing.
  @Test func xaiStreamingStaleFinaliserNeverTouchesTheNextStream() async throws {
    // The first stream's audio.done is never answered, so its finaliser is left waiting.
    // The second stream's is answered with its transcript.
    let audioDone = XAIFrameCounter()
    let server = try XAIScriptedWebSocketServer(onConnect: { reply in
      reply.sendText(#"{"type":"transcript.created"}"#)
    }, onFrame: { frame, reply in
      if case .text(let text) = frame, text.contains("audio.done"), audioDone.increment() == 2 {
        reply.sendText(#"{"type":"transcript.done","text":"Second recording."}"#)
      }
    })
    let port = try await server.start()
    defer { server.stop() }

    let settings = TranscriptionSettings(
      endpoint: AppConfig.xaiSpeechToTextStreaming,
      model: AppConfig.defaultXAIStreamingTranscriptionModel,
      timeout: 15,
      language: "en"
    )
    let provider = XAIStreamingTranscriptionProvider(
      apiKeyProvider: { "xai-stream-key" },
      endpointURL: URL(string: "ws://127.0.0.1:\(port)/v1/stt")
    )

    try await provider.beginRealtime(settings: settings)
    provider.enqueuePCM16(Data(repeating: 1, count: 3_200))
    let firstAudioArrived = await server.wait { $0.binaryCount >= 1 }
    #expect(firstAudioArrived)
    let staleFinaliser = Task { try await provider.endRealtime() }
    let firstEndArrived = await server.wait { _ in audioDone.count == 1 }
    #expect(firstEndArrived)

    // The abort and the next recording's start, with no turn on the provider between them:
    // whatever the finaliser was waiting for, it can only resume once the new stream exists.
    try await provider.abortThenBeginRealtime(settings: settings)
    let staleText = try await staleFinaliser.value
    #expect(staleText == "")

    // The second stream is untouched: still open, takes audio, and ends with its own text.
    provider.enqueuePCM16(Data(repeating: 2, count: 3_200))
    let secondAudioArrived = await server.wait { $0.binaryCount >= 2 }
    #expect(secondAudioArrived)
    let secondText = try await provider.endRealtime()
    #expect(secondText == "Second recording.")
    #expect(audioDone.count == 2)
  }

  // MARK: - Helpers

  private static func makeToneWAV(sampleRate: Double, durationSeconds: Double) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("tone-\(UUID().uuidString).wav")
    let frameCount = Int(sampleRate * durationSeconds)
    let format = try #require(AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: sampleRate,
      channels: 1,
      interleaved: true
    ))
    let buffer = try #require(AVAudioPCMBuffer(
      pcmFormat: format,
      frameCapacity: AVAudioFrameCount(frameCount)
    ))
    buffer.frameLength = AVAudioFrameCount(frameCount)
    if let ptr = buffer.int16ChannelData?.pointee {
      for i in 0..<frameCount {
        let phase = 2.0 * Double.pi * 440.0 * Double(i) / sampleRate
        ptr[i] = Int16(sin(phase) * 8_000.0)
      }
    }
    let file = try AVAudioFile(
      forWriting: url,
      settings: format.settings,
      commonFormat: .pcmFormatInt16,
      interleaved: true
    )
    try file.write(from: buffer)
    return url
  }

  private static func readFloatSamples(from url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let count = AVAudioFrameCount(file.length)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData?.pointee else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }
}

private final class CloudRetryStub: @unchecked Sendable {
  enum Outcome {
    case http(Int, [String: String], Data)
    case error(Error)
  }

  private let lock = NSLock()
  private var queue: [Outcome]
  private var count = 0
  private var bodies: [Data] = []
  private var authHeaders: [String] = []

  init(responses: [(Int, [String: String], Data)]) {
    self.queue = responses.map { .http($0.0, $0.1, $0.2) }
  }

  init(urlError: Error) {
    self.queue = [.error(urlError), .error(urlError)]
  }

  var requestCount: Int { lock.withLock { count } }
  var capturedBodies: [Data] { lock.withLock { bodies } }
  var authorizations: [String] { lock.withLock { authHeaders } }

  func next(request: URLRequest, body: Data?) -> Outcome {
    lock.withLock {
      count += 1
      if let body { bodies.append(body) }
      if let auth = request.value(forHTTPHeaderField: "Authorization") {
        authHeaders.append(auth)
      }
      if queue.isEmpty {
        return .http(500, [:], Data("no stub response".utf8))
      }
      return queue.removeFirst()
    }
  }
}

private final class CloudRetryStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub: CloudRetryStub?

  static func install(_ stub: CloudRetryStub?) {
    lock.withLock { self.stub = stub }
  }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [CloudRetryStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let stub = Self.lock.withLock({ Self.stub }), let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let body = Self.body(of: request)
    switch stub.next(request: request, body: body) {
    case .error(let error):
      client?.urlProtocol(self, didFailWithError: error)
    case .http(let status, let headers, let data):
      var allHeaders = headers
      allHeaders["Content-Type"] = allHeaders["Content-Type"] ?? "application/json"
      if let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: allHeaders
      ) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      }
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  override func stopLoading() {}

  private static func body(of request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      guard read > 0 else { break }
      data.append(buffer, count: read)
    }
    return data
  }
}

private final class XAIScriptedWebSocketServer: @unchecked Sendable {
  enum Frame {
    case text(String)
    case binary(Int)
  }

  struct Reply: Sendable {
    private let connection: NWConnection

    init(connection: NWConnection) { self.connection = connection }

    func sendText(_ text: String) {
      let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
      let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
      connection.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    }

    func dropConnection() {
      connection.forceCancel()
    }
  }

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "XAIScriptedWebSocketServer")
  private let listener: NWListener
  private let onConnect: @Sendable (Reply) -> Void
  private let onFrame: @Sendable (Frame, Reply) -> Void
  private var capturedHeaders: [[String: String]] = []
  private var binaryFramesCount = 0
  private var connections: [NWConnection] = []

  var headers: [[String: String]] { lock.withLock { capturedHeaders } }
  var binaryCount: Int { lock.withLock { binaryFramesCount } }

  init(
    onConnect: @escaping @Sendable (Reply) -> Void,
    onFrame: @escaping @Sendable (Frame, Reply) -> Void
  ) throws {
    self.onConnect = onConnect
    self.onFrame = onFrame
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let options = NWProtocolWebSocket.Options()
    options.autoReplyPing = true
    let headerLock = NSLock()
    let headersBox = HeaderBox()
    options.setClientRequestHandler(queue) { _, additionalHeaders in
      var map: [String: String] = [:]
      for (k, v) in additionalHeaders { map[k.lowercased()] = v }
      headerLock.withLock { headersBox.items.append(map) }
      return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
    }
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    self.listener = try NWListener(using: parameters, on: .any)
    self.headerBox = headersBox
    self.headerLock = headerLock
  }

  private let headerBox: HeaderBox
  private let headerLock: NSLock

  func start() async throws -> UInt16 {
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    return try await withCheckedThrowingContinuation { continuation in
      let resumed = NSLock()
      var done = false
      listener.stateUpdateHandler = { [listener] state in
        let finish: (Result<UInt16, Error>) -> Void = { result in
          let first = resumed.withLock { () -> Bool in
            defer { done = true }
            return !done
          }
          if first { continuation.resume(with: result) }
        }
        switch state {
        case .ready: finish(.success(listener.port?.rawValue ?? 0))
        case .failed(let error): finish(.failure(error))
        default: break
        }
      }
      listener.start(queue: queue)
    }
  }

  func stop() {
    listener.cancel()
    lock.withLock { connections }.forEach { $0.cancel() }
  }

  func wait(timeout: TimeInterval = 5, until condition: (XAIScriptedWebSocketServer) -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition(self) { return true }
      try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return condition(self)
  }

  private func accept(_ connection: NWConnection) {
    lock.withLock {
      connections.append(connection)
    }
    connection.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      if case .ready = state {
        let snap = self.headerLock.withLock { self.headerBox.items }
        self.lock.withLock { self.capturedHeaders = snap }
        let reply = Reply(connection: connection)
        self.onConnect(reply)
      }
    }
    connection.start(queue: queue)
    receiveFrame(on: connection)
  }

  private func receiveFrame(on connection: NWConnection) {
    connection.receiveMessage { [weak self] data, context, _, error in
      guard let self, error == nil else { return }
      if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
        as? NWProtocolWebSocket.Metadata {
        let reply = Reply(connection: connection)
        switch metadata.opcode {
        case .text:
          onFrame(.text(String(decoding: data ?? Data(), as: UTF8.self)), reply)
        case .binary:
          self.lock.withLock { self.binaryFramesCount += 1 }
          self.onFrame(.binary(data?.count ?? 0), reply)
        default:
          break
        }
      }
      receiveFrame(on: connection)
    }
  }
}

private final class HeaderBox: @unchecked Sendable {
  var items: [[String: String]] = []
}

private final class XAIFrameCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  var count: Int { lock.withLock { value } }

  func increment() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }
}

private extension XAIStreamingTranscriptionProvider {
  /// What a silent clip followed at once by a new recording does to the provider, as one turn
  /// on the actor: neither call waits, so nothing else on the provider runs between them.
  func abortThenBeginRealtime(settings: TranscriptionSettings) async throws {
    await abort()
    try await beginRealtime(settings: settings)
  }
}
