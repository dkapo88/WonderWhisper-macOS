import AVFoundation
import Foundation
import Testing
@testable import WonderWhisper

/// The vectorised meter, first-audio and release-tail levels match the scalar maths they
/// replaced, the mono fast path hands the tap's buffer on unchanged, and the silence gate's
/// loud-clip shortcut never changes a verdict.
struct AudioLevelVectorParityTests {
  private static func randomSamples(_ count: Int, scale: Float = 1) -> [Float] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in Float.random(in: -scale...scale, using: &generator) }
  }

  private static func scalarRMSAndPeak(_ samples: ArraySlice<Float>) -> (rms: Float, peak: Float) {
    var sumSquares: Float = 0
    var peak: Float = 0
    for sample in samples {
      let value = abs(sample)
      sumSquares += value * value
      peak = max(peak, value)
    }
    return (sqrtf(sumSquares / Float(samples.count)), peak)
  }

  private static func close(_ lhs: Float, _ rhs: Float, relative: Float = 1e-4) -> Bool {
    abs(lhs - rhs) <= relative * max(abs(lhs), abs(rhs), 1e-12)
  }

  private static func monoBuffer(_ samples: [Float], rate: Double = 48_000) -> AVAudioPCMBuffer? {
    guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
          let channel = buffer.floatChannelData?[0] else { return nil }
    for (index, sample) in samples.enumerated() { channel[index] = sample }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    return buffer
  }

  @Test(arguments: [1, 7, 320, 960, 4_800])
  func rmsAndPeakMatchTheScalarLoop(count: Int) {
    let samples = Self.randomSamples(count, scale: 0.7)
    let vector = samples.withUnsafeBufferPointer { AudioRecorder.rmsAndPeak($0.baseAddress!, count: count) }
    let scalar = Self.scalarRMSAndPeak(samples[...])
    #expect(Self.close(vector.rms, scalar.rms))
    #expect(vector.peak == scalar.peak)
  }

  @Test func meterLevelsMatchTheScalarSlices() throws {
    let samples = Self.randomSamples(4_800, scale: 0.4)
    let buffer = try #require(Self.monoBuffer(samples))
    let slices = 3
    let levels = AudioRecorder.meterLevels(of: buffer, slices: slices)
    let sliceLength = samples.count / slices
    let expected = stride(from: 0, to: samples.count, by: sliceLength).prefix(slices).map { start in
      let (rms, peak) = Self.scalarRMSAndPeak(samples[start..<min(samples.count, start + sliceLength)])
      let headroom = AudioRecorder.dictationHeadroom
      return MeetingAudioMeter.level(rms: rms / headroom, peak: peak / headroom)
    }
    #expect(levels.count == expected.count)
    for (level, reference) in zip(levels, expected) { #expect(abs(level - reference) < 1e-4) }
  }

  @Test(arguments: [0.0, 1e-3, 0.25])
  func firstAudioRMSMatchesTheScalarSum(scale: Double) {
    let samples = Self.randomSamples(320, scale: Float(scale))
    let vector = samples.withUnsafeBufferPointer { DictationFirstAudioGate.rmsDBFS($0) }
    let meanSquare = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
    let scalar: Float = meanSquare > 0 ? max(-160, 10 * log10(meanSquare)) : -160
    #expect(abs(vector - scalar) < 1e-3)
    #expect([Float]().withUnsafeBufferPointer { DictationFirstAudioGate.rmsDBFS($0) } == -160)
  }

  @Test func monoFloatInputIsPassedOnWithoutACopy() throws {
    let input = DictationMonoInput()
    let silent = try #require(Self.monoBuffer([Float](repeating: 0, count: 960)))
    #expect(input.mono(silent) === silent)
    #expect(input.lockedChannel == nil)
    let loud = try #require(Self.monoBuffer(Self.randomSamples(960, scale: 0.3)))
    #expect(input.mono(loud) === loud)
    #expect(input.lockedChannel == 0)
  }

  /// The verdict as the gate reached it before the shortcut: window levels measured here in
  /// plain scalar maths, then the noise floor and sustained run for every clip.
  private static func referenceIsSilent(_ samples: [Float]) -> Bool {
    let rate = DictationAudioFixtures.sampleRate
    let window = Int((DictationSilenceGate.windowSeconds * rate).rounded())
    let hop = Int((DictationSilenceGate.hopSeconds * rate).rounded())
    var levels: [Double] = []
    var start = 0
    while start < samples.count {
      let end = min(start + window, samples.count)
      if end - start < hop && start > 0 { break }
      let slice = samples[start..<end].map(Double.init)
      let mean = slice.reduce(0, +) / Double(slice.count)
      let variance = slice.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(slice.count)
      let floor = DictationSilenceGate.floorDBFS
      levels.append(variance > 0 ? max(floor, 10 * log10(variance)) : floor)
      if end == samples.count { break }
      start += hop
    }
    guard !levels.isEmpty, samples.contains(where: { $0 != 0 }) else { return true }
    let loudest = levels.max() ?? DictationSilenceGate.floorDBFS
    let sustained = DictationSilenceGate.noiseFloor(levels).map {
      DictationSilenceGate.sustainedRun(
        levels,
        threshold: max(
          DictationSilenceGate.quietSpeechMinimumDBFS, $0 + DictationSilenceGate.quietSpeechAboveFloorDB
        )
      )
    } ?? 0
    return loudest < DictationSilenceGate.silenceThresholdDBFS
      && sustained < DictationSilenceGate.quietSpeechWindows
  }

  @Test(arguments: [-90.0, -70.0, -56.0, -50.5, -49.5, -30.0, -6.0])
  func silenceGateVerdictsAreUnchangedAroundTheThreshold(toneDBFS: Double) {
    var clip = DictationAudioFixtures.sine(seconds: 2, rmsDBFS: -72, frequency: 97)
    let tone = DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: toneDBFS, frequency: 220)
    for (index, sample) in tone.enumerated() { clip[8_000 + index] += sample }
    let analysis = DictationSilenceGate.analyze(
      samples: clip, sampleRate: DictationAudioFixtures.sampleRate
    )
    #expect(analysis.isSilent == Self.referenceIsSilent(clip))
    if analysis.loudestWindowDBFS >= DictationSilenceGate.silenceThresholdDBFS {
      // Loud clips skip the quiet-speech measures.
      #expect(analysis.noiseFloorDBFS == nil && analysis.sustainedWindows == 0)
      #expect(!analysis.isSilent)
    } else {
      #expect(analysis.noiseFloorDBFS != nil)
    }
  }

  @Test func digitalSilenceAndEmptyClipsStaySilent() {
    let rate = DictationAudioFixtures.sampleRate
    let zeros = DictationSilenceGate.analyze(samples: DictationAudioFixtures.silence(seconds: 1), sampleRate: rate)
    #expect(zeros.isSilent && zeros.isDigitalSilence)
    #expect(zeros.noiseFloorDBFS == nil && zeros.sustainedWindows == 0)
    #expect(DictationSilenceGate.analyze(samples: [], sampleRate: rate).isSilent)
  }
}
