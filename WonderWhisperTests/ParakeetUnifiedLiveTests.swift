import Foundation
import AVFoundation
import FluidAudio
import Testing
@testable import WonderWhisper

/// Parakeet Unified Live: the model choice, the provider's live session and the controller's
/// finalize seam, with a fake streaming decoder (no CoreML models, no audio devices).
@Suite(.serialized)
struct ParakeetUnifiedLiveTests {
  actor FakeLiveStream: StreamingAsrManager {
    var displayName: String { "fake live" }
    private(set) var samples = 0
    private(set) var finishes = 0
    private var results: [String]
    private let failure: Error?
    private var partial: (@Sendable (String) -> Void)?

    init(results: [String] = ["live text"], failure: Error? = nil) {
      self.results = results
      self.failure = failure
    }

    func loadModels() async throws {}
    func appendAudio(_ buffer: AVAudioPCMBuffer) throws {
      samples += Int(buffer.frameLength)
      partial?("partial \(samples)")
    }
    func processBufferedAudio() async throws {}
    func finish() async throws -> String {
      finishes += 1
      if let failure { throw failure }
      return results.count > 1 ? results.removeFirst() : results[0]
    }
    func reset() async throws { samples = 0 }
    func cleanup() async {}
    func setPartialTranscriptCallback(_ callback: @escaping @Sendable (String) -> Void) {
      partial = callback
    }
    func getPartialTranscript() -> String { "" }
  }

  final class Previews: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    var all: [String] { lock.withLock { texts } }
    func add(_ text: String) { lock.withLock { texts.append(text) } }
  }

  struct StreamFailed: Error {}

  private let settings = TranscriptionSettings(
    endpoint: URL(string: "https://localhost")!, model: "parakeet-local"
  )

  private func makeProvider(
    _ stream: FakeLiveStream,
    selected: ParakeetModelKind = .unifiedLive,
    installed: Bool = true
  ) -> ParakeetTranscriptionProvider {
    ParakeetTranscriptionProvider(
      boostingEnabled: { false },
      vocabularyTerms: { [] },
      isInstalled: { _ in installed },
      selectedModel: { selected },
      backendLoader: { _ in .streaming(stream) }
    )
  }

  private static func pcm16(samples: Int) -> Data {
    Data(count: samples * MemoryLayout<Int16>.size)
  }

  // MARK: - Model choice

  @Test func unifiedLiveIsItsOwnStoredChoiceAndModelId() {
    #expect(ParakeetModelKind(storedValue: "unified-live") == .unifiedLive)
    #expect(ParakeetModelKind(modelIdentifier: "parakeet-unified-live") == .unifiedLive)
    #expect(ParakeetModelKind(modelIdentifier: "parakeet-unified") == .unified)
    #expect(ParakeetModelKind.unifiedLive.transcriptionModelIdentifier == "parakeet-unified-live")
    #expect(ParakeetModelKind.newInstallDefault == .barkClean)
  }

  @Test func unifiedLiveNeedsOnlyTheStreamingEncoderBesideUnifiedsSharedFiles() {
    let live = Set(ParakeetModelKind.unifiedLive.requiredFiles)
    #expect(live.contains(ModelNames.ParakeetUnified.streamingEncoderInt8File))
    #expect(!live.contains(ModelNames.ParakeetUnified.offlineEncoderInt8File))
    #expect(live.contains(ModelNames.ParakeetUnified.decoderFile))
    #expect(ParakeetModelKind.unifiedLive.folderName == ParakeetModelKind.unified.folderName)
    #expect(!ParakeetModelKind.unifiedLive.usesUnifiedBackend)
  }

  @Test func onlyUnifiedLiveShowsTheLiveOverlayForParakeet() {
    #expect(SimpleVoiceEngine.parakeetLocal.showsLiveTranscript(parakeetModel: .unifiedLive))
    #expect(!SimpleVoiceEngine.parakeetLocal.showsLiveTranscript(parakeetModel: .unified))
    #expect(!SimpleVoiceEngine.parakeetLocal.showsLiveTranscript(parakeetModel: .barkClean))
    #expect(!SimpleVoiceEngine.qwenLocal.showsLiveTranscript(parakeetModel: .unifiedLive))
    #expect(SimpleVoiceEngine.sonioxStreaming.showsLiveTranscript(parakeetModel: .barkClean))
  }

  // MARK: - Provider

  @Test func aLiveSessionDecodesRecorderAudioAndSettlesOnce() async throws {
    let stream = FakeLiveStream()
    let provider = makeProvider(stream)
    let previews = Previews()
    await provider.setOnLivePreview { previews.add($0) }

    #expect(await provider.beginLiveStream(settings: settings))
    provider.enqueuePCM16(Self.pcm16(samples: 1_600))
    provider.enqueuePCM16(Self.pcm16(samples: 1_600))
    let text = try await provider.endLiveStream()

    #expect(text == "live text")
    #expect(await stream.samples == 3_200)
    #expect(await stream.finishes == 1)
    #expect(previews.all.first == "")
    #expect(previews.all.last == "partial 3200")
    #expect(await provider.loadedKindForTesting == .unifiedLive)
  }

  @Test func otherModelsAndAMissingModelNeverStream() async {
    let batch = makeProvider(FakeLiveStream(), selected: .unified)
    #expect(await batch.beginLiveStream(settings: settings) == false)
    let missing = makeProvider(FakeLiveStream(), installed: false)
    #expect(await missing.beginLiveStream(settings: settings) == false)
  }

  @Test func aFailedStreamThrowsSoTheCallerFallsBack() async {
    let provider = makeProvider(FakeLiveStream(failure: StreamFailed()))
    #expect(await provider.beginLiveStream(settings: settings))
    provider.enqueuePCM16(Self.pcm16(samples: 1_600))
    await #expect(throws: StreamFailed.self) { try await provider.endLiveStream() }
  }

  @Test func aSavedRecordingRunsThroughTheSameStreamingDecoder() async throws {
    let stream = FakeLiveStream(results: ["from file"])
    let provider = makeProvider(stream)
    let url = try DictationAudioFixtures.writeWAV(
      DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25), to: DictationAudioFixtures.temporaryURL()
    )
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(try await provider.transcribe(fileURL: url, settings: settings) == "from file")
    #expect(await stream.samples == 8_000)
  }

  // MARK: - Controller

  private func runDictation(with stream: FakeLiveStream) async -> [String] {
    let recorder = DictationControllerSessionTests.FakeRecorder(
      samples: DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25)
    )
    let inserter = DictationControllerSessionTests.FakeInserter()
    let controller = DictationController(
      recorder: recorder,
      transcriber: makeProvider(stream),
      transcriberSettings: settings,
      llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
      llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "test"),
      inserter: inserter,
      releaseTail: 0
    )
    await controller.updateLLMEnabled(false)
    await controller.updateScreenContextEnabled(false)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(false)
    await controller.updateActiveTextFieldEnabled(false)
    await controller.toggle(userPrompt: "")
    await controller.finish(userPrompt: "")
    if let url = recorder.recordingURL { try? FileManager.default.removeItem(at: url) }
    return inserter.inserted
  }

  @Test func theControllerPastesTheStreamsTextWithNoSecondPass() async {
    let stream = FakeLiveStream(results: ["live text"])
    #expect(await runDictation(with: stream) == ["live text "])
    #expect(await stream.finishes == 1)
  }

  @Test func anEmptyStreamRecoversFromTheBackupRecording() async {
    let stream = FakeLiveStream(results: ["", "recovered"])
    #expect(await runDictation(with: stream) == ["recovered "])
    #expect(await stream.finishes == 2)
  }
}
