import Foundation

/// A streaming engine's transcript so far: the finalised words plus the provisional tail, as
/// the live overlay shows it.
protocol DictationPreviewTranscriptProviding: Sendable {
  func previewTranscriptSnapshot() async -> String
}

/// Shadow mode for a speculative cleanup request: it measures, and changes nothing.
///
/// A streaming engine already has most of the transcript when the key is released. If the
/// cleanup request could be sent then, the release tail, the capture stop and the engine's
/// finalisation would run beside the model instead of ahead of it. That only works when the
/// text at that moment is exactly the final text, so this records how often it is, at three
/// moments: the stop reaching the controller (the key-up as the app sees it), 150 ms later
/// while the release tail is still running, and the capture stopping.
///
/// It reads the preview and compares strings. No request is sent, nothing is waited for on
/// the way to the paste, and the dictation's text never depends on it.
struct DictationSpeculativeShadow {
  /// The second snapshot is taken this long after the stop reached the controller.
  static let delayedSnapshotAfter: TimeInterval = 0.15

  private let source: any DictationPreviewTranscriptProviding
  private let atKeyUp: Task<String, Never>
  /// Nil when the release tail ended before the snapshot was due.
  private let afterDelay: Task<String?, Never>
  private(set) var atCaptureStop: Task<String, Never>?

  /// Takes the key-up snapshot and schedules the delayed one. Both read on the engine's own
  /// executor, so the caller goes straight on to the release tail.
  init(source: any DictationPreviewTranscriptProviding) {
    self.source = source
    atKeyUp = Task.detached(priority: .userInitiated) { await source.previewTranscriptSnapshot() }
    let delay = UInt64(Self.delayedSnapshotAfter * 1_000_000_000)
    afterDelay = Task.detached(priority: .userInitiated) {
      do { try await Task.sleep(nanoseconds: delay) } catch { return nil }
      return await source.previewTranscriptSnapshot()
    }
  }

  /// The release tail is over: a delayed snapshot that is not due yet is never taken.
  func releaseTailEnded() {
    afterDelay.cancel()
  }

  /// The capture stopped. The engine's finalisation waits for this read (`atCaptureStop`), so
  /// the snapshot is always the text from before it.
  mutating func captureStopped() {
    let source = self.source
    atCaptureStop = Task.detached(priority: .userInitiated) { await source.previewTranscriptSnapshot() }
  }

  /// The session ended without a transcript to compare with.
  func cancel() {
    atKeyUp.cancel()
    afterDelay.cancel()
  }

  /// Whether each snapshot would have produced the request the final transcript produces.
  struct Hits: Equatable, Sendable {
    var keyUp: Bool?
    var afterDelay: Bool?
    var captureStop: Bool?
  }

  /// Compares each snapshot with `finalTranscript` byte for byte, after `corrected` has applied
  /// to the snapshot the same corrections the final transcript went through.
  func hits(finalTranscript: String, corrected: (String) -> String) async -> Hits {
    let keyUp = await atKeyUp.value
    let delayed = await afterDelay.value
    let captureStop = await atCaptureStop?.value
    return Hits(
      keyUp: Self.isHit(keyUp, finalTranscript: finalTranscript, corrected: corrected),
      afterDelay: Self.isHit(delayed, finalTranscript: finalTranscript, corrected: corrected),
      captureStop: Self.isHit(captureStop, finalTranscript: finalTranscript, corrected: corrected)
    )
  }

  /// Nil when there was no snapshot. Otherwise true only when the two texts are the same
  /// bytes: one character of difference would have been a different request.
  static func isHit(
    _ snapshot: String?, finalTranscript: String, corrected: (String) -> String
  ) -> Bool? {
    guard let snapshot else { return nil }
    return Array(corrected(snapshot).utf8) == Array(finalTranscript.utf8)
  }
}
