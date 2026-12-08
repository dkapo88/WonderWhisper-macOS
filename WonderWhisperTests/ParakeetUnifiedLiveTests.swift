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

  /// Thread-safe recorder of values (backend loads, live-flag changes) and a settable selection.
  final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    var all: [T] { lock.withLock { items } }
    func add(_ item: T) { lock.withLock { items.append(item) } }
  }

  final class Selection: @unchecked Sendable {
    private let lock = NSLock()
    private var kind: ParakeetModelKind
    init(_ kind: ParakeetModelKind) { self.kind = kind }
    var current: ParakeetModelKind {
      get { lock.withLock { kind } }
      set { lock.withLock { kind = newValue } }
    }
  }

  struct StreamFailed: Error {}

  private let settings = TranscriptionSettings(
    endpoint: URL(string: "https://localhost")!, model: "parakeet-local"
  )

  private func makeProvider(
    _ stream: FakeLiveStream,
    selected: ParakeetModelKind = .unifiedLive,
    installed: Bool = true,
    loads: Box<ParakeetModelKind>? = nil
  ) -> ParakeetTranscriptionProvider {
    ParakeetTranscriptionProvider(
      boostingEnabled: { false },
      vocabularyTerms: { [] },
      isInstalled: { _ in installed },
      selectedModel: { selected },
      backendLoader: { kind in
        loads?.add(kind)
        return .streaming(stream)
      }
    )
  }

  /// A dictation provider that stays resident while selected, with a selection that can change.
  private func makeResidentProvider(
    _ stream: FakeLiveStream, selection: Selection, loads: Box<ParakeetModelKind>
  ) -> ParakeetTranscriptionProvider {
    ParakeetTranscriptionProvider(
      residency: .whileSelected,
      boostingEnabled: { false },
      vocabularyTerms: { [] },
      isInstalled: { _ in true },
      selectedModel: { selection.current },
      backendLoader: { kind in
        loads.add(kind)
        return kind == .unifiedLive ? .streaming(stream) : .tdt(AsrManager())
      },
      prewarmRunner: { _ in }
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

  // MARK: - Provider

  @Test func aLiveSessionDecodesRecorderAudioAndSettlesOnce() async throws {
    let stream = FakeLiveStream()
    let provider = makeProvider(stream)
    let previews = Box<String>()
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

  @Test func aSelectionChangeDuringALiveDictationLoadsNothingNowOrLater() async throws {
    let stream = FakeLiveStream()
    let selection = Selection(.unifiedLive)
    let loads = Box<ParakeetModelKind>()
    let provider = makeResidentProvider(stream, selection: selection, loads: loads)
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()

    #expect(await provider.beginLiveStream(settings: settings))
    provider.enqueuePCM16(Self.pcm16(samples: 1_600))
    selection.current = .barkClean
    await provider.setSelected(true)
    #expect(try await provider.endLiveStream() == "live text")
    // Still finalising (the WAV fallback could run): a change here loads nothing either.
    await provider.setSelected(true)
    await provider.endLiveDictation()
    await provider.waitForBackgroundWorkForTesting()
    #expect(loads.all == [.unifiedLive])

    // The new model loads on its next use, like any cold model.
    await provider.warmUp()
    #expect(loads.all == [.unifiedLive, .barkClean])
  }

  @Test func keyDownWarmUpLoadsTheDictationsModelNotTheGlobalOne() async {
    let loads = Box<ParakeetModelKind>()
    let provider = makeProvider(FakeLiveStream(), selected: .barkClean, loads: loads)
    let live = TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!, model: "parakeet-unified-live"
    )
    await provider.warmUp(requestedAt: nil, settings: live)
    #expect(loads.all == [.unifiedLive])
  }

  // MARK: - Controller

  private func runDictation(
    with stream: FakeLiveStream,
    transcriber: TranscriptionProvider? = nil,
    liveFlags: Box<Bool>? = nil,
    loads: Box<ParakeetModelKind>? = nil,
    duringRecording: (DictationController) async -> Void = { _ in }
  ) async -> [String] {
    let recorder = DictationControllerSessionTests.FakeRecorder(
      samples: DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25)
    )
    let inserter = DictationControllerSessionTests.FakeInserter()
    let controller = DictationController(
      recorder: recorder,
      transcriber: transcriber ?? makeProvider(stream, loads: loads),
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
    if let liveFlags { await controller.setOnParakeetLiveChange { liveFlags.add($0) } }
    await controller.toggle(userPrompt: "")
    await duringRecording(controller)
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
    let provider = makeProvider(stream)
    #expect(await runDictation(with: stream, transcriber: provider) == ["recovered "])
    #expect(await stream.finishes == 2)
    // The live hold ends only once the dictation, WAV fallback included, has its text.
    #expect(await provider.liveDictationActiveForTesting == false)
  }

  @Test func cloudEnginesShowAtRecordingStartAndParakeetOnlyFromItsLiveSession() {
    for engine in SimpleVoiceEngine.allCases {
      #expect(!StreamingTranscriptOverlay.isShown(false, engine, true))
      #expect(StreamingTranscriptOverlay.isShown(true, engine, false) == engine.showsLiveTranscript)
      #expect(StreamingTranscriptOverlay.isShown(true, engine, true))
    }
  }

  @Test func theParakeetLiveFlagFollowsTheCapturedSessionOnly() async {
    let flags = Box<Bool>()
    _ = await runDictation(with: FakeLiveStream(), liveFlags: flags)
    #expect(flags.all.contains(true) && flags.all.last == false)

    let batchFlags = Box<Bool>()
    let batch = DictationControllerConfigurationTests.NamedTranscriber("batch")
    #expect(await runDictation(with: FakeLiveStream(), transcriber: batch, liveFlags: batchFlags)
      == ["batch "])
    #expect(!batchFlags.all.contains(true))
  }

  @Test func aStopTimeVoiceOverrideLeavesTheLiveDictationAlone() async {
    let stream = FakeLiveStream(results: ["", "recovered"])
    let loads = Box<ParakeetModelKind>()
    let other = DictationControllerConfigurationTests.NamedTranscriber("other")
    let override = DictationControllerConfigurationTests()
      .configuration(other, model: "parakeet-bark-clean")
    let inserted = await runDictation(with: stream, loads: loads) { controller in
      await controller.applySessionOverride(override, replacingTranscriber: true, languageOverride: "fr")
    }
    #expect(inserted == ["recovered "])
    #expect(loads.all == [.unifiedLive])
    #expect(await other.models.isEmpty)
  }
}
