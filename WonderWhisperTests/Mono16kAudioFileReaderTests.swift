import AVFoundation
import FluidAudio
import Foundation
import Testing
@testable import WonderWhisper

/// The 16 kHz mono fast path (Qwen3-ASR, Cohere Nano, Bark Clean) returns exactly the samples
/// the resampling path did, and leaves every other file to that path.
struct Mono16kAudioFileReaderTests {
  /// Speech-like: a tone with a slow envelope, some DC and noise, reaching full scale.
  private static func clip(seconds: Double) -> [Float] {
    var generator = SystemRandomNumberGenerator()
    return (0..<Int(seconds * 16_000)).map { index in
      let time = Double(index) / 16_000
      let envelope = 0.5 + 0.5 * sin(2 * Double.pi * 1.3 * time)
      let tone = envelope * sin(2 * Double.pi * 330 * time)
      let noise = Double.random(in: -0.02...0.02, using: &generator)
      return Float(max(-1, min(1, tone * 0.98 + noise + 0.01)))
    }
  }

  @Test(arguments: [0.02, 1.5, 7.25])
  func sixteenKilohertzMonoIsBitIdenticalToTheConverterPath(seconds: Double) throws {
    let url = try DictationAudioFixtures.writeWAV(
      Self.clip(seconds: seconds), to: DictationAudioFixtures.temporaryURL()
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let fast = try #require(Mono16kAudioFileReader.samples(contentsOf: url))
    let resampled = try AudioConverter(resamplerQuality: .fast).resampleAudioFile(url)
    let bark = try AudioConverter().resampleAudioFile(url)
    #expect(fast.count == Int(seconds * 16_000))
    #expect(fast == resampled)
    #expect(fast == bark)
    #expect(try QwenAudioDecoder.decode16kMonoFloat(from: url) == resampled)
  }

  @Test func readsFromTheStartWhateverTheFilePosition() throws {
    let url = try DictationAudioFixtures.writeWAV(
      Self.clip(seconds: 0.5), to: DictationAudioFixtures.temporaryURL()
    )
    defer { try? FileManager.default.removeItem(at: url) }
    let file = try AVAudioFile(forReading: url)
    file.framePosition = 1_000
    let samples = try #require(Mono16kAudioFileReader.samples(from: file))
    #expect(samples == (try AudioConverter().resampleAudioFile(url)))
  }

  @Test(arguments: [
    QwenAudioDecoderTests.Shape(rate: 48_000, channels: 1),
    QwenAudioDecoderTests.Shape(rate: 16_000, channels: 2),
    QwenAudioDecoderTests.Shape(rate: 44_100, channels: 2)
  ])
  func otherShapesFallBackToTheConverter(shape: QwenAudioDecoderTests.Shape) throws {
    let url = try QwenAudioDecoderTests.writeWAV(shape: shape)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(Mono16kAudioFileReader.samples(contentsOf: url) == nil)
    // The decoder still resamples them exactly as before.
    let decoded = try QwenAudioDecoder.decode16kMonoFloat(from: url)
    #expect(decoded == (try AudioConverter(resamplerQuality: .fast).resampleAudioFile(url)))
  }

  @Test func anEmptyOrMissingFileIsNotReadAsAudio() throws {
    let empty = try DictationAudioFixtures.writeWAV([], to: DictationAudioFixtures.temporaryURL())
    defer { try? FileManager.default.removeItem(at: empty) }
    #expect(Mono16kAudioFileReader.samples(contentsOf: empty) == [])
    let missing = DictationAudioFixtures.temporaryURL("missing-\(UUID().uuidString)")
    #expect(Mono16kAudioFileReader.samples(contentsOf: missing) == nil)
  }

  /// The streamed PCM16 chunk becomes the same Float32 samples the per-sample loop made.
  @Test func liveBufferMatchesTheScalarConversion() throws {
    var generator = SystemRandomNumberGenerator()
    var pcm = (0..<1_600).map { _ in Int16.random(in: .min ... .max, using: &generator) }
    pcm[0] = .min
    pcm[1] = .max
    pcm[2] = 0
    let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
    let buffer = try #require(ParakeetTranscriptionProvider.liveBuffer(pcm16: data))
    let channel = try #require(buffer.floatChannelData?[0])
    #expect(buffer.format.sampleRate == 16_000 && buffer.format.channelCount == 1)
    #expect(Int(buffer.frameLength) == pcm.count)
    let vectorised = Array(UnsafeBufferPointer(start: channel, count: pcm.count))
    #expect(vectorised == pcm.map { Float($0) / 32_768 })

    // A chunk at an odd byte offset takes the unaligned path and agrees too.
    var unaligned = Data([0])
    unaligned.append(data)
    let shifted = unaligned.dropFirst()  // a slice: its bytes start one past the allocation
    let shiftedBuffer = try #require(ParakeetTranscriptionProvider.liveBuffer(pcm16: shifted))
    let shiftedChannel = try #require(shiftedBuffer.floatChannelData?[0])
    #expect(Array(UnsafeBufferPointer(start: shiftedChannel, count: pcm.count)) == vectorised)
    #expect(ParakeetTranscriptionProvider.liveBuffer(pcm16: Data([1])) == nil)
  }
}
