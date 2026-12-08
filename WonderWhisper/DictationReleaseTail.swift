import Foundation

/// How long to keep recording after the user releases the hotkey, decided from 20 ms frame levels.
///
/// The default is the fixed 200 ms tail. Two exceptions, both conservative:
/// - Finish early when the user had already stopped talking: speech was heard, at least 60 ms of
///   quiet came right before release, and every frame since is quiet. The tail is shortened to
///   `max(40 ms, 200 ms - quiet before release)`, so at least 200 ms of continuous quiet is always
///   heard before stopping, the same quiet window the fixed tail ends on.
/// - Keep going when the user is still talking at the 200 ms mark (5+ speech frames, gaps of up to
///   2 frames): stop after 8 quiet frames (160 ms) in a row, or at 600 ms.
/// "Quiet" and "speech" are relative to the clip's noise floor with a dead band between them, so
/// a soft trailing sound is neither quiet (blocks the early finish) nor speech.
enum DictationReleaseTail {
  struct Frame: Equatable {
    /// Uptime (`DictationClock`) at which the frame's audio was captured.
    var start: TimeInterval
    var levelDBFS: Float
  }

  enum Decision: Equatable {
    case keepRecording
    case finish
  }

  static let frameSeconds: TimeInterval = 0.02
  static let standardTail: TimeInterval = 0.2
  static let minimumTail: TimeInterval = 0.04
  static let maximumTail: TimeInterval = 0.6
  static let quietBeforeReleaseFrames = 3
  static let extensionSpeechFrames = 5
  static let extensionGapFrames = 2
  static let extensionEndQuietFrames = 8
  /// Frames further apart than this skipped audio, which could have held speech, so quiet
  /// cannot be proven across them. 5 ms absorbs buffer rounding (a skipped remainder).
  static let maximumFrameGap: TimeInterval = 0.005
  /// How far behind the clock delivered audio may be when the extension is decided.
  static let deliveryDelay: TimeInterval = 0.06
  /// Frames needed before the noise floor is trusted.
  static let floorFrames = 10

  /// Classifies frame levels against the clip's noise floor: its quietest frame with any signal.
  /// A percentile would rise onto soft speech in a clip with little room noise; the minimum only
  /// errs low, which makes "quiet" stricter (the early finish happens less) and never cuts audio.
  struct Classifier {
    let floorDBFS: Float

    init?(_ frames: [Frame]) {
      guard frames.count >= DictationReleaseTail.floorFrames else { return nil }
      // Exact-zero frames (a device's first buffer) carry no room level.
      guard let floor = frames.map(\.levelDBFS).filter({ $0.isFinite && $0 > -150 }).min() else { return nil }
      floorDBFS = floor
    }

    func isSpeech(_ frame: Frame) -> Bool {
      frame.levelDBFS.isFinite && frame.levelDBFS >= max(floorDBFS + 10, -66)
    }

    /// Never NaN or infinite, never louder than -40 dBFS.
    func isQuiet(_ frame: Frame) -> Bool {
      frame.levelDBFS.isFinite && frame.levelDBFS < min(floorDBFS + 6, -40)
    }
  }

  static func decide(frames: [Frame], releasedAt release: TimeInterval, now: TimeInterval) -> Decision {
    // A microsecond of slack so 200 ms of clock arithmetic is 200 ms.
    let elapsed = now - release + 0.000_001
    if elapsed >= maximumTail { return .finish }
    guard let classifier = Classifier(frames) else {
      return elapsed >= standardTail ? .finish : .keepRecording
    }
    if canFinishEarly(frames, release: release, classifier: classifier) { return .finish }
    guard elapsed >= standardTail else { return .keepRecording }
    guard stillTalking(frames, at: release + standardTail, classifier: classifier) else { return .finish }
    let recent = frames.suffix(extensionEndQuietFrames)
    let quietEnding = recent.count == extensionEndQuietFrames
      && recent.allSatisfy(classifier.isQuiet)
      && (recent.first?.start ?? 0) >= release + standardTail - frameSeconds
    return quietEnding ? .finish : .keepRecording
  }

  private static func canFinishEarly(_ frames: [Frame], release: TimeInterval, classifier: Classifier) -> Bool {
    guard !hasGap(frames) else { return false }
    let before = frames.filter { $0.start + frameSeconds <= release }
    let after = frames.filter { $0.start + frameSeconds > release }
    // Speech clearly above the room: without that contrast the floor may itself be speech.
    guard before.contains(where: { classifier.isSpeech($0) && $0.levelDBFS >= classifier.floorDBFS + 20 }) else {
      return false
    }
    let quietBefore = before.reversed().prefix(while: classifier.isQuiet).count
    guard quietBefore >= quietBeforeReleaseFrames else { return false }
    let tail = max(minimumTail, standardTail - Double(min(quietBefore, 10)) * frameSeconds)
    guard let last = after.last, last.start + frameSeconds + 0.000_001 >= release + tail else { return false }
    return after.allSatisfy(classifier.isQuiet)
  }

  /// Sustained speech running up to `mark`: counted back from the last frame before it, allowing
  /// short gaps between syllables.
  private static func stillTalking(_ frames: [Frame], at mark: TimeInterval, classifier: Classifier) -> Bool {
    let upToMark = frames.filter { $0.start < mark }
    // Audio arrives a tap or two late; the run only has to reach the mark within that delay.
    guard let last = upToMark.last, last.start + frameSeconds >= mark - deliveryDelay else { return false }
    var speech = 0
    var gap = 0
    for frame in upToMark.reversed() {
      if classifier.isSpeech(frame) {
        speech += 1
        gap = 0
        if speech >= extensionSpeechFrames { return true }
      } else {
        // The run must reach the mark: leading non-speech counts as a gap too.
        gap += 1
        if gap > extensionGapFrames { return false }
      }
    }
    return false
  }

  private static func hasGap(_ frames: [Frame]) -> Bool {
    zip(frames, frames.dropFirst()).contains { $1.start - $0.start > frameSeconds + maximumFrameGap }
  }
}

/// Frame levels of the recording in progress: appended on the audio queue, read by the controller.
final class DictationReleaseTailFrames: @unchecked Sendable {
  private let lock = NSLock()
  private var frames: [DictationReleaseTail.Frame] = []
  /// 30 s of frames; the floor only needs the recent past.
  private let capacity = 1_500

  func reset() { lock.withLock { frames.removeAll(keepingCapacity: true) } }

  func append(_ frame: DictationReleaseTail.Frame) {
    lock.withLock {
      frames.append(frame)
      if frames.count > capacity { frames.removeFirst(frames.count - capacity) }
    }
  }

  func snapshot() -> [DictationReleaseTail.Frame] { lock.withLock { frames } }
}
