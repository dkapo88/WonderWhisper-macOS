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

  /// The whole nanoseconds left until the decision can next change without a new frame: the
  /// 200 ms floor first, then the 600 ms cap. At least 1, so a wait always makes progress.
  static func nanosecondsUntilNextDeadline(releasedAt release: TimeInterval, now: TimeInterval) -> UInt64 {
    let elapsed = Int64(((now - release) * 1e9).rounded(.down))
    let deadline = elapsed < standardTailNanoseconds ? standardTailNanoseconds : maximumTailNanoseconds
    return UInt64(max(1, deadline - elapsed))
  }

  /// Waits out the tail and returns when `decide` says finish. Between decisions it sleeps until
  /// the only things that can change one: the 200 ms floor, the 600 ms cap, or a new frame. So
  /// the tail ends the moment it may, with no polling interval added on top, and it never ends
  /// before the floor because the wait before it is that full remaining time.
  /// Throws `CancellationError` when the task is cancelled (Escape during the tail).
  static func waitUntilFinished(
    frames: DictationReleaseTailFrames,
    releasedAt release: TimeInterval,
    clock: @Sendable () -> TimeInterval = { DictationClock.now() }
  ) async throws {
    while true {
      try Task.checkCancellation()
      // Read before deciding: a frame that lands after this snapshot ends the wait below.
      let (snapshot, seen) = frames.snapshotAndCount()
      let now = clock()
      if decide(frames: snapshot, releasedAt: release, now: now) == .finish { return }
      let timeout = nanosecondsUntilNextDeadline(releasedAt: release, now: now)
      let elapsed = Int64(((now - release) * 1e9).rounded(.down))
      if elapsed < standardTailNanoseconds {
        // Before the floor no frame can end the tail, so only the clock is waited for.
        try await Task.sleep(nanoseconds: timeout)
      } else {
        await frames.waitForAppend(after: seen, timeoutNanoseconds: timeout)
      }
    }
  }
}

/// Frame levels of the recording in progress: appended on the audio queue, read by the controller.
final class DictationReleaseTailFrames: @unchecked Sendable {
  /// One `waitForAppend` call, from its start to its return.
  private enum Wait {
    /// Started, not yet suspended.
    case starting
    case suspended(CheckedContinuation<Void, Never>)
    /// Timed out or cancelled before it suspended, so it must not suspend at all.
    case ended
  }

  private let lock = NSLock()
  private var frames: [DictationReleaseTail.Frame] = []
  /// 30 s of frames; the floor only needs the recent past.
  private let capacity = 1_500
  /// Frames appended since the last reset, including any the capacity has dropped.
  private var appended = 0
  private var waits: [UUID: Wait] = [:]

  func reset() {
    wake {
      frames.removeAll(keepingCapacity: true)
      appended = 0
    }
  }

  func append(_ frame: DictationReleaseTail.Frame) {
    wake {
      frames.append(frame)
      appended += 1
      if frames.count > capacity { frames.removeFirst(frames.count - capacity) }
    }
  }

  /// The frames and how many have been appended so far, read together.
  func snapshotAndCount() -> (frames: [DictationReleaseTail.Frame], appended: Int) {
    lock.withLock { (frames, appended) }
  }

  /// Returns when a frame has been appended after the `seen`th, when `timeoutNanoseconds`
  /// have passed, or when the task is cancelled, whichever comes first.
  func waitForAppend(after seen: Int, timeoutNanoseconds: UInt64) async {
    let id = UUID()
    lock.withLock { waits[id] = .starting }
    defer { lock.withLock { waits[id] = nil } }
    let timeout = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
      self?.endWait(id)
    }
    defer { timeout.cancel() }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let resumeNow = lock.withLock { () -> Bool in
          if case .ended = waits[id] { return true }
          if appended != seen { return true }
          waits[id] = .suspended(continuation)
          return false
        }
        if resumeNow { continuation.resume() }
      }
    } onCancel: {
      endWait(id)
    }
  }

  /// Ends one wait: resumes it if it is suspended, or stops it from suspending.
  private func endWait(_ id: UUID) {
    let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      switch waits[id] {
      case .suspended(let continuation):
        waits[id] = .ended
        return continuation
      case .starting:
        waits[id] = .ended
        return nil
      case .ended, nil:
        return nil
      }
    }
    waiter?.resume()
  }

  /// Applies `change` to the frames, then resumes every suspended wait.
  private func wake(after change: () -> Void) {
    let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      change()
      var resumed: [CheckedContinuation<Void, Never>] = []
      for (id, wait) in waits {
        guard case .suspended(let continuation) = wait else { continue }
        waits[id] = .ended
        resumed.append(continuation)
      }
      return resumed
    }
    waiting.forEach { $0.resume() }
  }
}
