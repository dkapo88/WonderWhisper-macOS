import Foundation
import Testing
@testable import WonderWhisper

/// The release tail's wait is woken by what can end it (the 200 ms floor, the 600 ms cap, a new
/// frame) instead of polling, and it still never ends before the floor.
/// "Speech" is -20 dBFS, the room -70 dBFS, frames are 20 ms.
struct DictationReleaseTailWaitTests {
  private typealias Tail = DictationReleaseTail
  private static let speech: Float = -20
  private static let room: Float = -70

  /// `count` frames at `level`, the first starting at `start`.
  private static func frames(_ level: Float, _ count: Int, from start: TimeInterval) -> [Tail.Frame] {
    (0..<count).map { Tail.Frame(start: start + Double($0) * Tail.frameSeconds, levelDBFS: level) }
  }

  private static func store(_ frames: [Tail.Frame]) -> DictationReleaseTailFrames {
    let store = DictationReleaseTailFrames()
    frames.forEach(store.append)
    return store
  }

  @Test func theNextDeadlineIsTheFloorThenTheCap() {
    #expect(Tail.nanosecondsUntilNextDeadline(releasedAt: 10, now: 10) == 200_000_000)
    #expect(Tail.nanosecondsUntilNextDeadline(releasedAt: 10, now: 10.125) == 75_000_000)
    #expect(Tail.nanosecondsUntilNextDeadline(releasedAt: 10, now: 10.25) == 350_000_000)
    // Never zero, so a wait always makes progress.
    #expect(Tail.nanosecondsUntilNextDeadline(releasedAt: 10, now: 10.75) == 1)
  }

  /// A quiet room: nothing extends the tail, so it ends at the floor. Not before it (the
  /// invariant), and not a polling interval after it.
  @Test func aQuietTailEndsAtTheTwoHundredMillisecondFloor() async throws {
    let release = DictationClock.now()
    let store = Self.store(Self.frames(Self.room, 50, from: release - 1.0))
    try await Tail.waitUntilFinished(frames: store, releasedAt: release)
    let elapsed = DictationClock.now() - release
    #expect(elapsed >= Tail.standardTail)
    #expect(elapsed < 0.45, "the tail took \(elapsed)s")
  }

  /// Frames that arrive before the floor never end the tail early, however quiet they are.
  @Test func framesBeforeTheFloorNeverEndTheTailEarly() async throws {
    let release = DictationClock.now()
    let store = Self.store(Self.frames(Self.room, 50, from: release - 1.0))
    let feeder = Task {
      for index in 0..<8 {
        try? await Task.sleep(nanoseconds: 10_000_000)
        store.append(Tail.Frame(start: release + Double(index) * Tail.frameSeconds, levelDBFS: Self.room))
      }
    }
    try await Tail.waitUntilFinished(frames: store, releasedAt: release)
    #expect(DictationClock.now() - release >= Tail.standardTail)
    await feeder.value
  }

  /// Still talking at the 200 ms mark, so the tail extends. It then ends when the frame that
  /// completes 160 ms of quiet arrives: the wait is woken by that frame, long before the cap.
  @Test func anExtendedTailEndsWhenTheQuietFramesArrive() async throws {
    let release = DictationClock.now()
    // A second of room, then speech from 1 s before release to 200 ms after it.
    let store = Self.store(
      Self.frames(Self.room, 50, from: release - 2.0) + Self.frames(Self.speech, 60, from: release - 1.0)
    )
    let quietArrivedAt = Task { () -> TimeInterval in
      try? await Task.sleep(nanoseconds: 300_000_000)
      // Eight quiet frames (160 ms of audio) right after the speech, delivered together.
      Self.frames(Self.room, 8, from: release + 0.2).forEach(store.append)
      return DictationClock.now()
    }
    try await Tail.waitUntilFinished(frames: store, releasedAt: release)
    let finished = DictationClock.now()
    let arrived = await quietArrivedAt.value

    #expect(finished - release >= 0.3 - 0.005)
    // Woken by the frames, not by the 600 ms cap.
    #expect(finished - release < 0.55, "the tail took \(finished - release)s")
    #expect(finished - arrived < 0.15, "the wake took \(finished - arrived)s")
  }

  /// Talking straight through: no frame ends the tail, the 600 ms cap does.
  @Test func talkingThroughEndsAtTheCap() async throws {
    let release = DictationClock.now()
    let store = Self.store(
      Self.frames(Self.room, 50, from: release - 2.0) + Self.frames(Self.speech, 60, from: release - 1.0)
    )
    let feeder = Task {
      for index in 0..<40 {
        try? await Task.sleep(nanoseconds: 20_000_000)
        store.append(
          Tail.Frame(start: release + 0.2 + Double(index) * Tail.frameSeconds, levelDBFS: Self.speech)
        )
      }
    }
    try await Tail.waitUntilFinished(frames: store, releasedAt: release)
    let elapsed = DictationClock.now() - release
    feeder.cancel()
    #expect(elapsed >= 0.6)
    #expect(elapsed < 0.9, "the tail took \(elapsed)s")
  }

  /// Escape during the tail cancels the wait at once, before or after the floor.
  @Test(arguments: [0.05, 0.3])
  func cancellingEndsTheWaitAtOnce(_ cancelAfter: TimeInterval) async {
    let release = DictationClock.now()
    let store = Self.store(
      Self.frames(Self.room, 50, from: release - 2.0) + Self.frames(Self.speech, 60, from: release - 1.0)
    )
    let tail = Task { try await Tail.waitUntilFinished(frames: store, releasedAt: release) }
    try? await Task.sleep(nanoseconds: UInt64(cancelAfter * 1_000_000_000))
    let cancelledAt = DictationClock.now()
    tail.cancel()
    let result = await tail.result
    let took = DictationClock.now() - cancelledAt
    // It ended because it was cancelled (a tail that ran out returns normally), and promptly:
    // left alone, this one runs to the 600 ms cap.
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(took < 0.25, "the cancel took \(took)s")
  }

  /// The frame store's wait: an append, a timeout and a cancel each end it, and an append that
  /// landed before the wait began is never missed.
  @Test func waitingForAFrameEndsOnAppendTimeoutOrCancel() async {
    let store = DictationReleaseTailFrames()
    store.append(Tail.Frame(start: 0, levelDBFS: Self.room))
    #expect(store.snapshotAndCount().appended == 1)

    // Already appended since `seen`: returns without waiting.
    var started = DictationClock.now()
    await store.waitForAppend(after: 0, timeoutNanoseconds: 5_000_000_000)
    #expect(DictationClock.now() - started < 1)

    // Nothing arrives: the timeout ends it.
    started = DictationClock.now()
    await store.waitForAppend(after: 1, timeoutNanoseconds: 50_000_000)
    let waited = DictationClock.now() - started
    #expect(waited >= 0.045 && waited < 1)

    // A frame arrives: woken well before the timeout.
    started = DictationClock.now()
    let appender = Task {
      try? await Task.sleep(nanoseconds: 30_000_000)
      store.append(Tail.Frame(start: 0.02, levelDBFS: Self.room))
    }
    await store.waitForAppend(after: 1, timeoutNanoseconds: 5_000_000_000)
    #expect(DictationClock.now() - started < 1)
    await appender.value
    #expect(store.snapshotAndCount().frames.count == 2)

    // Cancelled: returns at once.
    started = DictationClock.now()
    let waiter = Task { await store.waitForAppend(after: 2, timeoutNanoseconds: 5_000_000_000) }
    try? await Task.sleep(nanoseconds: 20_000_000)
    waiter.cancel()
    await waiter.value
    #expect(DictationClock.now() - started < 1)
  }
}
