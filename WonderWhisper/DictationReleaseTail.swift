import Foundation

/// How long to keep recording after the user releases the hotkey, decided from 20 ms frame levels.
///
/// The tail is never shorter than the fixed 200 ms. It only extends, when the user is still
/// talking at the 200 ms mark (5+ speech frames, gaps of up to 2 frames): it then stops after
/// 160 ms of contiguous quiet audio, or at 600 ms. "Quiet" and "speech" are relative to the
/// clip's noise floor with a dead band between them, so a soft trailing sound is neither.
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
  static let standardTailNanoseconds: Int64 = 200_000_000
  static let maximumTailNanoseconds: Int64 = 600_000_000
  static let extensionSpeechFrames = 5
  static let extensionGapFrames = 2
  /// Audio time of contiguous quiet that ends an extension.
  static let extensionEndQuiet: TimeInterval = 0.16
  /// Frames starting further apart than this skipped audio, which could have held speech, so
  /// quiet cannot be proven across them (a skipped buffer remainder is under 5 ms).
  static let maximumFrameSpacing: TimeInterval = 0.025
  /// Host-time rounding allowed when comparing frame timestamps; far below any real overlap.
  static let timestampTolerance: TimeInterval = 0.000_001
  /// How far behind the clock delivered audio may be when the extension is decided.
  static let deliveryDelay: TimeInterval = 0.06
  /// Frames needed before the noise floor is trusted.
  static let floorFrames = 10

  /// Classifies frame levels against the clip's noise floor: its quietest frame with any signal.
  /// A percentile would rise onto soft speech in a clip with little room noise; the minimum only
  /// errs low, which makes "quiet" stricter (the extension ends later) and never cuts audio.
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
    // Whole nanoseconds, rounded down: the tail can never end before exactly 200 ms.
    let elapsed = Int64(((now - release) * 1e9).rounded(.down))
    if elapsed >= maximumTailNanoseconds { return .finish }
    guard elapsed >= standardTailNanoseconds else { return .keepRecording }
    guard let classifier = Classifier(frames),
          stillTalking(frames, at: release + standardTail, classifier: classifier) else { return .finish }
    let quietSince = release + standardTail - frameSeconds
    return endsInQuiet(frames, notBefore: quietSince, classifier: classifier) ? .finish : .keepRecording
  }

  /// The last 160 ms of delivered audio time is covered by quiet frames, all after `start`,
  /// with strictly increasing timestamps. A gap over 25 ms, or an equal, backwards or
  /// overlapping timestamp, means quiet is not proven, so the tail runs on (to the cap at most).
  private static func endsInQuiet(_ frames: [Frame], notBefore start: TimeInterval, classifier: Classifier) -> Bool {
    guard let last = frames.last, classifier.isQuiet(last) else { return false }
    let windowStart = last.start + frameSeconds - extensionEndQuiet
    guard windowStart >= start - timestampTolerance else { return false }
    var earliest = last
    for frame in frames.dropLast().reversed() {
      if earliest.start <= windowStart + timestampTolerance { return true }
      let spacing = earliest.start - frame.start
      guard spacing >= frameSeconds - timestampTolerance, spacing <= maximumFrameSpacing,
            classifier.isQuiet(frame) else { return false }
      earliest = frame
    }
    return earliest.start <= windowStart + timestampTolerance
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
