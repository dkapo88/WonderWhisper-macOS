import Testing
@testable import WonderWhisper

struct RecordingBarStateMapperTests {
  /// Feeds (isRecording, status) pairs in order, as the view model publishes them, and
  /// returns the bar state after each.
  private func run(_ steps: [(Bool, String)]) -> [RecordingBarState] {
    var mapper = RecordingBarStateMapper()
    return steps.map { mapper.update(isRecording: $0.0, status: $0.1) }
  }

  @Test func dictationRunsFromRecordingThroughTranscribingToDone() {
    var mapper = RecordingBarStateMapper()
    let states = [
      (true, "Idle"), (true, "Recording"),
      // The stop clears isRecording before the next status poll.
      (false, "Recording"), (false, "Transcribing"), (false, "Processing"), (false, "Inserting"),
      // Idle alone waits for the saved history entry.
      (false, "Idle")
    ].map { mapper.update(isRecording: $0.0, status: $0.1) }
    #expect(states == [
      .recording, .recording, .processing, .processing, .processing, .processing, .processing
    ])
    #expect(mapper.dictationSaved(hasText: true) == .done)
  }

  @Test func anEmptyDictationDismissesWithoutATick() {
    var mapper = RecordingBarStateMapper()
    _ = mapper.update(isRecording: true, status: "Recording")
    _ = mapper.update(isRecording: false, status: "Transcribing")
    // The entry can land before or after the Idle poll.
    #expect(mapper.dictationSaved(hasText: false) == .processing)
    #expect(mapper.update(isRecording: false, status: "Idle") == .hidden)

    var late = RecordingBarStateMapper()
    _ = late.update(isRecording: true, status: "Recording")
    #expect(late.update(isRecording: false, status: "Idle") == .processing)
    #expect(late.dictationSaved(hasText: false) == .hidden)
  }

  @Test func aSavedDictationBeforeIdleStillEndsOnTheTick() {
    var mapper = RecordingBarStateMapper()
    _ = mapper.update(isRecording: true, status: "Recording")
    _ = mapper.update(isRecording: false, status: "Inserting")
    _ = mapper.dictationSaved(hasText: true)
    #expect(mapper.update(isRecording: false, status: "Idle") == .done)
  }

  @Test func noHistoryEntryAfterIdleDismissesPlainly() {
    var mapper = RecordingBarStateMapper()
    _ = mapper.update(isRecording: true, status: "Recording")
    _ = mapper.update(isRecording: false, status: "Idle")
    #expect(mapper.isWaitingForSave)
    #expect(mapper.saveTimedOut() == .hidden)
  }

  @Test func agentHandOffCountsAsDone() {
    let states = run([(true, "Recording"), (false, "Transcribing"), (false, "Waiting for Hermes")])
    #expect(states.last == .done)
  }

  @Test func cancelWinsOverTheStatusesThatFollowIt() {
    var mapper = RecordingBarStateMapper()
    _ = mapper.update(isRecording: true, status: "Recording")
    #expect(mapper.cancel() == .cancelled)
    #expect(mapper.update(isRecording: false, status: "Recording") == .cancelled)
    #expect(mapper.update(isRecording: false, status: "Idle") == .cancelled)
    // A cancel with nothing recording changes nothing; the next press records again.
    #expect(mapper.cancel() == .cancelled)
    #expect(mapper.update(isRecording: true, status: "Idle") == .recording)
  }

  @Test func escapeDuringTranscribingCancels() {
    var mapper = RecordingBarStateMapper()
    _ = mapper.update(isRecording: true, status: "Recording")
    _ = mapper.update(isRecording: false, status: "Transcribing")
    #expect(mapper.cancel() == .cancelled)
  }

  @Test func errorsCarryAShortReasonWhenThereIsOne() {
    let offline = run([
      (true, "Recording"), (false, "Transcribing"),
      (false, "Error: The Internet connection appears to be offline.")
    ])
    #expect(offline.last == .error(message: "No connection"))
    let unknown = run([(true, "Recording"), (false, "Error: Unexpected response 500")])
    #expect(unknown.last == .error(message: nil))
    let startFailed = run([(true, "Idle"), (false, "Error: Recording start failed: busy")])
    #expect(startFailed.last == .error(message: "Microphone unavailable"))
  }

  @Test func theLastSessionsErrorIsNotShownAgain() {
    let states = run([
      (true, "Recording"), (false, "Error: Unexpected response 500"),
      // Next session starts while the status still holds the old error.
      (true, "Error: Unexpected response 500"), (true, "Recording"), (false, "Transcribing")
    ])
    #expect(states == [.recording, .error(message: nil), .recording, .recording, .processing])
  }

  @Test func theSameErrorTwiceInARowIsShownBothTimes() {
    let offline = "Error: The Internet connection appears to be offline."
    let states = run([
      (true, "Recording"), (false, offline),
      (true, offline), (true, "Recording"), (false, "Transcribing"), (false, offline)
    ])
    #expect(states.last == .error(message: "No connection"))
  }

  @Test func aStopThatNeverReachedALiveStageDismissesWithoutATick() {
    let states = run([(true, "Idle"), (false, "Idle")])
    #expect(states == [.recording, .hidden])
  }

  /// The QA sequence for a failed start: the bar hides on (false, Idle), then the error status
  /// arrives once the panel has ordered out.
  @MainActor @Test func aLateErrorAfterTheBarHidShowsThePanelAgain() {
    var shows = 0
    let controller = RecordingBarOverlayController(orderFront: { _ in shows += 1 })
    let model = controller.barView.model
    controller.update(isRecording: false, status: "Idle")
    controller.update(isRecording: true, status: "Idle")
    controller.update(isRecording: false, status: "Idle")
    for _ in 0..<200 { model.advance(by: 0.01) }
    #expect(model.isFullyHidden)

    shows = 0
    controller.update(isRecording: false, status: "Error: Recording start failed: busy")
    for _ in 0..<50 { model.advance(by: 0.01) }
    #expect(shows == 1)
    #expect(model.state == .error(message: "Microphone unavailable"))
    #expect(model.makeFrame().alpha > 0.9)
  }

  @Test func idleStatusesOutsideASessionLeaveTheBarAlone() {
    let states = run([(false, "Idle"), (false, "Transcribing"), (false, "Waiting for Codex")])
    #expect(states == [.hidden, .hidden, .hidden])
  }
}
