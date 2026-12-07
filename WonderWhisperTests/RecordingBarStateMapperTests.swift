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
    let states = run([
      (true, "Idle"), (true, "Recording"),
      // The stop clears isRecording before the next status poll.
      (false, "Recording"), (false, "Transcribing"), (false, "Processing"), (false, "Inserting"),
      (false, "Idle")
    ])
    #expect(states == [
      .recording, .recording, .processing, .processing, .processing, .processing, .done
    ])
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
      (true, "Error: Unexpected response 500"), (true, "Recording"), (false, "Idle")
    ])
    #expect(states == [.recording, .error(message: nil), .recording, .recording, .done])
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

  @Test func idleStatusesOutsideASessionLeaveTheBarAlone() {
    let states = run([(false, "Idle"), (false, "Transcribing"), (false, "Waiting for Codex")])
    #expect(states == [.hidden, .hidden, .hidden])
  }
}
