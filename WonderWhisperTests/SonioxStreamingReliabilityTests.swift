import AVFoundation
import Foundation
import Network
import Testing
@testable import WonderWhisper

@Suite(.serialized)
struct SonioxStreamingReliabilityTests {
  private static let testKey = "test-soniox-reliability-key"

  @Test func endRealtimeWakesImmediatelyWithoutTrailingSilenceOrQuietWait() async throws {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      if case .text(let text) = frame, text.isEmpty {
        reply.sendText(#"{"tokens":[{"text":"Hello","is_final":true},{"text":" world","is_final":true}],"total_audio_proc_ms":100,"final_audio_proc_ms":100}"#)
        reply.sendText(#"{"finished":true}"#)
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))

    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )

    try await provider.beginRealtime()
    let audioChunk = Data(repeating: 1, count: 3_200)
    provider.enqueuePCM16(audioChunk)

    let sawAudio = await server.wait { $0.binaryFrames.count == 1 }
    #expect(sawAudio)

    let endStart = DictationClock.now()
    let transcript = try await provider.endRealtime()
    let elapsedMs = (DictationClock.now() - endStart) * 1_000

    #expect(transcript == "Hello world")
    // Previously endRealtime appended 200 ms of synthetic silence plus a 250 ms quiet-wait.
    #expect(elapsedMs < 350, "endRealtime took \(Int(elapsedMs)) ms; expected immediate wake on finished")
    // Exactly the user's audio frame was sent, with no synthetic trailing silence frame appended.
    #expect(server.binaryFrames == [3_200])
    #expect(server.textFrames.last == "")
  }

  @Test func midStreamServerErrorCausesEndRealtimeToThrowInsteadOfReturningPartialText() async throws {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      if case .binary = frame {
        reply.sendText(#"{"tokens":[{"text":"Partial","is_final":true}]}"#)
        reply.sendText(#"{"error_code":500,"error_message":"upstream overloaded"}"#)
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))

    let errorSink = RecordedStrings()
    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )
    await provider.setOnStreamError { message in
      errorSink.append(message)
    }

    try await provider.beginRealtime()
    provider.enqueuePCM16(Data(repeating: 2, count: 3_200))

    let sawError = await server.wait { _ in !errorSink.values.isEmpty }
    #expect(sawError)
    #expect(errorSink.values.first?.contains("upstream overloaded") == true)

    let endStart = DictationClock.now()
    await #expect(throws: ProviderError.self) {
      _ = try await provider.endRealtime()
    }
    let elapsedMs = (DictationClock.now() - endStart) * 1_000
    #expect(elapsedMs < 500, "Failed stream should abort fast for backup-WAV fallback (took \(Int(elapsedMs)) ms)")
  }

  @Test func midStreamSocketDropCausesEndRealtimeToThrowFast() async throws {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      if case .binary = frame {
        reply.sendText(#"{"tokens":[{"text":"Cut off","is_final":true}]}"#)
        reply.dropConnection()
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))

    let errorSink = RecordedStrings()
    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )
    await provider.setOnStreamError { message in
      errorSink.append(message)
    }

    try await provider.beginRealtime()
    provider.enqueuePCM16(Data(repeating: 3, count: 3_200))

    let sawDrop = await server.wait { _ in !errorSink.values.isEmpty }
    #expect(sawDrop)

    let endStart = DictationClock.now()
    await #expect(throws: ProviderError.self) {
      _ = try await provider.endRealtime()
    }
    let elapsedMs = (DictationClock.now() - endStart) * 1_000
    #expect(elapsedMs < 500, "Dropped socket should fail fast (took \(Int(elapsedMs)) ms)")
  }

  @Test func onlyExactControlTokensAreDroppedDuringLiveAccumulation() async throws {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      if case .text(let text) = frame, text.isEmpty {
        reply.sendText(#"{"tokens":[{"text":"Hello","is_final":true},{"text":"<fin>","is_final":true},{"text":" <end> ","is_final":true},{"text":"<b>","is_final":true},{"text":" world","is_final":true}]}"#)
        reply.sendText(#"{"finished":true}"#)
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))

    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )

    try await provider.beginRealtime()
    provider.enqueuePCM16(Data(repeating: 4, count: 1_600))
    _ = await server.wait { $0.binaryFrames.count == 1 }

    let transcript = try await provider.endRealtime()
    #expect(transcript == "Hello<b> world")
  }

  @Test func updateSettingsAppliesPromptLanguageAndVocabularyOverrides() async throws {
    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      vocabularyProvider: { "FallbackTerm" },
      languageProvider: { "en" },
      realtimeOptions: .dictation
    )

    let tooLong = String(repeating: "x", count: VoiceVocabularyKeyterms.maxCharactersPerTerm + 5)
    await provider.updateSettings(TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!,
      model: "soniox-streaming",
      language: "ja",
      vocabularyTerms: ["WonderWhisper", "  ", tooLong, "kubectl"]
    ))

    let start = try await provider.startRequest(apiKey: Self.testKey)
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(start.message.utf8)) as? [String: Any]
    )
    #expect(json["language_hints"] as? [String] == ["ja"])
    let context = try #require(json["context"] as? [String: Any])
    #expect(context["terms"] as? [String] == ["WonderWhisper", "kubectl"])

    // Clearing prompt overrides restores fallback providers.
    await provider.updateSettings(TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!,
      model: "soniox-streaming",
      language: nil,
      vocabularyTerms: []
    ))
    let fallbackStart = try await provider.startRequest(apiKey: Self.testKey)
    let fallbackJSON = try #require(
      JSONSerialization.jsonObject(with: Data(fallbackStart.message.utf8)) as? [String: Any]
    )
    #expect(fallbackJSON["language_hints"] as? [String] == ["en"])
    let fallbackContext = try #require(fallbackJSON["context"] as? [String: Any])
    #expect(fallbackContext["terms"] as? [String] == ["FallbackTerm"])
  }

  @Test func abruptEndUtteranceDeliversFinalWordWithoutTrailingSilence() async throws {
    // Simulates speech that stops abruptly on the final syllable with zero trailing pause:
    // the server holds the final word ("unclipped") until it receives BOTH the last audio
    // chunk and the empty-string end-of-audio frame, proving endRealtime() flushes every
    // queued audio byte before signalling end-of-stream and waits for final tokens.
    let expectedChunks = 5
    let chunkSize = 3_200
    let receivedBytes = AtomicIntBox()

    let server = try SonioxScriptedWebSocketServer { frame, reply in
      switch frame {
      case .binary(let count):
        let total = receivedBytes.add(count)
        if total == chunkSize {
          reply.sendText(#"{"tokens":[{"text":"Abrupt","is_final":true},{"text":" ending","is_final":false}]}"#)
        }
      case .text(let text) where text.isEmpty:
        let total = receivedBytes.value
        if total == expectedChunks * chunkSize {
          reply.sendText(#"{"tokens":[{"text":" ending","is_final":true},{"text":" stays","is_final":true},{"text":" unclipped","is_final":true}],"total_audio_proc_ms":500,"final_audio_proc_ms":500}"#)
        }
        reply.sendText(#"{"finished":true}"#)
      default:
        break
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))

    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )

    try await provider.beginRealtime()
    for index in 0..<expectedChunks {
      provider.enqueuePCM16(Data(repeating: UInt8(index + 1), count: chunkSize))
    }
    // Call endRealtime() immediately with zero trailing pause or silence frames.
    let transcript = try await provider.endRealtime()

    #expect(server.binaryFrames == Array(repeating: chunkSize, count: expectedChunks))
    #expect(server.textFrames.last == "")
    #expect(transcript == "Abrupt ending stays unclipped")
  }

  @Test(
    .enabled(
      if: ProcessInfo.processInfo.environment["WW_SONIOX_ABRUPT_END_LIVE"] == "1"
        && !(ProcessInfo.processInfo.environment["SONIOX_API_KEY"] ?? "").isEmpty,
      "Set TEST_RUNNER_WW_SONIOX_ABRUPT_END_LIVE=1 and TEST_RUNNER_SONIOX_API_KEY to verify live abrupt-end final word preservation."
    )
  )
  func liveAbruptEndUtterancePreservesFinalWordWithoutTrailingSilence() async throws {
    let apiKey = try #require(ProcessInfo.processInfo.environment["SONIOX_API_KEY"])
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("soniox-abrupt-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: tempURL) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = [
      "-v", "Samantha",
      "-o", tempURL.path,
      "--data-format=LEI16@16000",
      "Confirm the final word stays completely unclipped"
    ]
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let audioFile = try AVAudioFile(forReading: tempURL)
    let count = AVAudioFrameCount(audioFile.length)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: count))
    try audioFile.read(into: buffer)
    let channel = try #require(buffer.floatChannelData?.pointee)
    let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))

    // Trim EVERY sample of trailing silence right up to the final spoken phoneme (> 0.015 amplitude).
    let lastSpokenIndex = try #require(samples.lastIndex(where: { abs($0) > 0.015 }))
    let abruptSamples = Array(samples[0...lastSpokenIndex])
    let pcmData = MeetingTranscriptionService.pcm16Data(samples: abruptSamples)

    let provider = SonioxStreamingProvider(
      apiKeyProvider: { apiKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation
    )
    await provider.setInputSampleRate(16_000)
    try await provider.beginRealtime()

    let chunkBytes = 3_200 // 100 ms at 16 kHz mono PCM16
    for offset in stride(from: 0, to: pcmData.count, by: chunkBytes) {
      let end = min(offset + chunkBytes, pcmData.count)
      provider.enqueuePCM16(pcmData.subdata(in: offset..<end))
      try await Task.sleep(nanoseconds: 100_000_000)
    }

    // Stop immediately on the final spoken sample with zero trailing silence.
    let transcript = try await provider.endRealtime()
    let normalized = transcript.lowercased()
    #expect(normalized.contains("unclipped"), "Expected final word 'unclipped', got: '\(transcript)'")
  }

  @Test func vocabularyParserHandlesNewlinesDeduplicatesAndCapsTerms() {
    let lines = (1...120).map { "Term\($0)" }
    let raw = "Alpha, alpha\nBeta\r\nGamma, " + lines.joined(separator: "\n")
    let parsed = SonioxStreamingProvider.terms(fromCommaSeparated: raw)
    #expect(parsed.count == VoiceVocabularyKeyterms.maxTerms)
    #expect(parsed.prefix(3) == ["Alpha", "Beta", "Gamma"])
  }
}

private final class AtomicIntBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = 0
  var value: Int { lock.withLock { stored } }
  func add(_ delta: Int) -> Int {
    lock.withLock {
      stored += delta
      return stored
    }
  }
}

private final class RecordedStrings: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  var values: [String] { lock.withLock { items } }
  func append(_ value: String) { lock.withLock { items.append(value) } }
}

private final class SonioxScriptedWebSocketServer: @unchecked Sendable {
  enum Frame: Equatable {
    case text(String)
    case binary(Int)
  }

  struct Reply: Sendable {
    private let connection: NWConnection

    init(connection: NWConnection) {
      self.connection = connection
    }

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
  private let queue = DispatchQueue(label: "SonioxScriptedWebSocketServer")
  private let listener: NWListener
  private let onFrame: @Sendable (Frame, Reply) -> Void
  private var receivedText: [String] = []
  private var receivedBinary: [Int] = []
  private var connections: [NWConnection] = []

  var textFrames: [String] { lock.withLock { receivedText } }
  var binaryFrames: [Int] { lock.withLock { receivedBinary } }

  init(onFrame: @escaping @Sendable (Frame, Reply) -> Void) throws {
    self.onFrame = onFrame
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let options = NWProtocolWebSocket.Options()
    options.autoReplyPing = true
    options.setClientRequestHandler(queue) { _, _ in
      NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
    }
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    listener = try NWListener(using: parameters, on: .any)
  }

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

  func wait(timeout: TimeInterval = 5, until condition: (SonioxScriptedWebSocketServer) -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition(self) { return true }
      try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return condition(self)
  }

  private func accept(_ connection: NWConnection) {
    lock.withLock { connections.append(connection) }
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
          let text = String(decoding: data ?? Data(), as: UTF8.self)
          lock.withLock { self.receivedText.append(text) }
          onFrame(.text(text), reply)
        case .binary:
          let count = data?.count ?? 0
          lock.withLock { self.receivedBinary.append(count) }
          onFrame(.binary(count), reply)
        default:
          break
        }
      }
      receiveFrame(on: connection)
    }
  }
}
