import AVFoundation
import Foundation
import Testing
@testable import WonderWhisper

/// Pins what `QwenAudioDecoder.decode16kMonoFloat` returns and throws, using generated WAV
/// fixtures in the temp folder (no microphone, no models).
struct QwenAudioDecoderTests {
  /// One fixture shape the app produces: 16 kHz dictation backups, 48 kHz meeting audio.
  struct Shape: CustomStringConvertible, Sendable {
    let rate: Double
    let channels: Int
    var description: String { "\(Int(rate)) Hz x\(channels)" }
  }

  static let shapes = [
    Shape(rate: 16_000, channels: 1), Shape(rate: 16_000, channels: 2),
    Shape(rate: 48_000, channels: 1), Shape(rate: 48_000, channels: 2)
  ]

  /// Two different tones so a stereo downmix is distinguishable from either channel.
  static func channelSignal(_ channel: Int, rate: Double, seconds: Double) -> [Float] {
    let frequency = channel == 0 ? 440.0 : 1_250.0
    let amplitude: Float = channel == 0 ? 0.5 : 0.25
    return (0..<Int(rate * seconds)).map { index in
      amplitude * Float(sin(2 * Double.pi * frequency * Double(index) / rate))
    }
  }

  /// Writes a 16-bit PCM WAV with the given channel count.
  static func writeWAV(shape: Shape, seconds: Double = 1.5) throws -> URL {
    let url = DictationAudioFixtures.temporaryURL("qwen-decoder-\(UUID().uuidString)")
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: shape.rate,
      AVNumberOfChannelsKey: shape.channels,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let frames = Int(shape.rate * seconds)
    guard let format = AVAudioFormat(
      standardFormatWithSampleRate: shape.rate, channels: AVAudioChannelCount(shape.channels)
    ),
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
      let channelData = buffer.floatChannelData
    else { throw CocoaError(.fileWriteUnknown) }
    for channel in 0..<shape.channels {
      let signal = channelSignal(channel, rate: shape.rate, seconds: seconds)
      for index in 0..<frames { channelData[channel][index] = signal[index] }
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    try file.write(from: buffer)
    return url
  }

  @Test(arguments: shapes)
  func decodesToSixteenKilohertzMono(shape: Shape) throws {
    let url = try Self.writeWAV(shape: shape)
    defer { try? FileManager.default.removeItem(at: url) }
    let samples = try QwenAudioDecoder.decode16kMonoFloat(from: url)
    // 1.5 s at 16 kHz, allowing the resampler a few frames of edge rounding.
    #expect(abs(samples.count - 24_000) <= 8)
    let peak = samples.map { abs($0) }.max() ?? 0
    // Never silent, never clipped; a stereo downmix mixes both tones.
    #expect(peak > 0.2 && peak <= 0.8)
    #expect(samples.allSatisfy { $0.isFinite })
  }

  @Test func sixteenKilohertzMonoIsReturnedUnchanged() throws {
    let url = try Self.writeWAV(shape: Shape(rate: 16_000, channels: 1))
    defer { try? FileManager.default.removeItem(at: url) }
    let samples = try QwenAudioDecoder.decode16kMonoFloat(from: url)
    let expected = Self.channelSignal(0, rate: 16_000, seconds: 1.5)
    #expect(samples.count == expected.count)
    // 16-bit quantisation only.
    let worst = zip(samples, expected).map { abs($0 - $1) }.max() ?? 1
    #expect(worst < 1.0 / 16_000)
  }

  @Test func zeroLengthFileThrowsEmptyAudio() throws {
    let url = try DictationAudioFixtures.writeWAV([], to: DictationAudioFixtures.temporaryURL())
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: QwenASRError.emptyAudio) { try QwenAudioDecoder.decode16kMonoFloat(from: url) }
  }

  @Test func missingFileThrowsTheFileOpenError() {
    let url = DictationAudioFixtures.temporaryURL("qwen-decoder-missing-\(UUID().uuidString)")
    do {
      _ = try QwenAudioDecoder.decode16kMonoFloat(from: url)
      Issue.record("expected a throw")
    } catch {
      #expect(!(error is QwenASRError))
    }
  }

  @Test func corruptFileThrowsTheFileOpenError() throws {
    let url = DictationAudioFixtures.temporaryURL("qwen-decoder-corrupt-\(UUID().uuidString)")
    try Data("RIFF....WAVEnot really audio".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      _ = try QwenAudioDecoder.decode16kMonoFloat(from: url)
      Issue.record("expected a throw")
    } catch {
      #expect(!(error is QwenASRError))
    }
  }

  @Test func fortyEightKilohertzMonoTracksTheSineAtSixteenKilohertz() throws {
    let url = try Self.writeWAV(shape: Shape(rate: 48_000, channels: 1))
    defer { try? FileManager.default.removeItem(at: url) }
    let samples = try QwenAudioDecoder.decode16kMonoFloat(from: url)
    let expected = Self.channelSignal(0, rate: 16_000, seconds: 1.5)
    #expect(abs(samples.count - expected.count) <= 8)
    // Skip the filter ramp at both ends.
    let worst = (400..<(expected.count - 400)).map { abs(samples[$0] - expected[$0]) }.max() ?? 1
    #expect(worst < 0.01)
  }
}
