import AVFoundation
import Foundation
import Testing
@testable import WonderWhisper

struct DictationSilenceGateTests {
  private let rate = DictationAudioFixtures.sampleRate

  @Test func emptyAndDigitalSilenceAreSilent() {
    #expect(DictationSilenceGate.analyze(samples: [], sampleRate: rate).isSilent)
    let zeros = DictationSilenceGate.analyze(samples: DictationAudioFixtures.silence(seconds: 2), sampleRate: rate)
    #expect(zeros.isSilent)
    #expect(zeros.loudestWindowDBFS == DictationSilenceGate.floorDBFS)
  }

  @Test func aConstantOffsetIsRemovedBeforeMeasuring() {
    let dc = [Float](repeating: 0.4, count: 32_000)
    #expect(DictationSilenceGate.analyze(samples: dc, sampleRate: rate).isSilent)
    // A quiet tone riding on a large offset is measured at the tone's level.
    let tone = DictationAudioFixtures.sine(seconds: 1, rmsDBFS: -40, offset: 0.3)
    let analysis = DictationSilenceGate.analyze(samples: tone, sampleRate: rate)
    #expect(!analysis.isSilent)
    #expect(abs(analysis.loudestWindowDBFS - -40) < 0.5)
  }

  @Test func thresholdIsMinusFiftyDBFS() {
    let above = DictationSilenceGate.analyze(
      samples: DictationAudioFixtures.sine(seconds: 1, rmsDBFS: -49),
      sampleRate: rate
    )
    let below = DictationSilenceGate.analyze(
      samples: DictationAudioFixtures.sine(seconds: 1, rmsDBFS: -51),
      sampleRate: rate
    )
    #expect(!above.isSilent)
    #expect(below.isSilent)
  }

  @Test func quietRoomNoiseIsSilentButQuietSpeechLevelIsNot() {
    var generator = SeededNoise(seed: 7)
    // About -62 dBFS RMS of noise: a quiet room on a close microphone.
    let noise = (0..<48_000).map { _ in generator.next() * 0.0014 }
    #expect(DictationSilenceGate.analyze(samples: noise, sampleRate: rate).isSilent)
    // Whispered speech peaks well above -50 dBFS even when its average is low: one 300 ms
    // syllable at -42 dBFS in two seconds of that noise is enough.
    var clip = noise + noise.prefix(16_000)
    let syllable = DictationAudioFixtures.sine(seconds: 0.3, rmsDBFS: -42, frequency: 220)
    for (index, sample) in syllable.enumerated() { clip[20_000 + index] += sample }
    #expect(!DictationSilenceGate.analyze(samples: clip, sampleRate: rate).isSilent)
  }

  /// Seeded room noise at roughly `rmsDBFS`, with an optional quiet tone added from `toneStart`.
  private func room(
    seconds: Double, noiseDBFS: Double, toneDBFS: Double? = nil, toneSeconds: Double = 0, toneStart: Double = 0.5
  ) -> [Float] {
    var generator = SeededNoise(seed: 3)
    // Uniform noise in [-a, a] has RMS a / sqrt(3).
    let amplitude = Float(pow(10, noiseDBFS / 20) * 3.0.squareRoot())
    var clip = (0..<Int(seconds * rate)).map { _ in generator.next() * amplitude }
    if let toneDBFS {
      let tone = DictationAudioFixtures.sine(seconds: toneSeconds, rmsDBFS: toneDBFS, frequency: 220)
      let offset = Int(toneStart * rate)
      for (index, sample) in tone.enumerated() where offset + index < clip.count { clip[offset + index] += sample }
    }
    return clip
  }

  @Test func quietSpeechWellAboveAQuietRoomPasses() {
    // Soft speech at -56 dBFS for 400 ms over a -72 dBFS room: below -50, but clearly speech.
    let analysis = DictationSilenceGate.analyze(
      samples: room(seconds: 2, noiseDBFS: -72, toneDBFS: -56, toneSeconds: 0.4), sampleRate: rate
    )
    #expect(analysis.loudestWindowDBFS < DictationSilenceGate.silenceThresholdDBFS)
    #expect(abs((analysis.noiseFloorDBFS ?? 0) - -72) < 3)
    #expect(analysis.sustainedWindows >= DictationSilenceGate.quietSpeechWindows)
    #expect(!analysis.isSilent)
  }

  @Test func aShortQuietClickStaysSilent() {
    // 120 ms at -56 dBFS: too short to be a word.
    let analysis = DictationSilenceGate.analyze(
      samples: room(seconds: 2, noiseDBFS: -72, toneDBFS: -56, toneSeconds: 0.12), sampleRate: rate
    )
    #expect(analysis.sustainedWindows < DictationSilenceGate.quietSpeechWindows)
    #expect(analysis.isSilent)
  }

  @Test func soundBelowTheQuietSpeechMinimumStaysSilent() {
    // 20 dB over an almost silent room, but at -68 dBFS: below the -66 dBFS minimum.
    let analysis = DictationSilenceGate.analyze(
      samples: room(seconds: 2, noiseDBFS: -88, toneDBFS: -68, toneSeconds: 0.6), sampleRate: rate
    )
    #expect(analysis.isSilent)
  }

  @Test func soundLessThanTwelveDBOverTheRoomStaysSilent() {
    // -56 dBFS over a -64 dBFS room: only 8 dB of contrast.
    let analysis = DictationSilenceGate.analyze(
      samples: room(seconds: 2, noiseDBFS: -64, toneDBFS: -60, toneSeconds: 0.6), sampleRate: rate
    )
    #expect(analysis.isSilent)
  }

  @Test func runsBridgeOneQuietWindowButNotTwo() {
    let loud = -50.0, quiet = -90.0
    #expect(DictationSilenceGate.sustainedRun([loud, loud, quiet, loud], threshold: -60) == 3)
    #expect(DictationSilenceGate.sustainedRun([loud, loud, quiet, quiet, loud], threshold: -60) == 2)
    #expect(DictationSilenceGate.sustainedRun([quiet, quiet], threshold: -60) == 0)
  }

  @Test func onlyExactZerosAreDigitalSilence() {
    #expect(DictationSilenceGate.analyze(samples: DictationAudioFixtures.silence(seconds: 1), sampleRate: rate).isDigitalSilence)
    let faint = room(seconds: 1, noiseDBFS: -96)
    #expect(!DictationSilenceGate.analyze(samples: faint, sampleRate: rate).isDigitalSilence)
    #expect(DictationSilenceGate.analyze(samples: faint, sampleRate: rate).isSilent)
  }

  @Test func exactZerosMeansEveryChannelIsZero() throws {
    // Stereo: channel 1 exact zeros, channel 2 a constant offset (silent once DC is removed).
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
    buffer.frameLength = AVAudioFrameCount(rate)
    let channels = try #require(buffer.floatChannelData)
    for index in 0..<Int(rate) {
      channels[0][index] = 0
      channels[1][index] = 0.25
    }
    do {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }
    let analysis = try #require(DictationSilenceGate.analyze(fileURL: url))
    #expect(!analysis.isDigitalSilence)
  }

  @Test func windowsAreThirtyMillisecondsWithFifteenMillisecondHops() {
    // 1 s at 16 kHz: windows of 480 samples every 240 samples; the last starts at 15_600.
    let analysis = DictationSilenceGate.analyze(samples: DictationAudioFixtures.silence(seconds: 1), sampleRate: rate)
    #expect(analysis.windowCount == 66)
  }

  @Test func aShortBurstBetweenWindowStartsIsCaughtByTheOverlap() {
    // 20 ms burst starting mid-window: half of it sits in each of two windows without overlap,
    // and the overlapping window still contains most of it.
    var clip = DictationAudioFixtures.silence(seconds: 1)
    let burst = DictationAudioFixtures.sine(seconds: 0.02, rmsDBFS: -40)
    for (index, sample) in burst.enumerated() { clip[8_100 + index] = sample }
    let analysis = DictationSilenceGate.analyze(samples: clip, sampleRate: rate)
    #expect(!analysis.isSilent)
    #expect(analysis.loudestWindowDBFS > -44)
  }

  @Test func trailingPartialWindowIsCoveredByThePreviousWindow() {
    // 490 samples: one full window (0..<480), then a 10-sample tail that is shorter than a hop
    // and is measured inside the window starting at 240 (240..<490).
    var clip = [Float](repeating: 0, count: 490)
    let tail = DictationAudioFixtures.sine(seconds: 0.000_625, rmsDBFS: -10)
    for (index, sample) in tail.enumerated() { clip[480 + index] = sample }
    let analysis = DictationSilenceGate.analyze(samples: clip, sampleRate: rate)
    #expect(analysis.windowCount == 2)
    #expect(!analysis.isSilent)
  }

  @Test func clipShorterThanAHopIsMeasuredAsOneWindow() {
    let clip = DictationAudioFixtures.sine(seconds: 0.005, rmsDBFS: -30)
    let analysis = DictationSilenceGate.analyze(samples: clip, sampleRate: rate)
    #expect(analysis.windowCount == 1)
    #expect(!analysis.isSilent)
  }

  @Test func analysesTheSavedRecording() throws {
    let silent = try DictationAudioFixtures.writeWAV(
      DictationAudioFixtures.silence(seconds: 1),
      to: DictationAudioFixtures.temporaryURL()
    )
    let speech = try DictationAudioFixtures.writeWAV(
      DictationAudioFixtures.sine(seconds: 1, rmsDBFS: -30),
      to: DictationAudioFixtures.temporaryURL()
    )
    defer {
      try? FileManager.default.removeItem(at: silent)
      try? FileManager.default.removeItem(at: speech)
    }
    #expect(DictationSilenceGate.analyze(fileURL: silent)?.isSilent == true)
    #expect(DictationSilenceGate.analyze(fileURL: speech)?.isSilent == false)
    #expect(DictationSilenceGate.analyze(fileURL: URL(fileURLWithPath: "/nonexistent.wav")) == nil)
  }
}

/// Deterministic uniform noise in -1...1.
struct SeededNoise {
  private var state: UInt64
  init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
  mutating func next() -> Float {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Float(Double(state >> 11) / Double(1 << 53)) * 2 - 1
  }
}
