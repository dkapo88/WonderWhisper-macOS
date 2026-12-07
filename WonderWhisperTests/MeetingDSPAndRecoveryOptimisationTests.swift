import Foundation
import Testing
@testable import WonderWhisper

@Suite(.serialized)
struct MeetingDSPAndRecoveryOptimisationTests {
  @Test func vectorPCM16MatchesExactBoundaryAndNonFiniteSemantics() {
    let inputs: [Float] = [-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity, -.infinity]
    let mono = MeetingTranscriptionService.pcm16Data(samples: inputs)
    #expect(mono.count == inputs.count * 2)

    func int16At(_ data: Data, _ idx: Int) -> Int16 {
      let lo = UInt16(data[idx * 2])
      let hi = UInt16(data[idx * 2 + 1]) << 8
      return Int16(bitPattern: lo | hi)
    }

    #expect(int16At(mono, 0) == Int16.min)
    #expect(int16At(mono, 1) == Int16.min)
    #expect(int16At(mono, 2) == -16_384)
    #expect(int16At(mono, 3) == 0)
    #expect(int16At(mono, 4) == 16_384)
    #expect(int16At(mono, 5) == Int16.max)
    #expect(int16At(mono, 6) == Int16.max)
    #expect(int16At(mono, 7) == 0)
    #expect(int16At(mono, 8) == 0)
    #expect(int16At(mono, 9) == 0)

    let frame = MeetingStereoFrame(startTime: 0, microphone: inputs, system: inputs.reversed())
    let stereo = frame.interleavedPCM16
    #expect(stereo.count == inputs.count * 4)
    #expect(int16At(stereo, 0) == Int16.min)
    #expect(int16At(stereo, 1) == 0)
    #expect(int16At(stereo, 4) == -16_384)
    #expect(int16At(stereo, 10) == Int16.max)
  }
}
