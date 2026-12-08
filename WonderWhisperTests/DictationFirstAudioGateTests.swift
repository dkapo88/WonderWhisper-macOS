import Foundation
import Testing
@testable import WonderWhisper

/// When the start chime may play, from made-up per-buffer levels (no microphone).
struct DictationFirstAudioGateTests {
  /// Feeds (seconds, dBFS or nil for a timer tick) and returns when the gate opened, if it did.
  private func openedAt(_ waitsForSignal: Bool, _ steps: [(TimeInterval, Float?)]) -> (TimeInterval?, Int) {
    var gate = DictationFirstAudioGate(waitsForSignal: waitsForSignal)
    var openings = 0
    var openedAt: TimeInterval?
    for (seconds, level) in steps where gate.observe(rmsDBFS: level, secondsSinceStart: seconds) {
      openings += 1
      openedAt = openedAt ?? seconds
    }
    return (openedAt, openings)
  }

  @Test func aWiredMicOpensOnItsFirstBufferEvenWhenSilent() {
    let result = openedAt(false, [(0.02, -90), (0.04, -40), (0.06, -40)])
    #expect(result.0 == 0.02)
    #expect(result.1 == 1)
  }

  @Test func aHeadsetWaitsOutItsProfileSwitchSilence() {
    // Near-digital silence while the headset switches to call mode, then room noise at 1.6 s.
    let result = openedAt(true, [(0.5, -86), (1.0, -88), (1.5, -86), (1.6, -50), (1.7, -45)])
    #expect(result.0 == 1.6)
    #expect(result.1 == 1)
  }

  @Test func theFloorItselfCounts() {
    #expect(openedAt(true, [(0.3, -70.5), (0.4, -70)]).0 == 0.4)
  }

  @Test func aDeadQuietRoomStillGetsTheChimeAtTheCap() {
    let result = openedAt(true, [(0.5, -90), (1.5, -90), (2.4, -90), (2.5, nil), (2.6, -90)])
    #expect(result.0 == 2.5)
    #expect(result.1 == 1)
  }

  @Test func aMicThatDeliversNothingOpensAtTheCapTick() {
    #expect(openedAt(false, [(2.5, nil)]).0 == 2.5)
    #expect(openedAt(true, [(1.0, nil)]).0 == nil)
  }

  @Test func rmsLevelsAreInDBFS() {
    let fullScaleSquare = [Float](repeating: 1, count: 160)
    let tenth = [Float](repeating: 0.1, count: 160)
    let silence = [Float](repeating: 0, count: 160)
    fullScaleSquare.withUnsafeBufferPointer { #expect(abs(DictationFirstAudioGate.rmsDBFS($0)) < 0.001) }
    tenth.withUnsafeBufferPointer { #expect(abs(DictationFirstAudioGate.rmsDBFS($0) + 20) < 0.001) }
    silence.withUnsafeBufferPointer { #expect(DictationFirstAudioGate.rmsDBFS($0) == -160) }
  }
}
