import Foundation
import Testing
@testable import WonderWhisper

struct DictationStageTimingsTests {
  @Test func eventTimestampInNanosecondsConvertsToUptimeSeconds() {
    let now: TimeInterval = 1_000
    let raw = UInt64((now - 0.25) * 1_000_000_000)
    let uptime = DictationClock.uptime(fromEventTimestamp: raw, now: now, ticksToNanoseconds: 125.0 / 3.0)
    #expect(abs(uptime - (now - 0.25)) < 0.000_001)
  }

  @Test func eventTimestampInMachTicksConvertsToUptimeSeconds() {
    let now: TimeInterval = 1_000
    let ticksToNanoseconds = 125.0 / 3.0
    let raw = UInt64((now - 0.25) * 1_000_000_000 / ticksToNanoseconds)
    let uptime = DictationClock.uptime(
      fromEventTimestamp: raw,
      now: now,
      ticksToNanoseconds: ticksToNanoseconds
    )
    #expect(abs(uptime - (now - 0.25)) < 0.000_01)
  }

  @Test func implausibleEventTimestampFallsBackToNow() {
    #expect(DictationClock.uptime(fromEventTimestamp: 0, now: 50) == 50)
    #expect(DictationClock.uptime(fromEventTimestamp: 3, now: 50, ticksToNanoseconds: 1) == 50)
  }

  @Test func timingLineReportsStageDurationsInMilliseconds() {
    var timings = DictationStageTimings(session: 7, engine: "parakeet-local")
    timings.physicalKeyDown = 10.000
    timings.hotkeyCallback = 10.160
    timings.recorderStarted = 10.400
    timings.keyUp = 13.000
    timings.captureStopped = 13.250
    timings.audioPrep = 0.004
    timings.asr = 0.180
    timings.vocabulary = 0.001
    timings.paste = 0.030
    timings.pasteIssued = 13.500
    timings.audioSeconds = 3.2
    timings.modelWarmAtStart = true
    timings.modelWarmAtASR = true
    timings.outcome = "pasteIssued"

    let line = timings.logLine()
    #expect(line.hasPrefix("[Timing] session=7 engine=parakeet-local outcome=pasteIssued"))
    #expect(line.contains("audioMs=3200"))
    #expect(line.contains("warmAtStart=1 warmAtAsr=1"))
    #expect(line.contains("keyDownToCallbackMs=160"))
    #expect(line.contains("callbackToRecorderMs=240"))
    #expect(line.contains("keyDownToRecorderMs=400"))
    #expect(line.contains("keyUpToCaptureStoppedMs=250"))
    #expect(line.contains("asrMs=180"))
    #expect(line.contains("llmMs=-"))
    #expect(line.contains("pasteMs=30"))
    #expect(line.contains("keyUpToPasteIssuedMs=500"))
  }

  /// A full stop-to-paste timeline: every stage is on the line and nothing is unaccounted.
  private func completeTimeline() -> DictationStageTimings {
    var timings = DictationStageTimings(session: 9, engine: "soniox-streaming")
    timings.keyUp = 20.000
    timings.stopEntered = 20.165
    timings.releaseTail = 0.200
    timings.captureStop = 0.015
    timings.captureStopped = 20.380
    // Runs alongside the stages below, so it is on the line but not in their sum.
    timings.onCaptureStopped = 0.006
    timings.audioPrep = 0.010
    timings.asr = 0.250
    timings.vocabulary = 0.001
    timings.contextGather = 0.040
    timings.screenContextWait = 0.075
    timings.screenContextState = .readyAfterWait
    timings.screenContextTier = "LocalKeywordTerms"
    timings.llm = 0.600
    timings.paste = 0.044
    timings.pasteMethod = .axMenu
    timings.pasteIssued = 21.400
    timings.outcome = "pasteIssued"
    return timings
  }

  @Test func timingLineCarriesEveryStopToPasteStage() {
    let line = completeTimeline().logLine()
    for field in [
      "keyUpToStopEnterMs=165", "releaseTailMs=200", "captureStopMs=15",
      "keyUpToCaptureStoppedMs=380", "onCaptureStoppedMs=6", "audioPrepMs=10", "asrMs=250",
      "vocabMs=1", "contextGatherMs=40", "screenContextWaitMs=75",
      "screenContextState=readyAfterWait", "screenContextTier=LocalKeywordTerms", "llmMs=600",
      "pasteMs=44", "pasteMethod=axMenu", "keyUpToPasteIssuedMs=1400", "unaccountedMs=0"
    ] {
      #expect(line.contains(field), "\(field) missing from \(line)")
    }
  }

  @Test func unaccountedIsTheTotalMinusTheRecordedStages() throws {
    let complete = completeTimeline()
    #expect(abs(try #require(complete.unaccounted)) < 0.000_001)

    // A stall no stage measures shows up as unaccounted time.
    var stalled = complete
    stalled.pasteIssued = 21.720
    #expect(abs(try #require(stalled.unaccounted) - 0.320) < 0.000_001)
    #expect(stalled.logLine().contains("unaccountedMs=320"))

    // A stage that was never recorded counts as zero, so its time is unaccounted too.
    var missingStage = complete
    missingStage.llm = nil
    #expect(abs(try #require(missingStage.unaccounted) - 0.600) < 0.000_001)

    // The capture-stopped callback overlaps transcription, so however long it takes it is
    // neither a stage nor unaccounted time.
    var slowCallback = complete
    slowCallback.onCaptureStopped = 0.900
    #expect(abs(try #require(slowCallback.unaccounted)) < 0.000_001)
    #expect(slowCallback.logLine().contains("onCaptureStoppedMs=900"))
    #expect(!slowCallback.stopToPasteStages.contains(0.900))
  }

  /// Only a paste that was sent is called `pasteIssued`; the other insertion results have
  /// their own outcome.
  @Test func pasteOutcomeSeparatesAPasteFromABlockedUntrustedOrSkippedOne() {
    let sent: [DictationPasteMethod] = [.firstResponder, .axValue, .axMenu, .appleScript, .cgEvent]
    for method in sent {
      #expect(method.issuedPaste, "\(method)")
      #expect(method.outcome == "pasteIssued", "\(method)")
    }
    let notSent: [(DictationPasteMethod, String)] = [
      (.qaGuard, "pasteBlocked"), (.notTrusted, "pasteUntrusted"), (.none, "pasteSkipped")
    ]
    for (method, outcome) in notSent {
      #expect(!method.issuedPaste, "\(method)")
      #expect(method.outcome == outcome, "\(method)")
    }
  }

  /// A dictation whose paste was not sent keeps its insertion time and method on the line, with
  /// no paste-issued span and nothing counted as unaccounted.
  @Test func blockedPasteLineHasNoPasteIssuedSpan() {
    var blocked = completeTimeline()
    blocked.pasteMethod = .qaGuard
    blocked.outcome = DictationPasteMethod.qaGuard.outcome
    blocked.pasteIssued = nil

    let line = blocked.logLine()
    #expect(line.contains(" outcome=pasteBlocked "))
    for field in ["pasteMs=44", "pasteMethod=qaGuard", "keyUpToPasteIssuedMs=-", "unaccountedMs=-"] {
      #expect(line.contains(field), "\(field) missing from \(line)")
    }
    #expect(!line.contains("outcome=pasteIssued"))
  }

  @Test func unaccountedNeedsBothEndsOfTheTimeline() {
    var noPaste = completeTimeline()
    noPaste.pasteIssued = nil
    #expect(noPaste.unaccounted == nil)
    #expect(noPaste.logLine().contains("unaccountedMs=-"))

    let empty = DictationStageTimings(session: 1, engine: "parakeet-local").logLine()
    for field in [
      "keyUpToStopEnterMs=-", "onCaptureStoppedMs=-", "contextGatherMs=-",
      "screenContextWaitMs=-", "screenContextState=-", "screenContextTier=-", "pasteMs=-",
      "pasteMethod=-", "unaccountedMs=-"
    ] {
      #expect(empty.contains(field), "\(field)")
    }
  }

  @Test func timingLineHasOneValuePerFieldAndNoFreeText() {
    let line = completeTimeline().logLine()
    let fields = line.dropFirst("[Timing] ".count).split(separator: " ")
    #expect(fields.allSatisfy { $0.split(separator: "=").count == 2 })
    #expect(Set(fields.map { $0.split(separator: "=")[0] }).count == fields.count)
  }

  @Test func timingLineWithoutKeyEventMeasuresFromCallback() {
    var timings = DictationStageTimings(session: 1, engine: "soniox-streaming")
    timings.hotkeyCallback = 5
    timings.recorderStarted = 5.1
    let line = timings.logLine()
    #expect(line.contains("keyDownToCallbackMs=-"))
    #expect(line.contains("keyDownToRecorderMs=100"))
    #expect(line.contains("warmAtStart=-"))
  }
}
