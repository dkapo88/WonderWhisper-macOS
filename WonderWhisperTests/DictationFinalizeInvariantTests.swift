import Foundation
import Testing
@testable import WonderWhisper

/// End-to-end pins for the finalize safety net: a real `SonioxStreamingProvider` talks to a
/// loopback server, the controller records through a fake recorder, and the Groq stand-in is a
/// fake file transcriber. No network beyond 127.0.0.1 and no audio devices.
@Suite(.serialized)
struct DictationFinalizeInvariantTests {
  private typealias FakeRecorder = DictationControllerSessionTests.FakeRecorder
  private typealias FakeInserter = DictationControllerSessionTests.FakeInserter

  actor RecordingTranscriber: TranscriptionProvider {
    private(set) var requests: [(file: URL, model: String)] = []
    private let reply: String
    init(reply: String) { self.reply = reply }
    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
      requests.append((fileURL, settings.model))
      return reply
    }
  }

  enum StreamEnding: String, CaseIterable {
    case emptyTranscript
    case serverError
    case punctuationOnly
  }

  private static func sonioxServer(ending: StreamEnding) throws -> SonioxScriptedWebSocketServer {
    try SonioxScriptedWebSocketServer { frame, reply in
      guard case .text(let text) = frame, text.isEmpty else { return }
      switch ending {
      case .emptyTranscript:
        reply.sendText(#"{"tokens":[],"finished":true}"#)
      case .serverError:
        reply.sendText(#"{"error_code":500,"error_message":"upstream overloaded"}"#)
      case .punctuationOnly:
        reply.sendText(#"{"tokens":[{"text":"...","is_final":true}],"finished":true}"#)
      }
    }
  }

  private static func spokenServer() throws -> SonioxScriptedWebSocketServer {
    try SonioxScriptedWebSocketServer { frame, reply in
      guard case .text(let text) = frame, text.isEmpty else { return }
      reply.sendText(#"{"tokens":[{"text":"Hello","is_final":true},{"text":" world","is_final":true}]}"#)
      reply.sendText(#"{"finished":true}"#)
    }
  }

  private static func soniox(port: UInt16) throws -> SonioxStreamingProvider {
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))
    return SonioxStreamingProvider(
      apiKeyProvider: { "test-soniox-finalize-key" },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )
  }

  private static func controller(
    recorder: FakeRecorder,
    transcriber: any TranscriptionProvider,
    fileFallback: (any TranscriptionProvider)?,
    inserter: FakeInserter
  ) async throws -> DictationController {
    let endpoint = try #require(URL(string: "wss://localhost"))
    let controller = DictationController(
      recorder: recorder,
      transcriber: transcriber,
      transcriberSettings: TranscriptionSettings(endpoint: endpoint, model: "soniox-streaming"),
      llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
      llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "test"),
      inserter: inserter,
      fileFallbackTranscriber: fileFallback,
      releaseTail: 0
    )
    await controller.updateLLMEnabled(false)
    await controller.updateScreenContextEnabled(false)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(false)
    await controller.updateActiveTextFieldEnabled(false)
    return controller
  }

  private static func speech() -> [Float] { DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25) }

  /// Soniox cannot transcribe files, so when its stream ends with nothing usable (or throws) the
  /// backup recording goes to the Groq fallback, with the model rewritten to a file model.
  @Test(arguments: StreamEnding.allCases)
  func unusableSonioxResultIsRecoveredFromTheBackupRecording(_ ending: StreamEnding) async throws {
    let server = try Self.sonioxServer(ending: ending)
    let port = try await server.start()
    defer { server.stop() }
    let recorder = FakeRecorder(samples: Self.speech())
    let fallback = RecordingTranscriber(reply: "recovered words")
    let inserter = FakeInserter()
    let controller = try await Self.controller(
      recorder: recorder,
      transcriber: try Self.soniox(port: port),
      fileFallback: fallback,
      inserter: inserter
    )

    await controller.toggle(userPrompt: "")
    let backup = try #require(recorder.recordingURL)
    defer { try? FileManager.default.removeItem(at: backup) }
    await controller.finish(userPrompt: "", trigger: nil)

    let requests = await fallback.requests
    #expect(requests.count == 1)
    #expect(requests.first?.file == backup)
    #expect(requests.first?.model == AppConfig.defaultTranscriptionModel)
    #expect(inserter.inserted == ["recovered words "])
  }

  /// A stop-time prompt with its own voice model swaps the controller's transcriber mid-session.
  /// The session must still be finalized by the Soniox stream it started, which heard the audio.
  @Test func swappingTheProviderMidSessionFinalizesTheStreamThatStarted() async throws {
    let server = try Self.spokenServer()
    let port = try await server.start()
    defer { server.stop() }
    let recorder = FakeRecorder(samples: Self.speech())
    let swappedIn = RecordingTranscriber(reply: "from the new provider")
    let fallback = RecordingTranscriber(reply: "from the fallback")
    let inserter = FakeInserter()
    let controller = try await Self.controller(
      recorder: recorder,
      transcriber: try Self.soniox(port: port),
      fileFallback: fallback,
      inserter: inserter
    )

    await controller.toggle(userPrompt: "")
    let backup = try #require(recorder.recordingURL)
    defer { try? FileManager.default.removeItem(at: backup) }
    // A stop-time prompt that names its own file engine replaces the session's transcriber.
    await controller.applySessionOverride(
      DictationConfiguration(
        transcriber: swappedIn,
        transcriberSettings: TranscriptionSettings(
          endpoint: AppConfig.groqAudioTranscriptions,
          model: "whisper-large-v3"
        ),
        llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
        llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "test"),
        llmEnabled: false,
        screenContextEnabled: false,
        screenContextCaptureMode: .text,
        clipboardContextEnabled: false,
        selectedTextEnabled: false,
        activeTextFieldEnabled: false,
        screenImageEnabled: false,
        autoMuteEnabled: false
      ),
      replacingTranscriber: true
    )
    await controller.finish(userPrompt: "", trigger: nil)

    #expect(server.textFrames.contains(""), "the started Soniox stream was never closed")
    #expect(inserter.inserted == ["Hello world "])
    #expect(await swappedIn.requests.isEmpty)
    #expect(await fallback.requests.isEmpty)
  }
}
