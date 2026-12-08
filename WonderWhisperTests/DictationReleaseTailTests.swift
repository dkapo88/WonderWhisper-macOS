import AVFoundation
import Darwin
import Foundation
import Testing
@testable import WonderWhisper

/// The adaptive release tail, driven by made-up 20 ms frame levels (no microphone).
/// Release is at t = 0; "speech" is -20 dBFS, the room -70 dBFS.
struct DictationReleaseTailTests {
  private typealias Tail = DictationReleaseTail
  private let release: TimeInterval = 0
  private let speech: Float = -20
  private let room: Float = -70

  /// Frames from `levels`, the first starting `secondsBeforeRelease` before release.
  private func frames(_ levels: [Float], secondsBeforeRelease: TimeInterval) -> [Tail.Frame] {
    levels.enumerated().map { index, level in
      Tail.Frame(start: release - secondsBeforeRelease + Double(index) * Tail.frameSeconds, levelDBFS: level)
    }
  }

  private func repeated(_ level: Float, _ count: Int) -> [Float] { Array(repeating: level, count: count) }

  /// Steps the clock in 10 ms ticks, delivering each frame 20 ms after it ends (a tap late), and
  /// returns how long after release the tail finished.
  private func finishTime(_ all: [Tail.Frame], latency: TimeInterval = 0.02) -> TimeInterval {
    for tick in 0... {
      let now = release + Double(tick) / 100
      let delivered = all.filter { $0.start + Tail.frameSeconds + latency <= now }
      if Tail.decide(frames: delivered, releasedAt: release, now: now) == .finish { return now - release }
    }
    return .infinity
  }

  @Test func aWordAfterAPauseIsKept() {
    // 240 ms of quiet before release, then a word starting 100 ms after it: the tail never
    // ends before the fixed 200 ms, so the start of the word is recorded.
    let after = repeated(room, 5) + repeated(speech, 4) + repeated(room, 40)
    let all = frames(repeated(speech, 50) + repeated(room, 12) + after, secondsBeforeRelease: 1.24)
    #expect(finishTime(all) >= 0.2)
  }

  @Test func stillTalkingAtTwoHundredMillisecondsExtendsUntilQuiet() {
    // Speech runs to 350 ms after release, then the room: stop after 8 quiet frames.
    let all = frames(repeated(room, 20) + repeated(speech, 50) + repeated(speech, 17) + repeated(room, 40),
                     secondsBeforeRelease: 1.4)
    let finished = finishTime(all)
    // 340 ms of speech + 160 ms of quiet + delivery.
    #expect(finished > 0.48 && finished < 0.54)
  }

  @Test func talkingStraightThroughStopsAtSixHundredMilliseconds() {
    let all = frames(repeated(room, 20) + repeated(speech, 120), secondsBeforeRelease: 1.4)
    #expect(abs(finishTime(all) - 0.6) < 0.011)
  }

  @Test func shortGapsBetweenSyllablesStillCountAsTalking() {
    // Speech with a 40 ms gap every 100 ms, past the 200 ms mark.
    let syllables = (0..<10).flatMap { _ in repeated(speech, 5) + repeated(room, 2) }
    let all = frames(repeated(room, 20) + syllables + repeated(room, 40), secondsBeforeRelease: 0.8)
    #expect(finishTime(all) > 0.2)
  }

  @Test func withoutSpeechTheTailIsFixed() {
    let all = frames(repeated(room, 100), secondsBeforeRelease: 1.0)
    #expect(abs(finishTime(all) - 0.2) < 0.011)
  }

  @Test func aGapInTheQuietRunDoesNotEndTheExtension() {
    // Speech past the 200 ms mark, then 4 quiet frames, 80 ms of undelivered audio and more
    // quiet: the missing audio cannot prove quiet, so 8 quiet frames are counted after the gap.
    var all = frames(repeated(room, 20) + repeated(speech, 50) + repeated(speech, 12) + repeated(room, 40),
                     secondsBeforeRelease: 1.4)
    all.removeSubrange(86..<90)
    #expect(abs(finishTime(all) - 0.58) < 0.011)
  }

  @Test func irregularTimestampsNeverProveQuiet() {
    // Speech past the mark, then 8 quiet frames with one timestamp (20 ms of audio, not 160 ms),
    // or running backwards: quiet is not proven, so the tail runs to the cap.
    let speaking = frames(repeated(room, 20) + repeated(speech, 50) + repeated(speech, 12), secondsBeforeRelease: 1.4)
    let same = speaking + Array(repeating: Tail.Frame(start: 0.24, levelDBFS: room), count: 8)
    #expect(finishTime(same) == 0.6)
    let backwards = speaking + (0..<8).map { Tail.Frame(start: 0.40 - Double($0) * Tail.frameSeconds, levelDBFS: room) }
    #expect(finishTime(backwards) == 0.6)
  }

  @Test func theTailNeverEndsBeforeExactlyTwoHundredMilliseconds() {
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.199_999_5) == .keepRecording)
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.2) == .finish)
    #expect(Tail.decide(frames: [], releasedAt: 1_000, now: 1_000.199_999_5) == .keepRecording)
  }

  @Test func noFramesMeansTheFixedTailAndAStalledStreamCannotHang() {
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.19) == .keepRecording)
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.2) == .finish)
    // Speech that stops arriving mid-extension still ends at the cap.
    let stalled = frames(repeated(room, 20) + repeated(speech, 30), secondsBeforeRelease: 0.4)
    #expect(Tail.decide(frames: stalled, releasedAt: release, now: release + 0.59) == .keepRecording)
    #expect(Tail.decide(frames: stalled, releasedAt: release, now: release + 0.6) == .finish)
  }

  @Test func theTailNeverEndsBeforeTwoHundredMilliseconds() {
    // Seeded random speech/quiet patterns around release: adaptive logic only ever extends.
    var state: UInt64 = 42
    func next() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state >> 33
    }
    let levels: [Float] = [speech, -35, -55, -62, room, room, room]
    for _ in 0..<300 {
      var pattern: [Float] = repeated(speech, 20)
      while pattern.count < 120 {
        pattern += repeated(levels[Int(next() % UInt64(levels.count))], 1 + Int(next() % 8))
      }
      let finished = finishTime(frames(pattern, secondsBeforeRelease: 1.4))
      #expect(finished >= 0.2 && finished <= 0.6)
    }
  }

  @Test func captureHostTimeSharesTheDictationClock() {
    // Frames are stamped with the tap's host time and compared with `DictationClock` uptime.
    let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
    #expect(abs(hostNow - DictationClock.now()) < 0.05)
  }
}
