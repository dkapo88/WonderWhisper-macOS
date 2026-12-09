import AVFoundation
import Foundation
import Network
import Testing
@testable import WonderWhisper

// MARK: - Always-on harness self-tests (fast, offline, zero network)

@Suite(.serialized)
struct TranscriptionBenchmarkHarnessTests {
  @Test func corpusSynthesizesQuietNoisySilentAndMeetingFixtures() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-bench-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let clips = try TranscriptionBenchmarkCorpus.synthesizeDictationClips(in: dir)
    #expect(clips.count == 5)
    for clip in clips {
      #expect(FileManager.default.fileExists(atPath: clip.wavURL.path))
      #expect(clip.durationSeconds > 0.5)
      #expect(!clip.samples.isEmpty)
      #expect(clip.pcm16Data.count == clip.samples.count * 2)
    }

    let silentClip = try #require(clips.first { $0.spec.kind == .silent })
    let silentAnalysis = try #require(DictationSilenceGate.analyze(fileURL: silentClip.wavURL))
    #expect(silentAnalysis.isSilent)

    let quietClip = try #require(clips.first { $0.spec.kind == .quietDictation })
    let quietAnalysis = try #require(DictationSilenceGate.analyze(fileURL: quietClip.wavURL))
    #expect(!quietAnalysis.isSilent, "quiet dictation must still pass the -50 dBFS silence gate")

    let meeting = try TranscriptionBenchmarkCorpus.synthesizeMeetingFixture(in: dir)
    #expect(meeting.audioFilenames.count == 2)
    #expect(meeting.durationSeconds >= 17)
    #expect(meeting.microphoneSamples.count == meeting.systemSamples.count)
  }

  @Test func werAndSummaryStatisticsAreAccurate() {
    #expect(BenchmarkMetrics.wordErrorRate(
      reference: "Send the slides to Priya Raman.",
      hypothesis: "send the slides to priya raman"
    ) == 0)
    #expect(BenchmarkMetrics.wordErrorRate(
      reference: "one two three four",
      hypothesis: "one two five four"
    ) == 25.0)

    let summary = BenchmarkMetrics.summarize([10, 20, 30, 40, 50])
    #expect(summary?.median == 30)
    #expect(summary?.min == 10)
    #expect(summary?.max == 50)
    #expect(summary?.iqr == 20)
  }

  @Test func missingAPIKeySkipsCloudProviderCleanly() {
    #expect(TranscriptionBackendBenchmarkTests.apiKey(named: "WW_NONEXISTENT_KEY_XYZ") == nil)
  }
}

// MARK: - Opt-in repeatable transcription backend benchmark suite

/// Opt-in benchmark harness measuring latency, WER, bytes sent, CPU, memory and failure
/// behaviour across every WonderWhisper transcription route.
///
/// Run via `./Scripts/benchmark-transcription.sh` or:
/// `TEST_RUNNER_WW_TRANSCRIPTION_BENCH=1 xcodebuild test -only-testing:WonderWhisperTests/TranscriptionBackendBenchmarkTests`
@Suite(.serialized)
struct TranscriptionBackendBenchmarkTests {
  private static let env = ProcessInfo.processInfo.environment
  private static let enabled = env["WW_TRANSCRIPTION_BENCH"] == "1"
  private static let requestedRoutes: Set<String> = {
    let raw = env["WW_TRANSCRIPTION_BENCH_ROUTES"] ?? "all"
    return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
  }()
  private static let runs = max(1, Int(env["WW_TRANSCRIPTION_BENCH_RUNS"] ?? "") ?? 3)
  private static let outputDirectory = URL(
    fileURLWithPath: env["WW_TRANSCRIPTION_BENCH_OUT"] ?? "/tmp/ww-transcription-bench",
    isDirectory: true
  )

  static func apiKey(named name: String) -> String? {
    guard let value = ProcessInfo.processInfo.environment[name] else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func shouldRun(_ route: String) -> Bool {
    requestedRoutes.contains("all") || requestedRoutes.contains(route.lowercased())
  }

  // MARK: - Result models

  struct RunSample: Codable, Sendable {
    let clipID: String
    let runIndex: Int
    let audioSeconds: Double
    let connectMs: Double?
    let ttfpMs: Double?
    let ttfaMs: Double?
    let e2eMs: Double
    let werPct: Double?
    let bytesSent: Int
    let cpuMs: Double
    let rssMB: Double
    let note: String?
  }

  struct RouteSummary: Codable, Sendable {
    let route: String
    let status: String // "ran", "skipped", "error"
    let reason: String?
    let runs: Int
    let connectMs: BenchmarkMetrics.Summary?
    let ttfpMs: BenchmarkMetrics.Summary?
    let ttfaMs: BenchmarkMetrics.Summary?
    let e2eMs: BenchmarkMetrics.Summary?
    let werPct: BenchmarkMetrics.Summary?
    let totalBytesSent: Int
    let cpuMs: BenchmarkMetrics.Summary?
    let rssMB: BenchmarkMetrics.Summary?
    let samples: [RunSample]
  }

  struct OfflineStageResult: Codable, Sendable {
    let stage: String
    let iterations: Int
    let latencyMs: BenchmarkMetrics.Summary?
    let cpuMs: BenchmarkMetrics.Summary?
    let detail: String
  }

  struct FailureScenarioResult: Codable, Sendable {
    let scenario: String
    let elapsedMs: Double
    let recovered: Bool
    let attempts: Int
    let bytesSent: Int
    let detail: String
  }

  struct FullReport: Codable, Sendable {
    let timestamp: String
    let runsPerClip: Int
    let routes: [RouteSummary]
    let offlineStages: [OfflineStageResult]
    let failureScenarios: [FailureScenarioResult]
  }

  // MARK: - Main entry point

  @Test(.enabled(if: enabled))
  func runFullBenchmark() async throws {
    try FileManager.default.createDirectory(at: Self.outputDirectory, withIntermediateDirectories: true)
    let workDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-bench-work-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workDir) }

    let clips = try TranscriptionBenchmarkCorpus.synthesizeDictationClips(in: workDir)
    let speechClips = clips.filter { $0.spec.kind != .silent }
    let meeting = try TranscriptionBenchmarkCorpus.synthesizeMeetingFixture(in: workDir)

    var routes: [RouteSummary] = []
    var offlineStages: [OfflineStageResult] = []
    var failureScenarios: [FailureScenarioResult] = []

    if Self.shouldRun("offline") {
      offlineStages = runOfflineStageBenchmarks(clips: clips, meeting: meeting)
      failureScenarios = await runFailureAndFallbackScenarios(clips: clips, workDir: workDir)
    }

    if Self.shouldRun("soniox-dictation") {
      routes.append(await benchmarkSonioxDictation(clips: speechClips))
    }
    if Self.shouldRun("groq") {
      routes.append(await benchmarkGroq(clips: speechClips, workDir: workDir))
    }
    if Self.shouldRun("xai-batch") {
      routes.append(await benchmarkXAIBatch(clips: speechClips, workDir: workDir))
    }
    for (route, model) in [
      ("cohere", AppConfig.cohereTranscribe2Model), ("cohere-nano", AppConfig.cohereTranscribe2NanoModel)
    ] where Self.shouldRun(route) {
      routes.append(await benchmarkCohere(route: route, model: model, clips: speechClips, workDir: workDir))
    }
    if Self.shouldRun("xai-streaming") {
      routes.append(await benchmarkXAIStreaming(clips: speechClips))
    }
    if Self.shouldRun("openrouter") {
      routes.append(await benchmarkOpenRouter(clips: speechClips, workDir: workDir))
    }
    if Self.shouldRun("parakeet-local") {
      routes.append(contentsOf: await benchmarkParakeetLocal(clips: speechClips))
    }
    if Self.shouldRun("qwen-local") {
      routes.append(await benchmarkQwenLocal(clips: speechClips))
    }
    if Self.shouldRun("cohere-nano-local") {
      routes.append(await benchmarkCohereNanoLocal(clips: speechClips))
    }
    if Self.shouldRun("meeting-soniox") {
      routes.append(await benchmarkMeetingSoniox(meeting: meeting))
    }
    if Self.shouldRun("meeting-grok") {
      routes.append(await benchmarkMeetingGrok(meeting: meeting))
    }
    if Self.shouldRun("meeting-parakeet") {
      routes.append(await benchmarkMeetingParakeet(meeting: meeting))
    }
    if Self.shouldRun("meeting-soniox-async") {
      routes.append(await benchmarkMeetingSonioxAsync(meeting: meeting))
    }

    let report = FullReport(
      timestamp: ISO8601DateFormatter().string(from: Date()),
      runsPerClip: Self.runs,
      routes: routes,
      offlineStages: offlineStages,
      failureScenarios: failureScenarios
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let jsonData = try encoder.encode(report)
    try jsonData.write(to: Self.outputDirectory.appendingPathComponent("results.json"))

    let markdown = Self.renderMarkdown(report)
    try markdown.write(
      to: Self.outputDirectory.appendingPathComponent("report.md"),
      atomically: true,
      encoding: .utf8
    )
    print(markdown)
  }

  // MARK: - Offline pipeline stages

  private func runOfflineStageBenchmarks(
    clips: [GeneratedBenchmarkClip],
    meeting: GeneratedMeetingFixture
  ) -> [OfflineStageResult] {
    var results: [OfflineStageResult] = []
    let iterations = 15

    if let longClip = clips.first(where: { $0.spec.kind == .longDictation }) {
      results.append(measureStage(
        "DictationSilenceGate.analyze (long WAV)",
        iterations: iterations,
        detail: String(format: "%.1fs WAV (%d KB)", longClip.durationSeconds, longClip.fileBytes / 1024)
      ) {
        _ = DictationSilenceGate.analyze(fileURL: longClip.wavURL)
      })

      results.append(measureStage(
        "TranscriptionCache.key (double-read overhead)",
        iterations: iterations,
        detail: String(format: "%.1fs WAV", longClip.durationSeconds)
      ) {
        _ = TranscriptionCache.shared.lookupKey(
          for: longClip.wavURL,
          provider: "groq",
          model: AppConfig.defaultTranscriptionModel,
          language: "en",
          context: "reprocess"
        )
      })
    }

    // 60 s of 16 kHz audio for meeting DSP stages.
    let oneMinuteSamples = Array(repeating: meeting.microphoneSamples, count: 4).flatMap { $0 }.prefix(960_000)
    let oneMinute = Array(oneMinuteSamples)
    let oneMinuteChunks: [MeetingAudioChunk] = stride(from: 0, to: oneMinute.count, by: 1_600).map { offset in
      let end = min(offset + 1_600, oneMinute.count)
      return MeetingAudioChunk(
        source: .microphone,
        samples: Array(oneMinute[offset..<end]),
        startTime: Double(offset) / 16_000.0,
        duration: Double(end - offset) / 16_000.0
      )
    }

    results.append(measureStage(
      "MeetingTranscriptionService.pcm16Data (60s)",
      iterations: 10,
      detail: "960,000 samples Float32 -> PCM16"
    ) {
      _ = MeetingTranscriptionService.pcm16Data(samples: oneMinute)
    })

    results.append(measureStage(
      "MeetingMicrophoneGate + AutoGain (60s, normal)",
      iterations: 5,
      detail: "600 x 100ms chunks"
    ) {
      var gate = MeetingMicrophoneGate(mode: .normal)
      for chunk in oneMinuteChunks {
        _ = gate.process(chunk)
      }
      _ = gate.flush()
    })

    results.append(measureStage(
      "MeetingMicrophoneGate + AutoGain (60s, strict)",
      iterations: 5,
      detail: "600 x 100ms chunks"
    ) {
      var gate = MeetingMicrophoneGate(mode: .strict)
      for chunk in oneMinuteChunks {
        _ = gate.process(chunk)
      }
      _ = gate.flush()
    })

    let sysChunks: [MeetingAudioChunk] = oneMinuteChunks.map {
      MeetingAudioChunk(source: .systemAudio, samples: $0.samples, startTime: $0.startTime, duration: $0.duration)
    }
    results.append(measureStage(
      "MeetingStereoAligner + interleavedPCM16 (60s)",
      iterations: 5,
      detail: "2 x 600 chunks -> stereo PCM16"
    ) {
      let aligner = MeetingStereoAligner()
      var totalBytes = 0
      for i in 0..<oneMinuteChunks.count {
        for frame in aligner.ingest(oneMinuteChunks[i]) { totalBytes += frame.interleavedPCM16.count }
        for frame in aligner.ingest(sysChunks[i]) { totalBytes += frame.interleavedPCM16.count }
      }
      for frame in aligner.finish() { totalBytes += frame.interleavedPCM16.count }
      precondition(totalBytes > 0)
    })

    let longTranscript = Array(repeating: TranscriptionBenchmarkCorpus.dictationClips[1].reference, count: 6)
      .joined(separator: " ")
    let vocabList = (1...50).map { "TermAlpha\($0)" }.joined(separator: ", ") + ", WonderWhisper, Priya, Soniox, Groq"
    let rules = (1...30).map { "typo\($0) -> TermAlpha\($0)" }.joined(separator: "\n")

    results.append(measureStage(
      "VocabularyTextCorrector.apply (300w, 54 terms)",
      iterations: 20,
      detail: "\(longTranscript.count) chars"
    ) {
      _ = VocabularyTextCorrector.apply(to: longTranscript, vocabulary: vocabList)
    })

    results.append(measureStage(
      "TextReplacement.apply (300w, 30 rules)",
      iterations: 20,
      detail: "30 word-boundary regex rules"
    ) {
      _ = TextReplacement.apply(to: longTranscript, withRules: rules)
    })

    results.append(measureStage(
      "QwenASRManager.degenerateReason (long text)",
      iterations: 10,
      detail: "\(longTranscript.count) chars"
    ) {
      _ = QwenASRManager.degenerateReason(longTranscript, sampleCount: 16_000 * 120)
    })

    return results
  }

  private func measureStage(
    _ name: String,
    iterations: Int,
    detail: String,
    work: () -> Void
  ) -> OfflineStageResult {
    work() // warm
    var times: [Double] = []
    var cpus: [Double] = []
    for _ in 0..<iterations {
      let cpu0 = BenchmarkMetrics.processCPUTimeMs()
      let t0 = DispatchTime.now().uptimeNanoseconds
      work()
      let wallMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
      times.append(wallMs)
      cpus.append(cpuMs)
    }
    return OfflineStageResult(
      stage: name,
      iterations: iterations,
      latencyMs: BenchmarkMetrics.summarize(times),
      cpuMs: BenchmarkMetrics.summarize(cpus),
      detail: detail
    )
  }

  // MARK: - Wire failure & fallback scenarios (offline loopback / URLProtocol)

  private func runFailureAndFallbackScenarios(
    clips: [GeneratedBenchmarkClip],
    workDir: URL
  ) async -> [FailureScenarioResult] {
    var scenarios: [FailureScenarioResult] = []
    guard let shortClip = clips.first(where: { $0.spec.kind == .shortDictation }),
          let silentClip = clips.first(where: { $0.spec.kind == .silent }) else {
      return scenarios
    }

    // 1. Soniox mid-stream disconnect -> DictationController fallback to file transcriber
    do {
      let server = try LocalWireServer(mode: .webSocket)
      let port = try await server.start()
      let url = URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket")!
      let soniox = SonioxStreamingProvider(
        apiKeyProvider: { "test-key" },
        languageProvider: { "en" },
        realtimeOptions: .dictation,
        endpoint: url
      )
      await soniox.setInputSampleRate(16_000)

      let fallbackCalls = Counter()
      let fallback = StubFileProvider { _ in
        _ = fallbackCalls.increment()
        return shortClip.spec.reference
      }
      let recorder = StubDictationRecorder(wavURL: shortClip.wavURL)
      let inserter = StubInserter()
      let controller = DictationController(
        recorder: recorder,
        transcriber: soniox,
        transcriberSettings: TranscriptionSettings(endpoint: url, model: "soniox-streaming", language: "en"),
        llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
        llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "none"),
        inserter: inserter,
        fileFallbackTranscriber: fallback,
        releaseTail: 0
      )
      await controller.updateLLMEnabled(false)
      await controller.updateScreenContextEnabled(false)
      await controller.toggle(userPrompt: "")
      recorder.emitFrame(Data(shortClip.pcm16Data.prefix(3_200)))
      _ = await server.wait(timeout: 2) { !$0.frames.isEmpty }
      // Abruptly sever the WebSocket server mid-stream.
      server.stop()
      try? await Task.sleep(nanoseconds: 50_000_000)

      let t0 = DispatchTime.now().uptimeNanoseconds
      await controller.finish(userPrompt: "")
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      let recovered = inserter.lastText?.trimmingCharacters(in: .whitespacesAndNewlines) == shortClip.spec.reference
      scenarios.append(FailureScenarioResult(
        scenario: "Soniox mid-stream drop -> Groq file fallback",
        elapsedMs: elapsedMs,
        recovered: recovered,
        attempts: fallbackCalls.value,
        bytesSent: 3_200,
        detail: recovered ? "Recovered full text via file fallback" : "Failed: inserted=\(inserter.lastText ?? "nil")"
      ))
    } catch {
      scenarios.append(FailureScenarioResult(
        scenario: "Soniox mid-stream drop -> Groq file fallback",
        elapsedMs: 0, recovered: false, attempts: 0, bytesSent: 0,
        detail: "Setup error: \(error.localizedDescription)"
      ))
    }

    // 2. xAI Streaming mid-stream disconnect on a loopback WebSocket server -> time to detect & recover
    do {
      let dropServer = try BenchDroppingWebSocketServer()
      let port = try await dropServer.start()
      defer { dropServer.stop() }
      let loopbackURL = URL(string: "ws://127.0.0.1:\(port)/v1/stt")!

      let xai = XAIStreamingTranscriptionProvider(
        apiKeyProvider: { "test-loopback-xai-key" },
        endpointURL: loopbackURL
      )
      try await xai.beginRealtime(settings: TranscriptionSettings(
        endpoint: AppConfig.xaiSpeechToTextStreaming,
        model: AppConfig.defaultXAIStreamingTranscriptionModel,
        timeout: 3,
        language: "en"
      ))
      xai.enqueuePCM16(Data(shortClip.pcm16Data.prefix(3_200)))
      let sawDrop = await dropServer.waitForDrop(timeout: 3.0)
      try? await Task.sleep(nanoseconds: 50_000_000)

      let t0 = DispatchTime.now().uptimeNanoseconds
      var didThrow = false
      var returnedText = ""
      do {
        returnedText = try await xai.endRealtime()
      } catch {
        didThrow = true
      }
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      let recoveredFast = sawDrop && elapsedMs < 1_000 && (didThrow || returnedText.isEmpty)
      scenarios.append(FailureScenarioResult(
        scenario: "xAI Streaming endRealtime after socket error",
        elapsedMs: elapsedMs,
        recovered: recoveredFast,
        attempts: 1,
        bytesSent: 3_200,
        detail: String(
          format: "loopbackDrop=%@ threw=%@ endRealtime=%.0f ms (hangs up to 10,000 ms if isServerDone not set)",
          sawDrop ? "yes" : "no",
          didThrow ? "yes" : "no",
          elapsedMs
        )
      ))
    } catch {
      scenarios.append(FailureScenarioResult(
        scenario: "xAI Streaming endRealtime after socket error",
        elapsedMs: 0, recovered: false, attempts: 0, bytesSent: 0,
        detail: "Setup error: \(error.localizedDescription)"
      ))
    }

    // 3. Silence gate on silent clip -> skips ASR with 0 bytes sent
    do {
      let asrCalls = Counter()
      let provider = StubFileProvider { _ in
        _ = asrCalls.increment()
        return "should not run"
      }
      let recorder = StubDictationRecorder(wavURL: silentClip.wavURL)
      let inserter = StubInserter()
      let controller = DictationController(
        recorder: recorder,
        transcriber: provider,
        transcriberSettings: TranscriptionSettings(endpoint: AppConfig.groqAudioTranscriptions, model: AppConfig.defaultTranscriptionModel),
        llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
        llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "none"),
        inserter: inserter,
        releaseTail: 0
      )
      await controller.updateLLMEnabled(false)
      await controller.updateScreenContextEnabled(false)
      await controller.toggle(userPrompt: "")
      let t0 = DispatchTime.now().uptimeNanoseconds
      await controller.finish(userPrompt: "")
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      scenarios.append(FailureScenarioResult(
        scenario: "Silence gate skips silent clip",
        elapsedMs: elapsedMs,
        recovered: asrCalls.value == 0 && inserter.lastText == nil,
        attempts: asrCalls.value,
        bytesSent: 0,
        detail: "ASR calls=\(asrCalls.value), inserted=\(inserter.lastText != nil)"
      ))
    }

    // 4. Groq HTTP 500 error behaviour (local loopback server)
    do {
      let stub = try BenchHTTPStub(statuses: [500, 200], successBody: Data(#"{"text":"ok"}"#.utf8))
      let port = try await stub.start()
      defer { stub.stop() }
      let url = URL(string: "http://127.0.0.1:\(port)/openai/v1/audio/transcriptions")!
      let groq = GroqTranscriptionProvider(client: MultipartHTTPClient(.groq, apiKeyProvider: { "gsk_test_benchmark_key_1234567890" }))
      let copy = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: shortClip.wavURL, in: workDir, runIndex: 99)
      let t0 = DispatchTime.now().uptimeNanoseconds
      var succeeded = false
      var detail = ""
      do {
        _ = try await groq.transcribe(fileURL: copy, settings: TranscriptionSettings(endpoint: url, model: AppConfig.defaultTranscriptionModel, timeout: 10, language: "en"))
        succeeded = true
        detail = "Retried 500 and succeeded"
      } catch {
        detail = "Failed without retrying 500: \(error.localizedDescription)"
      }
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      scenarios.append(FailureScenarioResult(
        scenario: "Groq HTTP 500 transient error",
        elapsedMs: elapsedMs,
        recovered: succeeded,
        attempts: stub.requestCount,
        bytesSent: shortClip.fileBytes,
        detail: detail
      ))
    } catch {
      scenarios.append(FailureScenarioResult(
        scenario: "Groq HTTP 500 transient error",
        elapsedMs: 0, recovered: false, attempts: 0, bytesSent: 0,
        detail: "Setup error: \(error.localizedDescription)"
      ))
    }

    // 5. xAI Batch HTTP 500 error behaviour (local loopback server)
    do {
      let stub = try BenchHTTPStub(statuses: [500, 200], successBody: Data(#"{"text":"ok"}"#.utf8))
      let port = try await stub.start()
      defer { stub.stop() }
      let url = URL(string: "http://127.0.0.1:\(port)/v1/stt")!
      let xai = XAITranscriptionProvider(client: MultipartHTTPClient(.xai, apiKeyProvider: { "xai-test-key" }))
      let copy = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: shortClip.wavURL, in: workDir, runIndex: 98)
      let t0 = DispatchTime.now().uptimeNanoseconds
      var succeeded = false
      var detail = ""
      do {
        _ = try await xai.transcribe(fileURL: copy, settings: TranscriptionSettings(endpoint: url, model: AppConfig.defaultXAITranscriptionModel, timeout: 10, language: "en"))
        succeeded = true
        detail = "Retried 500 and succeeded"
      } catch {
        detail = "Failed without retrying 500: \(error.localizedDescription)"
      }
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      scenarios.append(FailureScenarioResult(
        scenario: "xAI Batch HTTP 500 transient error",
        elapsedMs: elapsedMs,
        recovered: succeeded,
        attempts: stub.requestCount,
        bytesSent: shortClip.fileBytes,
        detail: detail
      ))
    } catch {
      scenarios.append(FailureScenarioResult(
        scenario: "xAI Batch HTTP 500 transient error",
        elapsedMs: 0, recovered: false, attempts: 0, bytesSent: 0,
        detail: "Setup error: \(error.localizedDescription)"
      ))
    }

    // 6. OpenRouter HTTP 500 error behaviour (local loopback server)
    do {
      let stub = try BenchHTTPStub(statuses: [500, 200], successBody: Data(#"{"text":"ok"}"#.utf8))
      let port = try await stub.start()
      defer { stub.stop() }
      let url = URL(string: "http://127.0.0.1:\(port)/api/v1/audio/transcriptions")!
      let openrouter = OpenRouterTranscriptionProvider(client: OpenRouterHTTPClient(apiKeyProvider: { "or-test-key" }))
      let copy = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: shortClip.wavURL, in: workDir, runIndex: 97)
      let t0 = DispatchTime.now().uptimeNanoseconds
      var succeeded = false
      var detail = ""
      do {
        _ = try await openrouter.transcribe(fileURL: copy, settings: TranscriptionSettings(endpoint: url, model: AppConfig.defaultOpenRouterTranscriptionModel, timeout: 10, language: "en"))
        succeeded = true
        detail = "Retried 500 and succeeded"
      } catch {
        detail = "Failed without retrying 500: \(error.localizedDescription)"
      }
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
      scenarios.append(FailureScenarioResult(
        scenario: "OpenRouter HTTP 500 transient error",
        elapsedMs: elapsedMs,
        recovered: succeeded,
        attempts: stub.requestCount,
        bytesSent: ((shortClip.fileBytes + 2) / 3) * 4 + 180,
        detail: detail
      ))
    } catch {
      scenarios.append(FailureScenarioResult(
        scenario: "OpenRouter HTTP 500 transient error",
        elapsedMs: 0, recovered: false, attempts: 0, bytesSent: 0,
        detail: "Setup error: \(error.localizedDescription)"
      ))
    }

    return scenarios
  }

  // MARK: - Live cloud routes

  private func benchmarkSonioxDictation(clips: [GeneratedBenchmarkClip]) async -> RouteSummary {
    guard let key = Self.apiKey(named: "SONIOX_API_KEY") else {
      return skipped("soniox-dictation", reason: "SONIOX_API_KEY not set in environment")
    }
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let connectProbe = await measureWebSocketConnect(
          url: SonioxStreamingProvider.realtimeURL!,
          authHeader: "Bearer \(key)"
        )
        let provider = SonioxStreamingProvider(
          apiKeyProvider: { key },
          vocabularyProvider: { clip.spec.vocabularyTerms.joined(separator: ", ") },
          languageProvider: { "en" },
          realtimeOptions: .dictation
        )
        await provider.setInputSampleRate(16_000)
        await provider.updateSettings(TranscriptionSettings(
          endpoint: SonioxStreamingProvider.realtimeURL!,
          model: "soniox-streaming",
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms
        ))

        let firstPartialTime = TimestampBox()
        let firstAudioTime = TimestampBox()
        await provider.setOnPreviewUpdate { text in
          if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
             !text.hasPrefix("[Error:") {
            firstPartialTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          }
        }

        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        do {
          try await provider.beginRealtime()
          let chunkBytes = 3_200 // 100 ms at 16 kHz PCM16
          var offset = 0
          firstAudioTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          while offset < clip.pcm16Data.count {
            let end = min(offset + chunkBytes, clip.pcm16Data.count)
            provider.enqueuePCM16(Data(clip.pcm16Data[offset..<end]))
            offset = end
            if offset < clip.pcm16Data.count {
              try? await Task.sleep(nanoseconds: 100_000_000)
            }
          }
          // Measure realistic stop-to-final including DictationSilenceGate file read (current path)
          let stopStart = DispatchTime.now().uptimeNanoseconds
          _ = DictationSilenceGate.analyze(fileURL: clip.wavURL)
          let endCallStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.endRealtime()
          let endDone = DispatchTime.now().uptimeNanoseconds
          _ = VocabularyTextCorrector.apply(
            to: transcript,
            vocabulary: clip.spec.vocabularyTerms.joined(separator: ", ")
          )
          let e2eEnd = DispatchTime.now().uptimeNanoseconds

          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          let ttfp: Double? = {
            guard let t1 = firstPartialTime.value, let t0 = firstAudioTime.value, t1 >= t0 else { return nil }
            return Double(t1 - t0) / 1e6
          }()
          let ttfaMs = Double(endDone - endCallStart) / 1e6
          let e2eMs = Double(e2eEnd - stopStart) / 1e6
          let wer = BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript)
          let startMsgBytes = (try? await provider.startRequest(apiKey: key).message.utf8.count) ?? 0
          let trailingSilenceBytes = 6_400 // 200 ms finalizeSilenceMs
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: connectProbe,
            ttfpMs: ttfp,
            ttfaMs: ttfaMs,
            e2eMs: e2eMs,
            werPct: wer,
            bytesSent: startMsgBytes + clip.pcm16Data.count + trailingSilenceBytes,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: transcript.isEmpty ? "empty" : nil
          ))
        } catch {
          await provider.abort()
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: connectProbe, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
            bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("soniox-dictation", samples: samples)
  }

  private func benchmarkGroq(clips: [GeneratedBenchmarkClip], workDir: URL) async -> RouteSummary {
    guard let key = Self.apiKey(named: "GROQ_API_KEY") else {
      return skipped("groq", reason: "GROQ_API_KEY not set in environment")
    }
    let provider = GroqTranscriptionProvider(client: MultipartHTTPClient(.groq, apiKeyProvider: { key }))
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let copyURL: URL
        do {
          copyURL = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: clip.wavURL, in: workDir, runIndex: run)
        } catch { continue }
        defer { try? FileManager.default.removeItem(at: copyURL) }

        let settings = TranscriptionSettings(
          endpoint: AppConfig.groqAudioTranscriptions,
          model: AppConfig.defaultTranscriptionModel,
          timeout: 60,
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms,
          context: "benchmark"
        )
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
          _ = DictationSilenceGate.analyze(fileURL: copyURL)
          let asrStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.transcribe(fileURL: copyURL, settings: settings)
          let asrEnd = DispatchTime.now().uptimeNanoseconds
          _ = VocabularyTextCorrector.apply(
            to: transcript,
            vocabulary: clip.spec.vocabularyTerms.joined(separator: ", ")
          )
          let e2eEnd = DispatchTime.now().uptimeNanoseconds
          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: nil,
            ttfpMs: nil,
            ttfaMs: Double(asrEnd - asrStart) / 1e6,
            e2eMs: Double(e2eEnd - t0) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: clip.fileBytes + 512,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: nil
          ))
        } catch {
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: nil, ttfpMs: nil, ttfaMs: nil,
            e2eMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
            werPct: 100, bytesSent: clip.fileBytes + 512, cpuMs: 0,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("groq", samples: samples)
  }

  private func benchmarkXAIBatch(clips: [GeneratedBenchmarkClip], workDir: URL) async -> RouteSummary {
    guard let key = Self.apiKey(named: "XAI_API_KEY") else {
      return skipped("xai-batch", reason: "XAI_API_KEY not set in environment")
    }
    let provider = XAITranscriptionProvider(client: MultipartHTTPClient(.xai, apiKeyProvider: { key }))
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let copyURL: URL
        do {
          copyURL = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: clip.wavURL, in: workDir, runIndex: run)
        } catch { continue }
        defer { try? FileManager.default.removeItem(at: copyURL) }

        let settings = TranscriptionSettings(
          endpoint: AppConfig.xaiSpeechToText,
          model: AppConfig.defaultXAITranscriptionModel,
          timeout: 60,
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms,
          context: "benchmark"
        )
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
          _ = DictationSilenceGate.analyze(fileURL: copyURL)
          let asrStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.transcribe(fileURL: copyURL, settings: settings)
          let asrEnd = DispatchTime.now().uptimeNanoseconds
          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: nil,
            ttfpMs: nil,
            ttfaMs: Double(asrEnd - asrStart) / 1e6,
            e2eMs: Double(asrEnd - t0) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: clip.fileBytes + 512,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: nil
          ))
        } catch {
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: nil, ttfpMs: nil, ttfaMs: nil,
            e2eMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
            werPct: 100, bytesSent: clip.fileBytes + 512, cpuMs: 0,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("xai-batch", samples: samples)
  }

  private func benchmarkCohere(
    route: String, model: String, clips: [GeneratedBenchmarkClip], workDir: URL
  ) async -> RouteSummary {
    guard let key = Self.apiKey(named: "COHERE_API_KEY") else {
      return skipped(route, reason: "COHERE_API_KEY not set in environment")
    }
    let provider = CohereTranscriptionProvider(client: MultipartHTTPClient(.cohere, apiKeyProvider: { key }))
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let copyURL: URL
        do {
          copyURL = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: clip.wavURL, in: workDir, runIndex: run)
        } catch { continue }
        defer { try? FileManager.default.removeItem(at: copyURL) }

        let settings = TranscriptionSettings(
          endpoint: AppConfig.cohereAudioTranscriptions,
          model: model,
          timeout: 60,
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms,
          context: "benchmark"
        )
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
          _ = DictationSilenceGate.analyze(fileURL: copyURL)
          let asrStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.transcribe(fileURL: copyURL, settings: settings)
          let asrEnd = DispatchTime.now().uptimeNanoseconds
          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: nil,
            ttfpMs: nil,
            ttfaMs: Double(asrEnd - asrStart) / 1e6,
            e2eMs: Double(asrEnd - t0) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: clip.fileBytes + 512,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: nil
          ))
        } catch {
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: nil, ttfpMs: nil, ttfaMs: nil,
            e2eMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
            werPct: 100, bytesSent: clip.fileBytes + 512, cpuMs: 0,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute(route, samples: samples)
  }

  private func benchmarkXAIStreaming(clips: [GeneratedBenchmarkClip]) async -> RouteSummary {
    guard let key = Self.apiKey(named: "XAI_API_KEY") else {
      return skipped("xai-streaming", reason: "XAI_API_KEY not set in environment")
    }
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let provider = XAIStreamingTranscriptionProvider(apiKeyProvider: { key })
        let settings = TranscriptionSettings(
          endpoint: AppConfig.xaiSpeechToTextStreaming,
          model: AppConfig.defaultXAIStreamingTranscriptionModel,
          timeout: 30,
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms
        )
        let firstPartialTime = TimestampBox()
        let firstAudioTime = TimestampBox()
        await provider.setOnPreviewUpdate { text in
          if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
             !text.hasPrefix("[Error:") {
            firstPartialTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          }
        }
        let connectProbe = await measureWebSocketConnect(
          url: URL(string: "wss://api.x.ai/v1/stt?sample_rate=16000&encoding=pcm")!,
          authHeader: "Bearer \(key)"
        )
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        do {
          try await provider.beginRealtime(settings: settings)
          let chunkBytes = 3_200
          var offset = 0
          firstAudioTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          while offset < clip.pcm16Data.count {
            let end = min(offset + chunkBytes, clip.pcm16Data.count)
            provider.enqueuePCM16(Data(clip.pcm16Data[offset..<end]))
            offset = end
            if offset < clip.pcm16Data.count {
              try? await Task.sleep(nanoseconds: 100_000_000)
            }
          }
          let stopStart = DispatchTime.now().uptimeNanoseconds
          _ = DictationSilenceGate.analyze(fileURL: clip.wavURL)
          let endCallStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.endRealtime()
          let endDone = DispatchTime.now().uptimeNanoseconds
          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          let ttfp: Double? = {
            guard let t1 = firstPartialTime.value, let t0 = firstAudioTime.value, t1 >= t0 else { return nil }
            return Double(t1 - t0) / 1e6
          }()
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: connectProbe,
            ttfpMs: ttfp,
            ttfaMs: Double(endDone - endCallStart) / 1e6,
            e2eMs: Double(endDone - stopStart) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: clip.pcm16Data.count + 24,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: transcript.isEmpty ? "empty" : nil
          ))
        } catch {
          await provider.abort()
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: connectProbe, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
            bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("xai-streaming", samples: samples)
  }

  private func benchmarkOpenRouter(clips: [GeneratedBenchmarkClip], workDir: URL) async -> RouteSummary {
    guard let key = Self.apiKey(named: "OPENROUTER_API_KEY") else {
      return skipped("openrouter", reason: "OPENROUTER_API_KEY not set in environment")
    }
    let provider = OpenRouterTranscriptionProvider(client: OpenRouterHTTPClient(apiKeyProvider: { key }))
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let copyURL: URL
        do {
          copyURL = try TranscriptionBenchmarkCorpus.freshWAVCopy(of: clip.wavURL, in: workDir, runIndex: run)
        } catch { continue }
        defer { try? FileManager.default.removeItem(at: copyURL) }

        let settings = TranscriptionSettings(
          endpoint: AppConfig.openrouterAudioTranscriptions,
          model: AppConfig.defaultOpenRouterTranscriptionModel,
          timeout: 60,
          language: "en",
          vocabularyTerms: clip.spec.vocabularyTerms
        )
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        // Base64 expands WAV by 4/3 + JSON envelope.
        let payloadBytes = ((clip.fileBytes + 2) / 3) * 4 + 180
        do {
          _ = DictationSilenceGate.analyze(fileURL: copyURL)
          let asrStart = DispatchTime.now().uptimeNanoseconds
          let transcript = try await provider.transcribe(fileURL: copyURL, settings: settings)
          let asrEnd = DispatchTime.now().uptimeNanoseconds
          let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
          samples.append(RunSample(
            clipID: clip.spec.id,
            runIndex: run,
            audioSeconds: clip.durationSeconds,
            connectMs: nil,
            ttfpMs: nil,
            ttfaMs: Double(asrEnd - asrStart) / 1e6,
            e2eMs: Double(asrEnd - t0) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: payloadBytes,
            cpuMs: cpuMs,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: nil
          ))
        } catch {
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: nil, ttfpMs: nil, ttfaMs: nil,
            e2eMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
            werPct: 100, bytesSent: payloadBytes, cpuMs: 0,
            rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("openrouter", samples: samples)
  }

  // MARK: - Local models

  private func benchmarkParakeetLocal(clips: [GeneratedBenchmarkClip]) async -> [RouteSummary] {
    guard AppConfig.runsModelTests else {
      return [skipped("parakeet-local", reason: "TEST_RUNNER_WW_RUN_MODEL_TESTS=1 not set")]
    }
    var summaries: [RouteSummary] = []
    for kind in ParakeetModelKind.allCases {
      let routeName = "parakeet-\(kind.rawValue)"
      guard ParakeetManager.modelsPresent(for: kind) else {
        summaries.append(skipped(routeName, reason: "Model not downloaded locally (no auto-download during benchmark)"))
        continue
      }
      let provider = ParakeetTranscriptionProvider(
        modelsDirectory: ParakeetManager.modelsDirectory,
        padsInput: true,
        boostingEnabled: { false }
      )
      let settings = TranscriptionSettings(
        endpoint: URL(string: "https://localhost")!,
        model: kind.transcriptionModelIdentifier,
        timeout: 120,
        language: "en"
      )
      // Measure cold load + warm-up once.
      let coldStart = DispatchTime.now().uptimeNanoseconds
      let _ = try? await provider.transcribe(fileURL: clips[0].wavURL, settings: settings)
      let coldLoadMs = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1e6

      var samples: [RunSample] = []
      for clip in clips {
        for run in 0..<Self.runs {
          let cpu0 = BenchmarkMetrics.processCPUTimeMs()
          let t0 = DispatchTime.now().uptimeNanoseconds
          do {
            _ = DictationSilenceGate.analyze(fileURL: clip.wavURL)
            let asrStart = DispatchTime.now().uptimeNanoseconds
            let transcript = try await provider.transcribe(fileURL: clip.wavURL, settings: settings)
            let asrEnd = DispatchTime.now().uptimeNanoseconds
            let cpuMs = max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0)
            samples.append(RunSample(
              clipID: clip.spec.id,
              runIndex: run,
              audioSeconds: clip.durationSeconds,
              connectMs: run == 0 && clip.spec.id == clips[0].spec.id ? coldLoadMs : nil,
              ttfpMs: nil,
              ttfaMs: Double(asrEnd - asrStart) / 1e6,
              e2eMs: Double(asrEnd - t0) / 1e6,
              werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
              bytesSent: 0,
              cpuMs: cpuMs,
              rssMB: BenchmarkMetrics.residentMemoryMB(),
              note: nil
            ))
          } catch {
            samples.append(RunSample(
              clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
              connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
              bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
              note: "error: \(error.localizedDescription)"
            ))
          }
        }
      }
      summaries.append(summarizeRoute(routeName, samples: samples))
    }
    return summaries
  }

  private func benchmarkQwenLocal(clips: [GeneratedBenchmarkClip]) async -> RouteSummary {
    guard AppConfig.runsModelTests else {
      return skipped("qwen-local", reason: "TEST_RUNNER_WW_RUN_MODEL_TESTS=1 not set")
    }
    guard QwenASRManager.modelsPresent() else {
      return skipped("qwen-local", reason: "Qwen3-ASR weights not downloaded locally")
    }
    let provider = QwenASRTranscriptionProvider()
    let settings = TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!,
      model: "qwen-local",
      timeout: 120,
      language: "en"
    )
    let coldStart = DispatchTime.now().uptimeNanoseconds
    _ = try? await provider.transcribe(fileURL: clips[0].wavURL, settings: settings)
    let coldMs = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1e6
    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
          let transcript = try await provider.transcribe(fileURL: clip.wavURL, settings: settings)
          let end = DispatchTime.now().uptimeNanoseconds
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: run == 0 && clip.spec.id == clips[0].spec.id ? coldMs : nil,
            ttfpMs: nil, ttfaMs: Double(end - t0) / 1e6, e2eMs: Double(end - t0) / 1e6,
            werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
            bytesSent: 0, cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
            rssMB: BenchmarkMetrics.residentMemoryMB(), note: nil
          ))
        } catch {
          samples.append(RunSample(
            clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
            connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
            bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
            note: "error: \(error.localizedDescription)"
          ))
        }
      }
    }
    return summarizeRoute("qwen-local", samples: samples)
  }

  /// On-device Cohere Nano through the app's provider. `WW_COHERE_NANO_DIR` points at a model
  /// folder elsewhere (for example a scratch copy); otherwise the app's own model folder.
  private func benchmarkCohereNanoLocal(clips: [GeneratedBenchmarkClip]) async -> RouteSummary {
    guard AppConfig.runsModelTests else {
      return skipped("cohere-nano-local", reason: "TEST_RUNNER_WW_RUN_MODEL_TESTS=1 not set")
    }
    let directory = Self.env["WW_COHERE_NANO_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? CohereNanoTranscriptionProvider.modelDirectory
    guard CohereNanoTranscriptionProvider.modelsPresent(in: directory) else {
      return skipped("cohere-nano-local", reason: "Model not downloaded (no auto-download during benchmark)")
    }
    let provider = CohereNanoTranscriptionProvider(directory: directory, keepResidentSeconds: { nil })
    let settings = TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!,
      model: CohereNanoTranscriptionProvider.transcriptionModel,
      timeout: 120,
      language: "en"
    )
    let coldStart = DispatchTime.now().uptimeNanoseconds
    _ = try? await provider.transcribe(fileURL: clips[0].wavURL, settings: settings)
    let coldLoadMs = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1e6

    var samples: [RunSample] = []
    for clip in clips {
      for run in 0..<Self.runs {
        let cpu0 = BenchmarkMetrics.processCPUTimeMs()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let transcript = (try? await provider.transcribe(fileURL: clip.wavURL, settings: settings)) ?? ""
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        samples.append(RunSample(
          clipID: clip.spec.id, runIndex: run, audioSeconds: clip.durationSeconds,
          connectMs: run == 0 && clip.spec.id == clips[0].spec.id ? coldLoadMs : nil,
          ttfpMs: nil, ttfaMs: elapsedMs, e2eMs: elapsedMs,
          werPct: BenchmarkMetrics.wordErrorRate(reference: clip.spec.reference, hypothesis: transcript),
          bytesSent: 0,
          cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: transcript.isEmpty ? "empty transcript" : nil
        ))
      }
    }
    return summarizeRoute("cohere-nano-local", samples: samples)
  }

  // MARK: - Meeting routes

  private func benchmarkMeetingSoniox(meeting: GeneratedMeetingFixture) async -> RouteSummary {
    guard let key = Self.apiKey(named: "SONIOX_API_KEY") else {
      return skipped("meeting-soniox", reason: "SONIOX_API_KEY not set in environment")
    }
    let meetingRuns = min(Self.runs, 2)
    var samples: [RunSample] = []
    for run in 0..<meetingRuns {
      let collector = MeetingTokenCollector()
      let firstPreviewTime = TimestampBox()
      let firstAudioTime = TimestampBox()
      let service = MeetingTranscriptionService(
        engine: .sonioxSeparate,
        participantNames: meeting.participantNames,
        microphoneGateMode: .normal,
        sonioxAPIKeyProvider: { key },
        tokenHandler: { tokens in
          await collector.append(tokens)
        },
        previewHandler: { _, text in
          if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            firstPreviewTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          }
        }
      )
      let cpu0 = BenchmarkMetrics.processCPUTimeMs()
      let prepStart = DispatchTime.now().uptimeNanoseconds
      do {
        try await service.prepare()
        let connectMs = Double(DispatchTime.now().uptimeNanoseconds - prepStart) / 1e6
        firstAudioTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
        try await feedMeetingRealTime(meeting: meeting, to: service)
        let finishStart = DispatchTime.now().uptimeNanoseconds
        try await service.finish()
        let finishEnd = DispatchTime.now().uptimeNanoseconds
        let tokens = await collector.allTokens()
        await service.cleanup()

        let chronological = MeetingTranscriptFormatter.chronologicalTokens(tokens).map(\.text).joined()
        let micText = tokens.filter { $0.source == .microphone }.map(\.text).joined()
        let sysText = tokens.filter { $0.source == .systemAudio }.map(\.text).joined()
        let remoteSpeakers = Set(tokens.filter { $0.source == .systemAudio }.compactMap(\.speaker)).count
        let wer = BenchmarkMetrics.wordErrorRate(reference: meeting.combinedReference, hypothesis: chronological)
        let micWER = BenchmarkMetrics.wordErrorRate(reference: meeting.microphoneReference, hypothesis: micText)
        let sysWER = BenchmarkMetrics.wordErrorRate(reference: meeting.systemReference, hypothesis: sysText)
        let ttfp: Double? = {
          guard let t1 = firstPreviewTime.value, let t0 = firstAudioTime.value, t1 >= t0 else { return nil }
          return Double(t1 - t0) / 1e6
        }()
        let bytesSent = (meeting.microphoneSamples.count + meeting.systemSamples.count) * 2 + 12_800
        samples.append(RunSample(
          clipID: "meeting-two-speaker",
          runIndex: run,
          audioSeconds: meeting.durationSeconds,
          connectMs: connectMs,
          ttfpMs: ttfp,
          ttfaMs: Double(finishEnd - finishStart) / 1e6,
          e2eMs: Double(finishEnd - finishStart) / 1e6,
          werPct: wer,
          bytesSent: bytesSent,
          cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: Self.meetingNote(micWER: micWER, sysWER: sysWER, remoteSpeakers: remoteSpeakers, expectedRemote: meeting.expectedRemoteSpeakerCount)
        ))
      } catch {
        await service.cleanup()
        samples.append(RunSample(
          clipID: "meeting-two-speaker", runIndex: run, audioSeconds: meeting.durationSeconds,
          connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
          bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: "error: \(error.localizedDescription)"
        ))
      }
    }
    return summarizeRoute("meeting-soniox", samples: samples)
  }

  private func benchmarkMeetingGrok(meeting: GeneratedMeetingFixture) async -> RouteSummary {
    guard let key = Self.apiKey(named: "XAI_API_KEY") else {
      return skipped("meeting-grok", reason: "XAI_API_KEY not set in environment")
    }
    let meetingRuns = min(Self.runs, 2)
    var samples: [RunSample] = []
    for run in 0..<meetingRuns {
      let collector = MeetingTokenCollector()
      let firstPreviewTime = TimestampBox()
      let firstAudioTime = TimestampBox()
      let service = MeetingTranscriptionService(
        engine: .xaiGrok,
        participantNames: meeting.participantNames,
        microphoneGateMode: .normal,
        xaiAPIKeyProvider: { key },
        tokenHandler: { tokens in
          await collector.append(tokens)
        },
        previewHandler: { _, text in
          if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            firstPreviewTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          }
        }
      )
      let cpu0 = BenchmarkMetrics.processCPUTimeMs()
      let prepStart = DispatchTime.now().uptimeNanoseconds
      do {
        try await service.prepare()
        let connectMs = Double(DispatchTime.now().uptimeNanoseconds - prepStart) / 1e6
        firstAudioTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
        try await feedMeetingRealTime(meeting: meeting, to: service)
        let finishStart = DispatchTime.now().uptimeNanoseconds
        try await service.finish()
        let finishEnd = DispatchTime.now().uptimeNanoseconds
        let tokens = await collector.allTokens()
        await service.cleanup()

        let chronological = MeetingTranscriptFormatter.chronologicalTokens(tokens).map(\.text).joined()
        let micText = tokens.filter { $0.source == .microphone }.map(\.text).joined()
        let sysText = tokens.filter { $0.source == .systemAudio }.map(\.text).joined()
        let remoteSpeakers = Set(tokens.filter { $0.source == .systemAudio }.compactMap(\.speaker)).count
        let wer = BenchmarkMetrics.wordErrorRate(reference: meeting.combinedReference, hypothesis: chronological)
        let micWER = BenchmarkMetrics.wordErrorRate(reference: meeting.microphoneReference, hypothesis: micText)
        let sysWER = BenchmarkMetrics.wordErrorRate(reference: meeting.systemReference, hypothesis: sysText)
        let ttfp: Double? = {
          guard let t1 = firstPreviewTime.value, let t0 = firstAudioTime.value, t1 >= t0 else { return nil }
          return Double(t1 - t0) / 1e6
        }()
        let bytesSent = meeting.microphoneSamples.count * 4 // 2 channels * 2 bytes
        samples.append(RunSample(
          clipID: "meeting-two-speaker",
          runIndex: run,
          audioSeconds: meeting.durationSeconds,
          connectMs: connectMs,
          ttfpMs: ttfp,
          ttfaMs: Double(finishEnd - finishStart) / 1e6,
          e2eMs: Double(finishEnd - finishStart) / 1e6,
          werPct: wer,
          bytesSent: bytesSent,
          cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: Self.meetingNote(micWER: micWER, sysWER: sysWER, remoteSpeakers: remoteSpeakers, expectedRemote: meeting.expectedRemoteSpeakerCount)
        ))
      } catch {
        await service.cleanup()
        samples.append(RunSample(
          clipID: "meeting-two-speaker", runIndex: run, audioSeconds: meeting.durationSeconds,
          connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
          bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: "error: \(error.localizedDescription)"
        ))
      }
    }
    return summarizeRoute("meeting-grok", samples: samples)
  }

  private func benchmarkMeetingParakeet(meeting: GeneratedMeetingFixture) async -> RouteSummary {
    guard AppConfig.runsModelTests else {
      return skipped("meeting-parakeet", reason: "TEST_RUNNER_WW_RUN_MODEL_TESTS=1 not set")
    }
    guard ParakeetManager.modelsPresent(for: .unified) else {
      return skipped("meeting-parakeet", reason: "Parakeet Unified not downloaded locally")
    }
    let meetingRuns = min(Self.runs, 2)
    var samples: [RunSample] = []
    for run in 0..<meetingRuns {
      let collector = MeetingTokenCollector()
      let firstTokenTime = TimestampBox()
      let firstAudioTime = TimestampBox()
      let service = MeetingTranscriptionService(
        engine: .parakeet,
        participantNames: meeting.participantNames,
        microphoneGateMode: .normal,
        tokenHandler: { tokens in
          if !tokens.isEmpty {
            firstTokenTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
          }
          await collector.append(tokens)
        }
      )
      let cpu0 = BenchmarkMetrics.processCPUTimeMs()
      let prepStart = DispatchTime.now().uptimeNanoseconds
      do {
        try await service.prepare()
        let loadMs = Double(DispatchTime.now().uptimeNanoseconds - prepStart) / 1e6
        firstAudioTime.setIfNil(DispatchTime.now().uptimeNanoseconds)
        // Pace at 1x real time to match live meeting behaviour and keep TTFP comparable across meeting engines.
        try await feedMeetingRealTime(meeting: meeting, to: service)
        let finishStart = DispatchTime.now().uptimeNanoseconds
        try await service.finish()
        let finishEnd = DispatchTime.now().uptimeNanoseconds
        let tokens = await collector.allTokens()
        await service.cleanup()

        let chronological = MeetingTranscriptFormatter.chronologicalTokens(tokens).map(\.text).joined()
        let micText = tokens.filter { $0.source == .microphone }.map(\.text).joined()
        let sysText = tokens.filter { $0.source == .systemAudio }.map(\.text).joined()
        let wer = BenchmarkMetrics.wordErrorRate(reference: meeting.combinedReference, hypothesis: chronological)
        let micWER = BenchmarkMetrics.wordErrorRate(reference: meeting.microphoneReference, hypothesis: micText)
        let sysWER = BenchmarkMetrics.wordErrorRate(reference: meeting.systemReference, hypothesis: sysText)
        let ttfp: Double? = {
          guard let t1 = firstTokenTime.value, let t0 = firstAudioTime.value, t1 >= t0 else { return nil }
          return Double(t1 - t0) / 1e6
        }()
        samples.append(RunSample(
          clipID: "meeting-two-speaker",
          runIndex: run,
          audioSeconds: meeting.durationSeconds,
          connectMs: loadMs,
          ttfpMs: ttfp,
          ttfaMs: Double(finishEnd - finishStart) / 1e6,
          e2eMs: Double(finishEnd - finishStart) / 1e6,
          werPct: wer,
          bytesSent: 0,
          cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: String(format: "micWER=%.1f%% sysWER=%.1f%% tokens=%d", micWER, sysWER, tokens.count)
        ))
      } catch {
        await service.cleanup()
        samples.append(RunSample(
          clipID: "meeting-two-speaker", runIndex: run, audioSeconds: meeting.durationSeconds,
          connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: 0, werPct: 100,
          bytesSent: 0, cpuMs: 0, rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: "error: \(error.localizedDescription)"
        ))
      }
    }
    return summarizeRoute("meeting-parakeet", samples: samples)
  }

  private func benchmarkMeetingSonioxAsync(meeting: GeneratedMeetingFixture) async -> RouteSummary {
    guard let key = Self.apiKey(named: "SONIOX_API_KEY") else {
      return skipped("meeting-soniox-async", reason: "SONIOX_API_KEY not set in environment")
    }
    let meetingRuns = min(Self.runs, 2)
    var samples: [RunSample] = []
    let service = MeetingSonioxAsyncRecoveryService(
      apiKeyProvider: { key },
      vocabularyProvider: { .init(customVocabulary: "WonderWhisper, Soniox, Groq", spellingCorrections: "") },
      languageProvider: { "en" }
    )
    for run in 0..<meetingRuns {
      let cpu0 = BenchmarkMetrics.processCPUTimeMs()
      let t0 = DispatchTime.now().uptimeNanoseconds
      do {
        let tokens = try await service.recover(
          sessionDirectory: meeting.directory,
          audioFilenames: meeting.audioFilenames,
          participantNames: meeting.participantNames,
          microphoneGate: MeetingMicrophoneGateSettings(mode: .normal, mutedRanges: [])
        )
        let end = DispatchTime.now().uptimeNanoseconds
        let chronological = MeetingTranscriptFormatter.chronologicalTokens(tokens).map(\.text).joined()
        let micText = tokens.filter { $0.source == .microphone }.map(\.text).joined()
        let sysText = tokens.filter { $0.source == .systemAudio }.map(\.text).joined()
        let remoteSpeakers = Set(tokens.filter { $0.source == .systemAudio }.compactMap(\.speaker)).count
        let wer = BenchmarkMetrics.wordErrorRate(reference: meeting.combinedReference, hypothesis: chronological)
        let micWER = BenchmarkMetrics.wordErrorRate(reference: meeting.microphoneReference, hypothesis: micText)
        let sysWER = BenchmarkMetrics.wordErrorRate(reference: meeting.systemReference, hypothesis: sysText)
        let bytesSent = (meeting.microphoneSamples.count + meeting.systemSamples.count) * 2 + 1_024
        samples.append(RunSample(
          clipID: "meeting-two-speaker",
          runIndex: run,
          audioSeconds: meeting.durationSeconds,
          connectMs: nil,
          ttfpMs: nil,
          ttfaMs: Double(end - t0) / 1e6,
          e2eMs: Double(end - t0) / 1e6,
          werPct: wer,
          bytesSent: bytesSent,
          cpuMs: max(0, BenchmarkMetrics.processCPUTimeMs() - cpu0),
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: Self.meetingNote(micWER: micWER, sysWER: sysWER, remoteSpeakers: remoteSpeakers, expectedRemote: meeting.expectedRemoteSpeakerCount)
        ))
      } catch {
        samples.append(RunSample(
          clipID: "meeting-two-speaker", runIndex: run, audioSeconds: meeting.durationSeconds,
          connectMs: nil, ttfpMs: nil, ttfaMs: nil,
          e2eMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6,
          werPct: 100, bytesSent: 0, cpuMs: 0,
          rssMB: BenchmarkMetrics.residentMemoryMB(),
          note: "error: \(error.localizedDescription)"
        ))
      }
    }
    return summarizeRoute("meeting-soniox-async", samples: samples)
  }

  private func feedMeetingRealTime(
    meeting: GeneratedMeetingFixture,
    to service: MeetingTranscriptionService
  ) async throws {
    let frameSize = 1_600 // 100 ms at 16 kHz
    let total = min(meeting.microphoneSamples.count, meeting.systemSamples.count)
    var offset = 0
    while offset < total {
      let end = min(offset + frameSize, total)
      let startTime = Double(offset) / 16_000.0
      let duration = Double(end - offset) / 16_000.0
      let micChunk = MeetingAudioChunk(
        source: .microphone,
        samples: Array(meeting.microphoneSamples[offset..<end]),
        startTime: startTime,
        duration: duration
      )
      let sysChunk = MeetingAudioChunk(
        source: .systemAudio,
        samples: Array(meeting.systemSamples[offset..<end]),
        startTime: startTime,
        duration: duration
      )
      try await service.ingest(micChunk)
      try await service.ingest(sysChunk)
      offset = end
      if offset < total {
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
    }
  }

  // MARK: - Helpers

  private func measureWebSocketConnect(url: URL, authHeader: String) async -> Double? {
    let probe = WebSocketConnectProbe()
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var req = URLRequest(url: url)
    req.setValue(authHeader, forHTTPHeaderField: "Authorization")
    let t0 = DispatchTime.now().uptimeNanoseconds
    let task = session.webSocketTask(with: req)
    task.resume()
    let opened = await probe.waitUntilOpen(timeout: 5)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    task.cancel(with: .normalClosure, reason: nil)
    return opened ? elapsedMs : nil
  }

  private func skipped(_ route: String, reason: String) -> RouteSummary {
    RouteSummary(
      route: route, status: "skipped", reason: reason, runs: 0,
      connectMs: nil, ttfpMs: nil, ttfaMs: nil, e2eMs: nil, werPct: nil,
      totalBytesSent: 0, cpuMs: nil, rssMB: nil, samples: []
    )
  }

  private func summarizeRoute(_ route: String, samples: [RunSample]) -> RouteSummary {
    let okSamples = samples.filter { $0.note?.hasPrefix("error:") != true }
    return RouteSummary(
      route: route,
      status: okSamples.isEmpty ? "error" : "ran",
      reason: okSamples.isEmpty ? samples.first?.note : nil,
      runs: samples.count,
      connectMs: BenchmarkMetrics.summarize(okSamples.compactMap(\.connectMs)),
      ttfpMs: BenchmarkMetrics.summarize(okSamples.compactMap(\.ttfpMs)),
      ttfaMs: BenchmarkMetrics.summarize(okSamples.compactMap(\.ttfaMs)),
      e2eMs: BenchmarkMetrics.summarize(okSamples.map(\.e2eMs)),
      werPct: BenchmarkMetrics.summarize(okSamples.compactMap(\.werPct)),
      totalBytesSent: samples.reduce(0) { $0 + $1.bytesSent },
      cpuMs: BenchmarkMetrics.summarize(okSamples.map(\.cpuMs)),
      rssMB: BenchmarkMetrics.summarize(okSamples.map(\.rssMB)),
      samples: samples
    )
  }

  private static func renderMarkdown(_ report: FullReport) -> String {
    var lines: [String] = [
      "# Transcription Backend Benchmark Report",
      "",
      "Timestamp: \(report.timestamp) | Runs per clip: \(report.runsPerClip)",
      "",
    ]

    if !report.routes.isEmpty {
      lines += [
        "## Route Summary (median (min-max))",
        "",
        "| Route | Status | Runs | Connect (ms) | TTFP (ms) | Final after speech (ms) | E2E (ms) | WER (%) | Bytes/run | CPU (ms) | RSS (MiB) |",
        "|---|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|",
      ]
      for r in report.routes {
        let bytesPerRun = r.runs > 0 ? "\(r.totalBytesSent / r.runs)" : "-"
        lines.append(
          "| \(r.route) | \(r.status) | \(r.runs) "
            + "| \(r.connectMs?.formatted() ?? "-") "
            + "| \(r.ttfpMs?.formatted() ?? "-") "
            + "| \(r.ttfaMs?.formatted() ?? "-") "
            + "| \(r.e2eMs?.formatted() ?? "-") "
            + "| \(r.werPct?.formatted(decimals: 1) ?? "-") "
            + "| \(bytesPerRun) "
            + "| \(r.cpuMs?.formatted(decimals: 1) ?? "-") "
            + "| \(r.rssMB?.formatted(decimals: 0) ?? "-") |"
        )
      }
      lines.append("")

      // Per-clip breakdown for routes that ran
      lines += ["## Per-Clip Breakdown (median)", ""]
      for r in report.routes where r.status == "ran" {
        lines.append("### \(r.route)")
        lines.append("")
        lines.append("| Clip | Audio (s) | TTFP (ms) | Final (ms) | E2E (ms) | WER (%) | Bytes | Note |")
        lines.append("|---|--:|--:|--:|--:|--:|--:|---|")
        let clipIDs = Array(NSOrderedSet(array: r.samples.map(\.clipID))) as? [String] ?? []
        for clipID in clipIDs {
          let subset = r.samples.filter { $0.clipID == clipID }
          let ok = subset.filter { $0.note?.hasPrefix("error:") != true }
          let failedCount = subset.count - ok.count
          let dur = subset.first?.audioSeconds ?? 0
          let ttfp = BenchmarkMetrics.summarize(ok.compactMap(\.ttfpMs))?.formatted() ?? "-"
          let ttfa = BenchmarkMetrics.summarize(ok.compactMap(\.ttfaMs))?.formatted() ?? "-"
          let e2e = BenchmarkMetrics.summarize(ok.map(\.e2eMs))?.formatted() ?? "-"
          let wer = BenchmarkMetrics.summarize(ok.compactMap(\.werPct))?.formatted(decimals: 1) ?? "-"
          let bytes = ok.first?.bytesSent ?? subset.first?.bytesSent ?? 0
          let baseNote = ok.compactMap(\.note).first ?? subset.compactMap(\.note).first ?? ""
          let failNote = failedCount > 0 ? "failed=\(failedCount)/\(subset.count)" : ""
          let note = [baseNote, failNote].filter { !$0.isEmpty }.joined(separator: " ")
          lines.append(
            "| \(clipID) | \(String(format: "%.1f", dur)) | \(ttfp) | \(ttfa) | \(e2e) | \(wer) | \(bytes) | \(note) |"
          )
        }
        lines.append("")
      }
    }

    if !report.offlineStages.isEmpty {
      lines += [
        "## Offline Pipeline Stages (median (min-max))",
        "",
        "| Stage | Iters | Wall (ms) | CPU (ms) | Detail |",
        "|---|--:|--:|--:|---|",
      ]
      for s in report.offlineStages {
        lines.append(
          "| \(s.stage) | \(s.iterations) "
            + "| \(s.latencyMs?.formatted(decimals: 2) ?? "-") "
            + "| \(s.cpuMs?.formatted(decimals: 2) ?? "-") "
            + "| \(s.detail) |"
        )
      }
      lines.append("")
    }

    if !report.failureScenarios.isEmpty {
      lines += [
        "## Failure and Fallback Behaviour",
        "",
        "| Scenario | Elapsed (ms) | Recovered | Attempts | Bytes | Detail |",
        "|---|--:|---|--:|--:|---|",
      ]
      for f in report.failureScenarios {
        lines.append(
          "| \(f.scenario) | \(String(format: "%.1f", f.elapsedMs)) | \(f.recovered ? "yes" : "no") | \(f.attempts) | \(f.bytesSent) | \(f.detail) |"
        )
      }
      lines.append("")
    }

    return lines.joined(separator: "\n")
  }

  private static func meetingNote(
    micWER: Double,
    sysWER: Double,
    remoteSpeakers: Int,
    expectedRemote: Int
  ) -> String {
    if expectedRemote >= 2 {
      return String(
        format: "micWER=%.1f%% sysWER=%.1f%% remoteSpeakers=%d/%d",
        micWER,
        sysWER,
        remoteSpeakers,
        expectedRemote
      )
    }
    return String(
      format: "micWER=%.1f%% sysWER=%.1f%% remoteSpeakers=n/a (single voice)",
      micWER,
      sysWER
    )
  }
}

// MARK: - Benchmark support types

private final class TimestampBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: UInt64?

  var value: UInt64? { lock.withLock { stored } }

  func setIfNil(_ ts: UInt64) {
    lock.withLock {
      if stored == nil { stored = ts }
    }
  }
}

private actor MeetingTokenCollector {
  private var tokens: [MeetingTranscriptToken] = []
  func append(_ newTokens: [MeetingTranscriptToken]) { tokens.append(contentsOf: newTokens) }
  func allTokens() -> [MeetingTranscriptToken] { tokens }
}

private final class WebSocketConnectProbe: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var opened = false
  private var finished = false

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
    lock.withLock { opened = true; finished = true }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.withLock { finished = true }
  }

  func waitUntilOpen(timeout: TimeInterval) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      let state = lock.withLock { (opened, finished) }
      if state.1 { return state.0 }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return lock.withLock { opened }
  }
}

private final class StubDictationRecorder: DictationAudioCapturing {
  var captureProfile: AudioRecorder.CaptureProfile = .standard16k
  let wavURL: URL
  private var onFrame: ((Data) -> Void)?

  init(wavURL: URL) { self.wavURL = wavURL }

  func startRecording() throws -> URL { wavURL }
  func stopRecording() -> URL? { wavURL }
  func stopRecordingAndWaitForFinish() async -> DictationCaptureStop {
    DictationCaptureStop(url: wavURL, finishedSuccessfully: true)
  }
  func startStreamingPCM16(onFrame: @escaping (Data) -> Void) throws { self.onFrame = onFrame }
  func stopStreamingPCM16() { onFrame = nil }
  func emitFrame(_ data: Data) { onFrame?(data) }
}

private final class StubInserter: DictationTextInserting {
  var useAXInsertion: Bool = false
  var lastText: String?
  func insert(_ text: String, targetProcessIdentifier: pid_t?) -> DictationPasteMethod {
    lastText = text
    return .cgEvent
  }
}

private final class StubFileProvider: TranscriptionProvider {
  let handler: (URL) async throws -> String
  init(_ handler: @escaping (URL) async throws -> String) { self.handler = handler }
  func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
    try await handler(fileURL)
  }
}

/// Minimal loopback HTTP stub that returns a scripted sequence of status codes.
private final class BenchHTTPStub: @unchecked Sendable {
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "BenchHTTPStub")
  private let listener: NWListener
  private let statuses: [Int]
  private let successBody: Data
  private var count = 0
  private var connections: [NWConnection] = []

  var requestCount: Int { lock.withLock { count } }

  init(statuses: [Int], successBody: Data) throws {
    self.statuses = statuses
    self.successBody = successBody
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback
    self.listener = try NWListener(using: params, on: .any)
  }

  func start() async throws -> UInt16 {
    listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
    return try await withCheckedThrowingContinuation { cont in
      let guardLock = NSLock()
      var resumed = false
      listener.stateUpdateHandler = { [listener] state in
        let finish: (Result<UInt16, Error>) -> Void = { result in
          let shouldResume = guardLock.withLock { () -> Bool in
            defer { resumed = true }
            return !resumed
          }
          if shouldResume { cont.resume(with: result) }
        }
        switch state {
        case .ready: finish(.success(listener.port?.rawValue ?? 0))
        case .failed(let err): finish(.failure(err))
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

  private func accept(_ conn: NWConnection) {
    lock.withLock { connections.append(conn) }
    conn.start(queue: queue)
    receive(conn, buffer: Data())
  }

  private func receive(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
      guard let self else { return }
      var buf = buffer
      if let data { buf.append(data) }
      if Self.hasCompleteRequest(buf) {
        let index = lock.withLock { () -> Int in
          let i = self.count
          self.count += 1
          return i
        }
        let status = index < statuses.count ? statuses[index] : 200
        let body = status == 200 ? successBody : Data(#"{"error":"transient"}"#.utf8)
        let head = "HTTP/1.1 \(status) Status\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
        return
      }
      guard error == nil, !isComplete else { return }
      receive(conn, buffer: buf)
    }
  }

  private static func hasCompleteRequest(_ buffer: Data) -> Bool {
    guard let sep = buffer.range(of: Data("\r\n\r\n".utf8)) else { return false }
    let head = String(decoding: buffer[..<sep.lowerBound], as: UTF8.self)
    let len = head.components(separatedBy: "\r\n")
      .first { $0.lowercased().hasPrefix("content-length:") }
      .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
    return buffer[sep.upperBound...].count >= len
  }
}

/// Loopback WebSocket server that completes the xAI handshake (`transcript.created`), accepts the
/// first binary audio chunk, and then abruptly drops the connection to simulate a mid-stream outage
/// without touching any external network endpoint.
private final class BenchDroppingWebSocketServer: @unchecked Sendable {
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "BenchDroppingWebSocketServer")
  private let listener: NWListener
  private var connections: [NWConnection] = []
  private var didDrop = false

  init() throws {
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback
    let wsOptions = NWProtocolWebSocket.Options()
    wsOptions.autoReplyPing = true
    wsOptions.setClientRequestHandler(queue) { _, _ in
      NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
    }
    params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
    self.listener = try NWListener(using: params, on: .any)
  }

  func start() async throws -> UInt16 {
    listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
    return try await withCheckedThrowingContinuation { cont in
      let once = NSLock()
      var resumed = false
      listener.stateUpdateHandler = { [listener] state in
        let finish: (Result<UInt16, Error>) -> Void = { result in
          let shouldResume = once.withLock { () -> Bool in
            defer { resumed = true }
            return !resumed
          }
          if shouldResume { cont.resume(with: result) }
        }
        switch state {
        case .ready: finish(.success(listener.port?.rawValue ?? 0))
        case .failed(let err): finish(.failure(err))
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

  func waitForDrop(timeout: TimeInterval) async -> Bool {
    let deadline = DictationClock.now() + timeout
    while DictationClock.now() < deadline {
      if lock.withLock({ didDrop }) { return true }
      try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return lock.withLock { didDrop }
  }

  private func accept(_ conn: NWConnection) {
    lock.withLock { connections.append(conn) }
    conn.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      if case .ready = state {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(
          content: Data(#"{"type":"transcript.created"}"#.utf8),
          contentContext: ctx,
          isComplete: true,
          completion: .idempotent
        )
        self.receiveAndDrop(conn)
      }
    }
    conn.start(queue: queue)
  }

  private func receiveAndDrop(_ conn: NWConnection) {
    conn.receiveMessage { [weak self] _, _, _, error in
      guard let self, error == nil else { return }
      self.lock.withLock { self.didDrop = true }
      conn.forceCancel()
    }
  }
}
