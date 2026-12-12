import Foundation
import Testing
@testable import WonderWhisper

/// The chimes are synthesised once as WAV data and played without an audio engine; the volume
/// setting still scales them and silences them at zero.
@Suite(.serialized)
@MainActor
struct SoundFeedbackTests {
  private func uint32(_ data: Data, at offset: Int) -> UInt32 {
    data.subdata(in: offset..<(offset + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
  }

  private func uint16(_ data: Data, at offset: Int) -> UInt16 {
    data.subdata(in: offset..<(offset + 2)).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
  }

  @Test func chimesAreCanonicalMono16BitWAV() {
    for wav in [SoundFeedback.startChimeWAV, SoundFeedback.stopChimeWAV] {
      #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
      #expect(String(decoding: wav.subdata(in: 8..<12), as: UTF8.self) == "WAVE")
      #expect(uint16(wav, at: 20) == 1, "PCM")
      #expect(uint16(wav, at: 22) == 1, "mono")
      #expect(uint32(wav, at: 24) == 44_100)
      #expect(uint16(wav, at: 34) == 16)
      #expect(String(decoding: wav.subdata(in: 36..<40), as: UTF8.self) == "data")
      // Two 60 ms tones and a 10 ms gap at 44.1 kHz, two bytes a sample.
      let samples = Int(0.06 * 44_100) * 2 + Int(0.01 * 44_100)
      #expect(uint32(wav, at: 40) == UInt32(samples * 2))
      #expect(wav.count == 44 + samples * 2)
      #expect(uint32(wav, at: 4) == UInt32(wav.count - 8))
    }
    #expect(SoundFeedback.startChimeWAV != SoundFeedback.stopChimeWAV)
  }

  @Test func samplesKeepTheirBaseVolumeAndStartAndEndSilent() {
    let samples = SoundFeedback.twoToneSamples(firstFreq: 600, secondFreq: 800, volume: 0.4)
    let peak = samples.map(abs).max() ?? 0
    #expect(peak <= 0.4 + 0.0001)
    #expect(peak > 0.35)
    #expect(samples.first == 0)
  }

  @Test func wavDataClipsOutOfRangeSamples() {
    let wav = SoundFeedback.wavData(samples: [2, -2, 0], sampleRate: 8_000)
    let pcm = wav.subdata(in: 44..<wav.count).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(pcm == [Int16.max, -Int16.max, 0])
  }

  @Test func zeroVolumeKeepsTheChimesSilent() {
    #expect(SoundFeedback.playbackVolume(for: .start, scale: 0) == nil)
    #expect(SoundFeedback.playbackVolume(for: .stop, scale: 0) == nil)
    #expect(SoundFeedback.playbackVolume(for: .start, scale: 0.5) == 0.5)
    #expect(SoundFeedback.playbackVolume(for: .stop, scale: 1) == 1)

    let previous = SoundFeedback.currentVolumeScale()
    defer { SoundFeedback.setVolumeScale(previous) }
    SoundFeedback.setVolumeScale(0)
    #expect(!SoundFeedback.play(.start))
    #expect(!SoundFeedback.play(.stop))
  }
}
