import Foundation
import Testing
@testable import WonderWhisper

/// Replays a WAV fixture through the real `DictationController` and checks the `[Timing]`
/// record: every stop-to-paste stage is populated, the stages add up, and the clock is the
/// monotonic one. Offline: the chat endpoint is a stub and files stay in the temporary folder.
@Suite(.serialized)
struct DictationReplayTimingTests {
  private typealias Harness = DictationReplayHarness

  private static func milliseconds(_ seconds: TimeInterval?) -> Int? {
    seconds.map { Int(($0 * 1_000).rounded()) }
  }

  /// Every stage takes a scripted time on a hand-moved clock, so each field is exact. The
  /// clock only moves when a stage moves it: a field that still read the wall clock (as `llmMs`
  /// once did) would show the few real milliseconds the stub took, not its scripted time.
  @Test func scriptedReplayReportsEachStageExactly() async throws {
    var script = Harness.Script()
    script.transcript = "um send the notes to the team"
    script.llmAnswer = "Send the notes to the team."
    script.audioSeconds = 1.2
    // The capture-stopped callback runs alongside the stages, so on a hand-moved clock it
    // takes no time of its own here; `captureStoppedCallbackRunsAlongsideTranscription` times it.
    script.delays = Harness.StageDelays(
      chordGuard: 0.160, stopHop: 0.012, captureStop: 0.018,
      asr: 0.240, selectedText: 0.030, activeTextField: 0.020, llm: 0.420, paste: 0.035
    )
    script.screen.activeTextField = "Draft reply"
    let clock = Harness.ScriptedClock()
    let harness = try await Harness.make(script, pace: .scripted(clock))
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.state == .idle)
    #expect(run.inserted == ["Send the notes to the team. "])
    let timings = try #require(run.timings)
    #expect(timings.outcome == "pasteIssued")
    #expect(timings.engine == "replay-file-engine")
    #expect(Self.milliseconds(DictationStageTimings.span(timings.keyUp, timings.stopEntered)) == 172)
    #expect(Self.milliseconds(timings.releaseTail) == 0)
    #expect(Self.milliseconds(timings.captureStop) == 18)
    #expect(timings.onCaptureStopped != nil)
    #expect(Self.milliseconds(timings.asr) == 240)
    // The selection and the focused field were read while recording (50 ms there), so the
    // stop path spends nothing on them.
    #expect(Self.milliseconds(timings.contextGather) == 0)
    let reads = harness.screen.textReads
    #expect(reads.selected == 1 && reads.field == 1)
    #expect(timings.screenContextState == .disabled)
    #expect(timings.screenContextWait == nil)
    #expect(Self.milliseconds(timings.llm) == 420)
    #expect(Self.milliseconds(timings.paste) == 35)
    #expect(timings.pasteMethod == .axMenu)
    #expect(Self.milliseconds(DictationStageTimings.span(timings.keyUp, timings.pasteIssued)) == 885)
    #expect(abs(try #require(timings.unaccounted)) < 0.000_001)
    // The WAV fixture really went through audio prep.
    #expect(Self.milliseconds(timings.audioSeconds) == 1_200)

    let line = timings.logLine()
    for field in [
      "keyUpToStopEnterMs=172", "captureStopMs=18", "onCaptureStoppedMs=", "asrMs=240",
      "contextGatherMs=0", "screenContextWaitMs=-", "screenContextState=disabled",
      "llmMs=420", "pasteMs=35", "pasteMethod=axMenu", "keyUpToPasteIssuedMs=885",
      "unaccountedMs=0", "audioMs=1200"
    ] {
      #expect(line.contains(field), "\(field) missing from \(line)")
    }
    // Durations and ids only: no transcript, cleaned text, context or key.
    for secret in ["notes", "team", "Draft", "Replay Notes", Harness.apiKey] {
      #expect(!line.contains(secret))
    }

    // The one cleanup request was answered by the stub and its network timings were reported.
    #expect(harness.chat.requestHosts == [harness.chat.host])
    let network = try #require(await harness.networkMetrics(count: 1).first)
    // A live dictation's cleanup is streamed.
    #expect(network.kind == .stream)
    #expect(network.route == "custom")
    #expect(network.status == 200)
    #expect(!network.logLine().contains(Harness.apiKey))
    #expect(!network.logLine().contains(harness.chat.host))
  }

  /// The same replay on the app's monotonic clock, with the default release tail.
  @Test func monotonicReplayPopulatesEveryStageWithinBounds() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    script.releaseTail = DictationController.defaultReleaseTail
    script.delays = Harness.StageDelays(
      chordGuard: 0.040, stopHop: 0.010, captureStop: 0.020, onCaptureStopped: 0.015,
      asr: 0.060, selectedText: 0.020, activeTextField: 0.015, llm: 0.050, paste: 0.025
    )
    script.screen.activeTextField = "Draft reply"
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    let before = DictationClock.now()
    let run = await harness.dictate()
    let after = DictationClock.now()

    #expect(run.inserted == ["Hello world. "])
    let timings = try #require(run.timings)
    // Waiting never returns early, so each stage is at least its scripted time.
    let slack = 0.002
    let stopEnter = try #require(DictationStageTimings.span(timings.keyUp, timings.stopEntered))
    #expect(stopEnter >= 0.050 - slack)
    // The release tail keeps its 200 ms floor.
    #expect(try #require(timings.releaseTail) >= DictationController.defaultReleaseTail - 0.005)
    #expect(try #require(timings.captureStop) >= 0.020 - slack)
    #expect(try #require(timings.onCaptureStopped) >= 0.015 - slack)
    #expect(try #require(timings.audioPrep) >= 0)
    #expect(try #require(timings.asr) >= 0.060 - slack)
    #expect(try #require(timings.vocabulary) >= 0)
    // Read while recording, so nothing is left to gather at the stop.
    #expect(try #require(timings.contextGather) >= 0)
    #expect(try #require(timings.llm) >= 0.050 - slack)
    #expect(try #require(timings.paste) >= 0.025 - slack)
    #expect(timings.pasteMethod == .axMenu)

    // Self-consistency: the stages never overlap, so they cannot exceed the total, and what
    // is left over is only scheduling between them. The bound is loose because a busy test
    // runner can stall any hop; the scripted replay above pins the remainder at exactly zero.
    let total = try #require(DictationStageTimings.span(timings.keyUp, timings.pasteIssued))
    let unaccounted = try #require(timings.unaccounted)
    let stages = timings.stopToPasteStages.reduce(0) { $0 + ($1 ?? 0) }
    #expect(abs(stages + unaccounted - total) < 0.000_001)
    #expect(unaccounted > -0.001)
    #expect(unaccounted < 1.0, "unaccounted \(unaccounted)s of \(total)s")
    #expect(total <= after - before)
    #expect(timings.stopToPasteStages.allSatisfy { ($0 ?? 0) >= 0 })
  }

  enum ScreenCase: String, CaseIterable {
    case ready, noTerms, readyAfterWait, timeout
    /// Quick terms are in and the refinement is still running when the transcript arrives.
    case quickTermsWhileRefining
    /// The refinement finished first, so its terms replaced the quick ones.
    case refinedInTime
  }

  @Test(arguments: ScreenCase.allCases)
  func screenContextWaitReportsItsStateAndTier(_ screenCase: ScreenCase) async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    script.screen.enabled = true
    let gate = Harness.Gate()
    switch screenCase {
    case .ready:
      // The capture finishes while transcription is still running.
      script.screen.terms = ["Quarterly Roadmap", "Tamsin"]
      script.delays.asr = 0.15
    case .noTerms:
      script.delays.asr = 0.15
    case .readyAfterWait:
      // The capture finishes a moment after the controller starts waiting for it.
      script.screen.terms = ["Quarterly Roadmap", "Tamsin"]
      script.screen.captureGate = gate
      script.screen.openGateAfterTranscription = 0.06
    case .timeout:
      script.screen.terms = ["Quarterly Roadmap", "Tamsin"]
      script.screen.captureGate = gate
    case .quickTermsWhileRefining:
      script.screen.localTerms = ["Quarterly Roadmap", "Tamsin"]
      script.screen.terms = ["Refined Roadmap"]
      script.screen.method = .appleIntelligence
      script.screen.captureGate = gate
      script.delays.asr = 0.4
    case .refinedInTime:
      script.screen.localTerms = ["Quarterly Roadmap", "Tamsin"]
      script.screen.terms = ["Refined Roadmap"]
      script.screen.method = .appleIntelligence
      script.delays.asr = 0.4
    }
    let harness = try await Harness.make(script, pace: .real)
    defer {
      gate.open()
      harness.cleanUp()
    }
    let run = await harness.dictate()

    #expect(run.inserted == ["Hello world. "])
    let timings = try #require(run.timings)
    let wait = try #require(timings.screenContextWait)
    let prompt = harness.chat.userMessages.first?.first ?? ""
    let sentTerms = prompt.contains("Quarterly Roadmap, Tamsin")
    var expectedState = screenCase.rawValue
    switch screenCase {
    case .ready:
      #expect(timings.screenContextState == .ready)
      #expect(timings.screenContextTier == ScreenContextPreprocessingMethod.localKeywords.rawValue)
      #expect(wait < 0.4)
      #expect(sentTerms == true)
    case .noTerms:
      #expect(timings.screenContextState == .noTerms)
      #expect(timings.screenContextTier == nil)
      #expect(wait < 0.4)
      #expect(sentTerms == false)
    case .readyAfterWait:
      #expect(timings.screenContextState == .readyAfterWait)
      #expect(timings.screenContextTier == ScreenContextPreprocessingMethod.localKeywords.rawValue)
      #expect(wait >= 0.04)
      #expect(sentTerms == true)
    case .timeout:
      #expect(timings.screenContextState == .timeout)
      #expect(timings.screenContextTier == nil)
      #expect(wait >= 0.45)
      #expect(sentTerms == false)
      // Abandoning the capture really cancels it.
      #expect(harness.screen.cancelledCaptureCount == 1)
    case .quickTermsWhileRefining:
      // The quick terms are used at once: no wait, nothing discarded, and the refinement
      // still running is cancelled instead of left to finish for nobody.
      // (A runner that stalls until the transcript is back sees them a moment into the wait.)
      let state = try #require(timings.screenContextState)
      expectedState = state.rawValue
      #expect(state == .ready || state == .readyAfterWait)
      #expect(timings.screenContextTier == ScreenContextPreprocessingMethod.localKeywords.rawValue)
      if state == .ready { #expect(wait < 0.4) }
      #expect(sentTerms == true)
      #expect(!prompt.contains("Refined Roadmap"))
      #expect(harness.screen.cancelledCaptureCount == 1)
    case .refinedInTime:
      expectedState = "ready"
      #expect(timings.screenContextState == .ready)
      #expect(timings.screenContextTier == ScreenContextPreprocessingMethod.appleIntelligence.rawValue)
      #expect(wait < 0.4)
      #expect(prompt.contains("Refined Roadmap"))
      #expect(sentTerms == false)
      #expect(harness.screen.cancelledCaptureCount == 0)
    }
    #expect(timings.logLine().contains("screenContextState=\(expectedState)"))
    #expect(try #require(timings.unaccounted) > -0.001)
  }

  /// A failed cleanup request still pastes the raw transcript, and its time is still reported.
  @Test func failedCleanupFallsBackToTheTranscriptAndIsTimed() async throws {
    var script = Harness.Script()
    script.transcript = "ship the build on friday"
    script.llmAnswer = "unused"
    script.llmStatus = 503
    script.delays.llm = 0.300
    let harness = try await Harness.make(script, pace: .scripted(Harness.ScriptedClock()))
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.inserted == ["ship the build on friday "])
    let timings = try #require(run.timings)
    #expect(timings.outcome == "pasteIssued")
    #expect(Self.milliseconds(timings.llm) == 300)
    #expect(harness.chat.requestBodies.count == 1)
  }

  /// With cleanup off there is no model stage, and nothing is sent anywhere.
  @Test func cleanupOffSkipsTheModelStage() async throws {
    var script = Harness.Script()
    script.transcript = "plain words"
    script.delays.asr = 0.100
    script.pasteMethod = .cgEvent
    let harness = try await Harness.make(script, pace: .scripted(Harness.ScriptedClock()))
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.inserted == ["plain words "])
    let timings = try #require(run.timings)
    #expect(timings.llm == nil)
    #expect(timings.screenContextState == .disabled)
    #expect(timings.pasteMethod == .cgEvent)
    #expect(Self.milliseconds(DictationStageTimings.span(timings.keyUp, timings.pasteIssued)) == 100)
    #expect(abs(try #require(timings.unaccounted)) < 0.000_001)
    #expect(harness.chat.requestBodies.isEmpty)
    #expect(harness.reports.networkMetrics.isEmpty)
  }

  /// The transcription-only stop (integrations) times its stages too, without a paste.
  @Test func transcriptionOnlyStopTimesItsStagesWithoutAPaste() async throws {
    var script = Harness.Script()
    script.transcript = "status update for the channel"
    script.delays = Harness.StageDelays(
      captureStop: 0.018, asr: 0.240, selectedText: 0.030, activeTextField: 0.020
    )
    script.screen.selectedText = "the roadmap paragraph"
    let clock = Harness.ScriptedClock()
    let harness = try await Harness.make(script, pace: .scripted(clock))
    defer { harness.cleanUp() }

    await harness.startRecording()
    let released = clock.now
    clock.advance(0.009)
    let result = try await harness.controller.finishTranscriptionOnly(
      trigger: DictationTriggerTimes(keyEvent: released, callback: released),
      onCaptureStopped: {}
    )

    #expect(result?.transcript == "status update for the channel")
    #expect(harness.inserter.inserted.isEmpty)
    let timings = try #require(harness.reports.stageTimings.last)
    #expect(timings.outcome == "transcriptOnly")
    #expect(Self.milliseconds(DictationStageTimings.span(timings.keyUp, timings.stopEntered)) == 9)
    #expect(Self.milliseconds(timings.captureStop) == 18)
    #expect(timings.onCaptureStopped != nil)
    #expect(Self.milliseconds(timings.asr) == 240)
    // The selection was read while recording; with one, the focused field is not read at all.
    #expect(Self.milliseconds(timings.contextGather) == 0)
    #expect(result?.selectedText == "the roadmap paragraph")
    let reads = harness.screen.textReads
    #expect(reads.selected == 1 && reads.field == 0)
    #expect(timings.pasteMethod == nil)
    #expect(timings.unaccounted == nil)
  }

  /// An insertion that was blocked or could not be sent is not reported as a paste: it has its
  /// own outcome and no paste-issued time, while the time spent trying is still on the line.
  @Test(arguments: [DictationPasteMethod.qaGuard, .notTrusted])
  func insertionThatSendsNoPasteIsNotReportedAsOne(_ method: DictationPasteMethod) async throws {
    var script = Harness.Script()
    script.transcript = "plain words"
    script.delays.asr = 0.100
    script.delays.paste = 0.035
    script.pasteMethod = method
    let harness = try await Harness.make(script, pace: .scripted(Harness.ScriptedClock()))
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.state == .idle)
    let timings = try #require(run.timings)
    #expect(timings.outcome == (method == .qaGuard ? "pasteBlocked" : "pasteUntrusted"))
    #expect(timings.pasteMethod == method)
    #expect(Self.milliseconds(timings.paste) == 35)
    #expect(timings.pasteIssued == nil)
    #expect(timings.unaccounted == nil)
    let line = timings.logLine()
    for field in ["pasteMs=35", "pasteMethod=\(method.rawValue)", "keyUpToPasteIssuedMs=-",
                  "unaccountedMs=-", "asrMs=100"] {
      #expect(line.contains(field), "\(field) missing from \(line)")
    }
    #expect(!line.contains("outcome=pasteIssued"))
  }

  /// A cancel during the release tail ends that session with the tail's own length on its
  /// line. The stop it interrupted resumes later, and by then the next session may have begun:
  /// it must not write its tail there.
  @Test func cancelledReleaseTailIsTimedOnItsOwnSessionOnly() async throws {
    var script = Harness.Script()
    // Long enough that only the cancel ends the tail.
    script.releaseTail = 30
    let clock = Harness.ScriptedClock()
    let harness = try await Harness.make(script, pace: .scripted(clock))
    defer { harness.cleanUp() }
    let controller = harness.controller

    for round in 1...10 {
      await controller.toggle(userPrompt: "")
      let readsBeforeStop = clock.reads
      let stop = Task { await controller.finish(userPrompt: "") }
      // The stop reads the clock as it begins and first suspends inside the tail, so once a
      // read shows up, the next call into the controller finds the tail in progress.
      let deadline = Date().addingTimeInterval(20)
      while clock.reads == readsBeforeStop, Date() < deadline {
        try await Task.sleep(nanoseconds: 1_000_000)
      }
      try #require(clock.reads > readsBeforeStop, "round \(round): the stop never began")
      #expect(await controller.currentState() == .recording)

      clock.advance(0.080)
      await controller.cancel()
      let cancelled = try #require(harness.reports.stageTimings.last)
      #expect(cancelled.outcome == "cancelled", "round \(round)")
      #expect(Self.milliseconds(cancelled.releaseTail) == 80, "round \(round)")
      #expect(cancelled.captureStopped == nil && cancelled.pasteIssued == nil, "round \(round)")

      // The next session starts while the interrupted stop may still be unwinding. It never
      // has a tail of its own, so any tail time on its line came from the old session.
      clock.advance(4)
      await controller.toggle(userPrompt: "")
      await stop.value
      await controller.cancel()
      let next = try #require(harness.reports.stageTimings.last)
      #expect(next.session == cancelled.session + 1, "round \(round)")
      #expect(next.outcome == "cancelled", "round \(round)")
      #expect(next.releaseTail == nil, "round \(round)")
      #expect(next.logLine().contains("releaseTailMs=-"), "round \(round)")
    }

    #expect(harness.reports.stageTimings.count == 20)
    #expect(harness.inserter.inserted.isEmpty)
    #expect(harness.recorder.recordedFiles.isEmpty)
    #expect(await controller.currentState() == .idle)
  }

  /// The replay touches only its scratch folder and its stubbed endpoint.
  @Test func replayStaysOfflineAndInsideTheTemporaryFolder() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    let harness = try await Harness.make(script, pace: .scripted(Harness.ScriptedClock()))

    await harness.dictate()
    await harness.dictate()

    let scratch = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
    let touched = harness.recorder.recordedFiles + harness.transcriber.transcribedFiles
    #expect(touched.count == 4)
    for file in touched {
      #expect(file.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(scratch + "/"))
    }
    // Both requests were answered by the stub, for a host that cannot resolve.
    #expect(harness.chat.requestHosts == [harness.chat.host, harness.chat.host])
    #expect(harness.chat.host.hasSuffix(".invalid"))
    #expect(harness.reports.stageTimings.map(\.session) == [1, 2])

    harness.cleanUp()
    #expect(!FileManager.default.fileExists(atPath: harness.directory.path))
  }
}
