import Foundation
import Testing
@testable import WonderWhisper

/// Shadow mode for a speculative cleanup request: the streaming preview is compared with the
/// final transcript at three moments and the result goes on the `[Timing]` line. Nothing else
/// may change: one cleanup request, the same pasted text. A real `SonioxStreamingProvider`
/// talks to a loopback server; the cleanup request goes to the replay harness's stub.
@Suite(.serialized)
struct DictationSpeculativeShadowTests {
  private typealias Harness = DictationReplayHarness
  private typealias FakeRecorder = DictationControllerSessionTests.FakeRecorder
  private typealias FakeInserter = DictationControllerSessionTests.FakeInserter

  /// One dictation through the controller with a scripted Soniox stream.
  private struct Session {
    let controller: DictationController
    let soniox: SonioxStreamingProvider
    let server: SonioxScriptedWebSocketServer
    let recorder: FakeRecorder
    let inserter: FakeInserter
    let chat: Harness.ChatEndpoint
    let reports: Harness.Reports
    let prompt: PromptConfiguration?

    func cleanUp() {
      server.stop()
      Harness.ChatStubProtocol.remove(chat)
      if let url = recorder.recordingURL { try? FileManager.default.removeItem(at: url) }
    }
  }

  /// `preview`: the tokens Soniox has sent by the time the key is released (in answer to the
  /// start message). `final`: what it sends when the audio ends, before `finished`.
  private static func session(
    preview: String,
    final: String,
    releaseTail: TimeInterval,
    cleanup: Bool = true,
    conversation: Bool = false
  ) async throws -> Session {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      guard case .text(let text) = frame else { return }
      reply.sendText(text.isEmpty ? final : preview)
      if text.isEmpty { reply.sendText(#"{"finished":true}"#) }
    }
    let port = try await server.start()
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))
    let soniox = SonioxStreamingProvider(
      apiKeyProvider: { "shadow-mode-placeholder-key" },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )
    let chat = Harness.ChatEndpoint(answer: "Cleaned.", status: 200, pace: .real, delay: 0)
    let reports = Harness.Reports()
    let recorder = FakeRecorder(samples: DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25))
    let inserter = FakeInserter()
    let controller = DictationController(
      recorder: recorder,
      transcriber: soniox,
      transcriberSettings: TranscriptionSettings(endpoint: chat.url, model: "soniox-streaming"),
      llm: OpenRouterLLMProvider(
        client: OpenRouterHTTPClient(
          apiKeyProvider: { Harness.apiKey }, session: Harness.ChatStubProtocol.session(for: chat)
        ),
        routingPrefProvider: { "auto" }
      ),
      llmSettings: LLMSettings(endpoint: chat.url, model: "replay/cleanup-model", systemPrompt: "Clean."),
      inserter: inserter,
      releaseTail: releaseTail
    )
    await controller.updateLLMEnabled(cleanup)
    await controller.updateScreenContextEnabled(false)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(false)
    await controller.updateActiveTextFieldEnabled(false)
    await controller.setOnStageTimings { reports.add($0) }
    let prompt = conversation
      ? PromptConfiguration(name: "Chat", systemPrompt: "", userPrompt: "", conversationModeEnabled: true)
      : nil
    await controller.toggle(userPrompt: "", activePrompt: prompt)
    return Session(
      controller: controller, soniox: soniox, server: server, recorder: recorder,
      inserter: inserter, chat: chat, reports: reports, prompt: prompt
    )
  }

  private static func tokens(_ text: String, final: Bool) -> String {
    let token: [String: Any] = ["text": text, "is_final": final]
    let json = (try? JSONSerialization.data(withJSONObject: ["tokens": [token]])) ?? Data()
    return String(decoding: json, as: UTF8.self)
  }

  /// Waits until the provider's preview is `text`: the user has been talking and the words
  /// are on the overlay.
  private static func waitForPreview(_ text: String, in soniox: SonioxStreamingProvider) async -> Bool {
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
      if await soniox.previewTranscriptSnapshot() == text { return true }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return false
  }

  private static func finish(_ session: Session) async throws -> DictationStageTimings {
    await session.controller.finish(userPrompt: "", activePrompt: session.prompt, trigger: nil)
    return try #require(session.reports.stageTimings.last)
  }

  // MARK: - Hits and misses

  /// Everything was final before the key came up and finalisation added nothing: a
  /// speculative request would have been the right one at all three moments.
  @Test func previewThatEqualsTheFinalTranscriptIsAHitAtEveryMoment() async throws {
    let session = try await Self.session(
      preview: Self.tokens("Hello world", final: true), final: #"{"tokens":[]}"#, releaseTail: 0.6
    )
    defer { session.cleanUp() }
    #expect(await Self.waitForPreview("Hello world", in: session.soniox))

    let timings = try await Self.finish(session)

    #expect(timings.specHitKeyUp == true)
    #expect(timings.specHit150ms == true)
    #expect(timings.specHitCaptureStop == true)
    #expect(timings.logLine().hasSuffix(" specHitKeyUp=1 specHit150ms=1 specHitCaptureStop=1"))
    // Log-only: one cleanup request, for the final transcript, and the usual paste.
    #expect(session.chat.requestBodies.count == 1)
    #expect(session.chat.userMessages.first?.first?.contains("Hello world") == true)
    #expect(session.inserter.inserted == ["Cleaned. "])
  }

  /// The last words only arrive with finalisation, after the capture stopped: every snapshot
  /// differs from the final transcript, and the snapshot at the capture stop is the text from
  /// before finalisation, never the final text itself.
  @Test func wordsThatArriveDuringFinalisationAreAMissAtEveryMoment() async throws {
    let session = try await Self.session(
      preview: Self.tokens("Hello wor", final: false),
      final: Self.tokens("Hello world again", final: true),
      releaseTail: 0.6
    )
    defer { session.cleanUp() }
    #expect(await Self.waitForPreview("Hello wor", in: session.soniox))

    let timings = try await Self.finish(session)

    #expect(timings.specHitKeyUp == false)
    #expect(timings.specHit150ms == false)
    #expect(timings.specHitCaptureStop == false)
    #expect(timings.logLine().hasSuffix(" specHitKeyUp=0 specHit150ms=0 specHitCaptureStop=0"))
    // The dictation itself is untouched by the miss: the final transcript was cleaned up.
    #expect(session.chat.requestBodies.count == 1)
    #expect(session.chat.userMessages.first?.first?.contains("Hello world again") == true)
    #expect(session.inserter.inserted == ["Cleaned. "])
  }

  /// The 150 ms snapshot is only taken while the release tail is still running.
  @Test func delayedSnapshotIsSkippedWhenTheTailIsAlreadyOver() async throws {
    let session = try await Self.session(
      preview: Self.tokens("Hello world", final: true), final: #"{"tokens":[]}"#, releaseTail: 0
    )
    defer { session.cleanUp() }
    #expect(await Self.waitForPreview("Hello world", in: session.soniox))

    let timings = try await Self.finish(session)

    #expect(timings.specHitKeyUp == true)
    #expect(timings.specHit150ms == nil)
    #expect(timings.specHitCaptureStop == true)
    #expect(timings.logLine().hasSuffix(" specHitKeyUp=1 specHit150ms=- specHitCaptureStop=1"))
    #expect(DictationSpeculativeShadow.delayedSnapshotAfter == 0.15)
  }

  /// No speculative request could be sent without cleanup or in a conversation, so neither
  /// is measured.
  @Test(arguments: [(false, false), (true, true)])
  func dictationsThatCouldNotBeSpeculatedAreNotMeasured(_ cleanup: Bool, _ conversation: Bool) async throws {
    let session = try await Self.session(
      preview: Self.tokens("Hello world", final: true), final: #"{"tokens":[]}"#,
      releaseTail: 0, cleanup: cleanup, conversation: conversation
    )
    defer { session.cleanUp() }
    #expect(await Self.waitForPreview("Hello world", in: session.soniox))

    let timings = try await Self.finish(session)

    #expect(timings.specHitKeyUp == nil && timings.specHit150ms == nil)
    #expect(timings.specHitCaptureStop == nil)
    #expect(session.inserter.inserted.count == 1)
  }

  /// An engine that transcribes the file has no preview: nothing is measured.
  @Test func fileEnginesReportNoSnapshots() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    let timings = try #require(run.timings)
    #expect(timings.specHitKeyUp == nil && timings.specHit150ms == nil)
    #expect(timings.logLine().hasSuffix(" specHitKeyUp=- specHit150ms=- specHitCaptureStop=-"))
    #expect(harness.chat.requestBodies.count == 1)
  }

  // MARK: - The comparison

  /// Byte for byte: any difference at all would have been a different request.
  @Test func hitNeedsTheSameBytes() {
    func hit(_ snapshot: String?, _ final: String) -> Bool? {
      DictationSpeculativeShadow.isHit(snapshot, finalTranscript: final) { $0 }
    }
    #expect(hit("send the notes", "send the notes") == true)
    #expect(hit("send the note", "send the notes") == false)
    #expect(hit("Send the notes", "send the notes") == false)
    #expect(hit("send the notes ", "send the notes") == false)
    #expect(hit("", "send the notes") == false)
    #expect(hit(nil, "send the notes") == nil)
    // Canonically equal strings are still different bytes.
    #expect(hit("cafe\u{301}", "caf\u{e9}") == false)
  }

  /// The snapshot gets the corrections the final transcript got before it is compared.
  @Test func snapshotIsCorrectedLikeTheFinalTranscript() {
    let corrected: (String) -> String = { $0.replacingOccurrences(of: "wonder whisper", with: "WonderWhisper") }
    #expect(DictationSpeculativeShadow.isHit(
      "open wonder whisper", finalTranscript: "open WonderWhisper", corrected: corrected
    ) == true)
    #expect(DictationSpeculativeShadow.isHit(
      "open wonder whisper", finalTranscript: "open wonder whisper", corrected: corrected
    ) == false)
  }

  /// The three flags are on the line as 1, 0 or -, and never any text.
  @Test func timingLineCarriesTheThreeFlags() {
    var timings = DictationStageTimings(session: 4, engine: "soniox-streaming")
    timings.specHitKeyUp = false
    timings.specHit150ms = true
    let line = timings.logLine()
    #expect(line.contains(" specHitKeyUp=0 specHit150ms=1 specHitCaptureStop=-"))
  }
}
