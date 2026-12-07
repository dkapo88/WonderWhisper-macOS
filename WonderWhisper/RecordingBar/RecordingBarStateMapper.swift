import Foundation

/// Turns what the view model publishes about a dictation into the bar's state.
///
/// The inputs are `isRecording`, the polled `status` string ("Recording", "Transcribing",
/// "Processing", "Inserting", "Idle", "Error: …" or an agent's "Waiting for …") and an
/// explicit cancel. Done and cancelled are moments rather than states the app holds, so the
/// mapper remembers where the session is; the bar then dismisses itself.
struct RecordingBarStateMapper {
  private(set) var state: RecordingBarState = .hidden
  /// The controller reported a live stage this session. A stop that never got that far
  /// (a start that failed, a tap too short to poll) is dismissed without a tick.
  private var sawLiveStatus = false
  /// The status when the session began, so an error left over from the previous session
  /// is not shown again. Cleared once the session reaches a live stage.
  private var statusAtStart = ""

  private static let liveStatuses: Set<String> = [
    "Recording", "Transcribing", "Processing", "Inserting"
  ]

  private var isLive: Bool { state == .recording || state == .processing }

  mutating func update(isRecording: Bool, status: String) -> RecordingBarState {
    if isRecording {
      if state != .recording {
        sawLiveStatus = false
        statusAtStart = status
      }
      if Self.liveStatuses.contains(status) { reachedLiveStage() }
      state = .recording
      return state
    }
    if Self.liveStatuses.contains(status) {
      reachedLiveStage()
      if isLive { state = .processing }
    } else if status.hasPrefix("Error"), status != statusAtStart {
      state = .error(message: Self.shortReason(for: status))
      statusAtStart = status
    } else if isLive {
      state = sawLiveStatus ? .done : .hidden
    }
    return state
  }

  private mutating func reachedLiveStage() {
    sawLiveStatus = true
    statusAtStart = ""
  }

  /// Cancel from the bar's button or Escape. Only a live session can be cancelled.
  mutating func cancel() -> RecordingBarState {
    if isLive { state = .cancelled }
    return state
  }

  /// A few words for the bar, or nil to show only the error glyph. App errors are long
  /// sentences; the full text stays in the log and the history.
  static func shortReason(for status: String) -> String? {
    let text = status.lowercased()
    if text.contains("api key") { return "No API key" }
    let offline = ["offline", "network", "internet", "connect to the server", "timed out"]
    if offline.contains(where: text.contains) { return "No connection" }
    if text.contains("recording start failed") || text.contains("no recording file") {
      return "Microphone unavailable"
    }
    return nil
  }
}
