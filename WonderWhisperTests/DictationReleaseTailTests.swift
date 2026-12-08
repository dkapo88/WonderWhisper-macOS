import AVFoundation
import Darwin
import Foundation
import Testing
@testable import WonderWhisper

/// The adaptive release tail, driven by made-up 20 ms frame levels (no microphone).
/// Release is at t = 10 s; "speech" is -20 dBFS, the room -70 dBFS.
struct DictationReleaseTailTests {
  private typealias Tail = DictationReleaseTail
  private let release: TimeInterval = 10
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
    var now = release
    while true {
      let delivered = all.filter { $0.start + Tail.frameSeconds + latency <= now }
      if Tail.decide(frames: delivered, releasedAt: release, now: now) == .finish { return now - release }
      now += 0.01
    }
  }

  @Test func alreadyQuietBeforeReleaseFinishesAfterFortyMilliseconds() {
    // 1 s of speech, then 200 ms of room before release, room after.
    let all = frames(repeated(speech, 50) + repeated(room, 10) + repeated(room, 40), secondsBeforeRelease: 1.2)
    // 40 ms tail + the frame's delivery delay.
    #expect(abs(finishTime(all) - 0.06) < 0.011)
  }

  @Test func sixtyMillisecondsOfQuietShortensTheTailTo140() {
    // Quiet 60 ms before + 140 ms after = the same 200 ms of quiet the fixed tail ends on.
    let all = frames(repeated(speech, 50) + repeated(room, 3) + repeated(room, 40), secondsBeforeRelease: 1.06)
    #expect(abs(finishTime(all) - 0.16) < 0.011)
  }

  @Test func lessThanSixtyMillisecondsOfQuietKeepsTheFixedTail() {
    // 40 ms of quiet is a syllable gap, not the end of speech.
    let all = frames(repeated(speech, 50) + repeated(room, 2) + repeated(room, 40), secondsBeforeRelease: 1.04)
    #expect(abs(finishTime(all) - 0.2) < 0.011)
  }

  @Test func aWordAfterReleaseCancelsTheEarlyFinish() {
    // Quiet before release, then a short word 20-100 ms after it, inside the 40 ms shortened
    // window: the tail must not stop early.
    let after = repeated(room, 1) + repeated(speech, 4) + repeated(room, 40)
    let all = frames(repeated(speech, 50) + repeated(room, 10) + after, secondsBeforeRelease: 1.2)
    #expect(finishTime(all) >= 0.199)
  }

  @Test func aSoftTrailingSoundIsNeverTreatedAsQuiet() {
    // A soft "s" at -62 dBFS straddling release: louder than the room by 8 dB, so not quiet.
    let tail = repeated(-62, 15) + repeated(room, 40)
    let all = frames(repeated(speech, 50) + repeated(room, 5) + tail, secondsBeforeRelease: 1.2)
    #expect(finishTime(all) >= 0.199)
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

  @Test func aStreamThatSkippedAudioNeverFinishesEarly() {
    var all = frames(repeated(speech, 50) + repeated(room, 10) + repeated(room, 40), secondsBeforeRelease: 1.2)
    all.remove(atOffsets: IndexSet(integersIn: 52..<57))
    #expect(abs(finishTime(all) - 0.2) < 0.011)
  }

  @Test func evenOneSkippedFrameBreaksTheQuietRun() {
    // Quiet at -100, -80 and -20 ms with 40 ms missing between them: only 160 ms of quiet is
    // proven, so no early finish.
    var all = frames(repeated(speech, 50) + repeated(room, 10) + repeated(room, 40), secondsBeforeRelease: 1.2)
    all.remove(atOffsets: IndexSet(integersIn: 57..<59))
    #expect(finishTime(all) >= 0.199)
  }

  @Test func noFramesMeansTheFixedTailAndAStalledStreamCannotHang() {
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.19) == .keepRecording)
    #expect(Tail.decide(frames: [], releasedAt: release, now: release + 0.2) == .finish)
    // Speech that stops arriving mid-extension still ends at the cap.
    let stalled = frames(repeated(room, 20) + repeated(speech, 30), secondsBeforeRelease: 0.4)
    #expect(Tail.decide(frames: stalled, releasedAt: release, now: release + 0.59) == .keepRecording)
    #expect(Tail.decide(frames: stalled, releasedAt: release, now: release + 0.6) == .finish)
  }

  @Test func anEarlyFinishAlwaysFollowsTwoHundredMillisecondsOfQuiet() {
    // Seeded random speech/quiet patterns: whenever the tail stops before 200 ms, the delivered
    // audio ends with at least 200 ms of frames classified quiet.
    var state: UInt64 = 42
    func next() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state >> 33
    }
    let levels: [Float] = [speech, -35, -55, -62, room, room, room]
    var earlyFinishes = 0
    for _ in 0..<300 {
      var pattern: [Float] = repeated(speech, 20)
      while pattern.count < 120 {
        pattern += repeated(levels[Int(next() % UInt64(levels.count))], 1 + Int(next() % 8))
      }
      let all = frames(pattern, secondsBeforeRelease: 1.4)
      var now = release
      // Strictly before the standard 200 ms finish (10 ms clock steps carry rounding).
      while now < release + 0.195 {
        let delivered = all.filter { $0.start + Tail.frameSeconds + 0.02 <= now }
        if Tail.decide(frames: delivered, releasedAt: release, now: now) == .finish {
          earlyFinishes += 1
          let classifier = try? #require(Tail.Classifier(delivered))
          let end = (delivered.last?.start ?? 0) + Tail.frameSeconds
          let lastQuietSpan = delivered.filter { $0.start >= end - 0.2 - 0.0001 }
          #expect(lastQuietSpan.count >= 10)
          #expect(lastQuietSpan.allSatisfy { classifier?.isQuiet($0) == true })
          break
        }
        now += 0.01
      }
    }
    #expect(earlyFinishes > 0)
  }

  @Test func captureHostTimeSharesTheDictationClock() {
    // Frames are stamped with the tap's host time and compared with `DictationClock` uptime.
    let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
    #expect(abs(hostNow - DictationClock.now()) < 0.05)
  }
}
