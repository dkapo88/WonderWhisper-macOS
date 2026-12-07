import Foundation
import Testing
@testable import WonderWhisper

/// OpenAI retired the GPT-4o transcribe family and Whisper 1 (shutdown 26 February 2027).
/// Saved settings, prompt overrides and requests must all move to GPT Transcribe.
@Suite(.serialized)
struct OpenRouterVoiceModelTests {
  private static let testKey = "test-openrouter-key"
  private static let retiredIDs = [
    "openai/gpt-4o-mini-transcribe",
    "openai/gpt-4o-transcribe",
    "openai/whisper-1",
    "openai/gpt-4o-mini-transcribe-2025-12-15",
    "openai/gpt-4o-mini-transcribe-2025-03-20",
    "openai/gpt-4o-transcribe-diarize",
    " OpenAI/GPT-4o-Mini-Transcribe "
  ]
  /// The same IDs typed without the `openai/` prefix into Settings' free-text field or the menu
  /// bar's custom ID prompt.
  private static let bareRetiredIDs = [
    "whisper-1",
    "gpt-4o-transcribe",
    "gpt-4o-mini-transcribe",
    "gpt-4o-mini-transcribe-2025-12-15",
    "gpt-4o-mini-transcribe-2025-03-20",
    "gpt-4o-transcribe-diarize",
    " Whisper-1 "
  ]

  private static func suite() throws -> UserDefaults {
    try #require(UserDefaults(suiteName: "OpenRouterVoiceModelTests-\(UUID().uuidString)"))
  }

  @Test func defaultIsGPTTranscribe() {
    #expect(AppConfig.defaultOpenRouterTranscriptionModel == "openai/gpt-transcribe")
    #expect(OpenRouterVoiceModel.menuOptions == ["openai/gpt-transcribe"])
    #expect(OpenRouterVoiceModel.displayName(for: "openai/gpt-transcribe") == "GPT Transcribe")
  }

  @Test func retiredModelsUpgradeToGPTTranscribe() {
    for id in Self.retiredIDs {
      #expect(OpenRouterVoiceModel.upgraded(id) == "openai/gpt-transcribe", "\(id)")
    }
  }

  @Test func bareRetiredModelsUpgradeToGPTTranscribeAndRouteToOpenRouter() {
    for id in Self.bareRetiredIDs {
      let model = OpenRouterVoiceModel.upgraded(id)
      #expect(model == "openai/gpt-transcribe", "\(id)")
      // Dictation routes a model ID to OpenRouter by its `vendor/` prefix; a bare ID would not.
      #expect(model.contains("/"), "\(id)")
    }
    // Other bare IDs, such as Groq's Whisper, are not OpenAI's retired models.
    #expect(OpenRouterVoiceModel.upgraded("whisper-large-v3") == "whisper-large-v3")
    #expect(OpenRouterVoiceModel.upgraded("gpt-transcribe") == "gpt-transcribe")
  }

  @Test func savedBareRetiredModelIsMovedAndWrittenBack() throws {
    let key = SimpleDefaultsKey.openRouterTranscriptionModel
    for id in Self.bareRetiredIDs {
      let defaults = try Self.suite()
      defaults.set(id, forKey: key)
      defaults.set("de", forKey: "transcription.language")
      #expect(OpenRouterVoiceModel.loadSaved(defaults: defaults, key: key)
        == "openai/gpt-transcribe", "\(id)")
      #expect(defaults.string(forKey: key) == "openai/gpt-transcribe", "\(id)")
      #expect(defaults.string(forKey: "transcription.language") == "de")
    }
  }

  @Test func currentAndCustomModelsAreKept() {
    #expect(OpenRouterVoiceModel.upgraded("openai/gpt-transcribe") == "openai/gpt-transcribe")
    #expect(OpenRouterVoiceModel.upgraded(" mistralai/voxtral-mini-transcribe ")
      == "mistralai/voxtral-mini-transcribe")
    #expect(OpenRouterVoiceModel.upgraded("x-ai/grok-stt-2.0") == "x-ai/grok-stt-2.0")
    #expect(OpenRouterVoiceModel.upgraded("") == "openai/gpt-transcribe")
    #expect(OpenRouterVoiceModel.upgraded("   ") == "openai/gpt-transcribe")
  }

  @Test func savedRetiredModelIsMovedAndOtherSettingsAreUntouched() throws {
    let defaults = try Self.suite()
    let key = SimpleDefaultsKey.openRouterTranscriptionModel
    defaults.set("openai/whisper-1", forKey: key)
    defaults.set(SimpleVoiceEngine.openRouterTranscription.rawValue, forKey: SimpleDefaultsKey.voiceEngine)
    defaults.set("de", forKey: "transcription.language")

    #expect(OpenRouterVoiceModel.loadSaved(defaults: defaults, key: key)
      == "openai/gpt-transcribe")
    #expect(defaults.string(forKey: key) == "openai/gpt-transcribe")
    #expect(defaults.string(forKey: SimpleDefaultsKey.voiceEngine)
      == SimpleVoiceEngine.openRouterTranscription.rawValue)
    #expect(defaults.string(forKey: "transcription.language") == "de")
  }

  @Test func savedCustomModelAndMissingModelAreNotRewritten() throws {
    let defaults = try Self.suite()
    let key = SimpleDefaultsKey.openRouterTranscriptionModel
    #expect(OpenRouterVoiceModel.loadSaved(defaults: defaults, key: key)
      == "openai/gpt-transcribe")
    #expect(defaults.string(forKey: key) == nil)

    defaults.set("mistralai/voxtral-mini-transcribe", forKey: key)
    #expect(OpenRouterVoiceModel.loadSaved(defaults: defaults, key: key)
      == "mistralai/voxtral-mini-transcribe")
    #expect(defaults.string(forKey: key) == "mistralai/voxtral-mini-transcribe")
  }

  // MARK: - Wire

  /// A request for a retired model (for example a prompt override saved before the upgrade)
  /// goes out as GPT Transcribe with the same body shape, auth header and response parsing.
  @Test func requestSendsGPTTranscribeWithTheSameBodyShape() async throws {
    let reply = try JSONSerialization.data(withJSONObject: [
      "text": "  Please schedule the quarterly review.  ",
      "usage": ["seconds": 5, "cost": 0.000375]
    ])
    let server = try LocalWireServer(mode: .http(responseBody: reply))
    let port = try await server.start()
    defer { server.stop() }
    let endpoint = try #require(URL(string: "http://127.0.0.1:\(port)/api/v1/audio/transcriptions"))

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("OpenRouterVoiceModelTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let audio = directory.appendingPathComponent("clip.wav")
    try (Data(UUID().uuidString.utf8) + Data(count: 256)).write(to: audio)

    let provider = OpenRouterTranscriptionProvider(
      client: OpenRouterHTTPClient(apiKeyProvider: { Self.testKey })
    )
    let text = try await provider.transcribe(
      fileURL: audio,
      settings: TranscriptionSettings(
        endpoint: endpoint,
        model: "openai/gpt-4o-mini-transcribe",
        timeout: 10,
        language: "en"
      )
    )

    #expect(text == "Please schedule the quarterly review.")
    let request = try #require(server.httpRequests.first)
    #expect(request.head.hasPrefix("POST /api/v1/audio/transcriptions "))
    #expect(request.head.lowercased().contains("authorization: bearer \(Self.testKey)"))
    #expect(request.head.lowercased().contains("content-type: application/json"))
    let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    #expect(body["model"] as? String == "openai/gpt-transcribe")
    #expect(body["language"] as? String == "en")
    #expect(body["temperature"] as? Double == 0)
    let input = try #require(body["input_audio"] as? [String: Any])
    #expect(input["format"] as? String == "wav")
    #expect((input["data"] as? String)?.isEmpty == false)
    #expect(Set(body.keys) == ["input_audio", "model", "language", "temperature"])
  }
}
