import AVFoundation
import Foundation
import Testing
@testable import WonderWhisper

/// The device-bound capture pipeline, fed synthetic hardware buffers (no microphone).
struct DictationCaptureWriterTests {
  private static let wavSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVSampleRateKey: 16_000.0,
    AVNumberOfChannelsKey: 1,
    AVLinearPCMBitDepthKey: 16,
    AVLinearPCMIsFloatKey: false,
    AVLinearPCMIsBigEndianKey: false
  ]

  /// Hardware-style Float32 buffers of a 440 Hz sine, ~20 ms each, like the capture tap.
  private static func hardwareBuffers(
    seconds: Double, sampleRate: Double, channels: AVAudioChannelCount = 1, amplitude: Float = 0.3,
    bufferSeconds: Double = 0.02
  ) -> [AVAudioPCMBuffer] {
    guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
      return []
    }
    let total = Int(seconds * sampleRate)
    let chunk = Int(sampleRate * bufferSeconds)
    return stride(from: 0, to: total, by: chunk).compactMap { start in
      let count = min(chunk, total - start)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
            let data = buffer.floatChannelData else { return nil }
      for channel in 0..<Int(channels) {
        for index in 0..<count {
          data[channel][index] = amplitude * Float(sin(2 * Double.pi * 440 * Double(start + index) / sampleRate))
        }
      }
      buffer.frameLength = AVAudioFrameCount(count)
      return buffer
    }
  }

  private static func readFile(_ url: URL) throws -> AVAudioFile { try AVAudioFile(forReading: url) }

  @Test func writesA16kMonoInt16WAVFromA48kInput() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    for buffer in Self.hardwareBuffers(seconds: 1.0, sampleRate: 48_000) { writer.append(buffer) }

    #expect(writer.finish())
    let file = try Self.readFile(url)
    let settings = file.fileFormat.settings
    #expect(file.fileFormat.sampleRate == 16_000)
    #expect(file.fileFormat.channelCount == 1)
    #expect(settings[AVLinearPCMBitDepthKey] as? Int == 16)
    #expect(settings[AVLinearPCMIsFloatKey] as? Bool == false)
    #expect(abs(Int(file.length) - 16_000) <= 32)
    #expect(file.length == writer.framesWritten)
  }

  @Test func streamingSinkGetsExactlyTheBytesWrittenToTheFile() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var streamed = Data()
    var chunkSizes: [Int] = []
    writer.streamSink = { data in
      streamed.append(data)
      chunkSizes.append(data.count)
    }
    for buffer in Self.hardwareBuffers(seconds: 1.0, sampleRate: 48_000) { writer.append(buffer) }
    #expect(writer.finish())

    let file = try Self.readFile(url)
    #expect(streamed.count == Int(file.length) * MemoryLayout<Int16>.size)
    // ~100 ms chunks (1,600 frames = 3,200 bytes) from ~20 ms taps, as the streaming engines
    // always received; only the final flush may be shorter.
    #expect(chunkSizes.dropLast().allSatisfy { (3_200..<4_800).contains($0) })
    #expect(chunkSizes.count >= 9)
  }

  @Test func detachedSinkStopsReceivingWhileTheFileKeepsEverything() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var streamedBytes = 0
    let buffers = Self.hardwareBuffers(seconds: 1.0, sampleRate: 48_000)
    for buffer in buffers.prefix(10) { writer.append(buffer) }
    writer.streamSink = { streamedBytes += $0.count }
    for buffer in buffers.dropFirst(10).prefix(25) { writer.append(buffer) }
    writer.streamSink = nil  // detaching flushes the partial chunk
    for buffer in buffers.dropFirst(35) { writer.append(buffer) }
    #expect(writer.finish())

    // Half a second (16,000 bytes), give or take what the resampler holds between packets.
    #expect(abs(streamedBytes - 16_000) <= 1_000)
    #expect(abs(Int(try Self.readFile(url).length) - 16_000) <= 32)
  }

  @Test func aMidRecordingFormatChangeKeepsTheAudioFromBothRoutes() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    // Built-in mic at 48 kHz, then a headset that renegotiated to 24 kHz mid-recording.
    for buffer in Self.hardwareBuffers(seconds: 0.5, sampleRate: 48_000) { writer.append(buffer) }
    for buffer in Self.hardwareBuffers(seconds: 0.5, sampleRate: 24_000) { writer.append(buffer) }
    #expect(writer.finish())

    #expect(abs(Int(try Self.readFile(url).length) - 16_000) <= 64)
  }

  @Test func multiChannelInputIsMixedToMono() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    for buffer in Self.hardwareBuffers(seconds: 0.5, sampleRate: 44_100, channels: 2) { writer.append(buffer) }
    #expect(writer.finish())

    let analysis = try #require(DictationSilenceGate.analyze(fileURL: url))
    #expect(abs(analysis.durationSeconds - 0.5) < 0.01)
    #expect(!analysis.isSilent)
  }

  /// The stop order the controller uses: detach the stream, then finish the file.
  private static func record(
    _ buffers: [AVAudioPCMBuffer]
  ) throws -> (fileFrames: AVAudioFramePosition, streamedFrames: Int, url: URL) {
    let url = DictationAudioFixtures.temporaryURL()
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var streamedBytes = 0
    writer.streamSink = { streamedBytes += $0.count }
    for buffer in buffers { writer.append(buffer) }
    writer.detachStream()
    #expect(writer.finish())
    return (try Self.readFile(url).length, streamedBytes / MemoryLayout<Int16>.size, url)
  }

  @Test func aSingleLargeTapIsConvertedWhole() throws {
    // The tap's buffer size is only a request: one 400 ms buffer at 8 kHz.
    let result = try Self.record(Self.hardwareBuffers(seconds: 0.4, sampleRate: 8_000, bufferSeconds: 0.4))
    defer { try? FileManager.default.removeItem(at: result.url) }
    #expect(result.fileFrames == 6_400)
    #expect(result.streamedFrames == 6_400)
  }

  @Test(arguments: [8_000.0, 48_000.0])
  func everyFrameReachesTheFileAndTheStreamAfterStop(sampleRate: Double) throws {
    let result = try Self.record(Self.hardwareBuffers(seconds: 1.0, sampleRate: sampleRate))
    defer { try? FileManager.default.removeItem(at: result.url) }
    #expect(result.fileFrames == 16_000)
    #expect(result.streamedFrames == 16_000)
  }

  /// Float32 buffers with the sine on `active` channels only (1-based) and zeros elsewhere.
  private static func discreteBuffers(channels: AVAudioChannelCount, active: Set<Int>) throws -> [AVAudioPCMBuffer] {
    let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
    return Self.hardwareBuffers(seconds: 0.5, sampleRate: 48_000).compactMap { mono in
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: mono.frameLength),
            let data = buffer.floatChannelData, let source = mono.floatChannelData?[0] else { return nil }
      buffer.frameLength = mono.frameLength
      for channel in 0..<Int(channels) {
        for index in 0..<Int(mono.frameLength) {
          data[channel][index] = active.contains(channel + 1) ? source[index] : 0
        }
      }
      return buffer
    }
  }

  @Test(arguments: [2, 4, 8])
  func aMicOnAnyChannelIsRecordedAndMetered(channels: Int) throws {
    let buffers = try Self.discreteBuffers(channels: AVAudioChannelCount(channels), active: [channels])
    let result = try Self.record(buffers.map(DictationCaptureWriter.mono))
    defer { try? FileManager.default.removeItem(at: result.url) }
    let analysis = try #require(DictationSilenceGate.analyze(fileURL: result.url))
    #expect(!analysis.isSilent)
    let mixed = try #require(buffers.first.map(DictationCaptureWriter.mono))
    #expect(AudioRecorder.meterLevels(of: mixed, slices: 1).allSatisfy { $0 > 0 })
  }

  @Test func silentChannelsDoNotDiluteTheMix() throws {
    let buffer = try #require(try Self.discreteBuffers(channels: 4, active: [2, 3]).first)
    let mixed = DictationCaptureWriter.mono(buffer)
    #expect(mixed.format.channelCount == 1)
    let source = try #require(buffer.floatChannelData?[1])
    let output = try #require(mixed.floatChannelData?[0])
    #expect((0..<Int(buffer.frameLength)).allSatisfy { output[$0] == source[$0] })
  }

  @Test func aRecordingWithNoAudioStillLeavesAValidEmptyWAV() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    #expect(writer.finish())
    #expect(try Self.readFile(url).length == 0)
  }

  @Test func detachingFlushesThePartialChunkToTheOldSink() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var chunks: [Int] = []
    writer.streamSink = { chunks.append($0.count) }
    for buffer in Self.hardwareBuffers(seconds: 0.04, sampleRate: 48_000) { writer.append(buffer) }
    #expect(chunks.isEmpty)
    writer.streamSink = nil
    #expect(chunks.count == 1)
    #expect(writer.finish())
  }

  @Test func meterLevelsSplitATapIntoSlices() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
    buffer.frameLength = 4_800
    let channel = try #require(buffer.floatChannelData?[0])
    for index in 0..<4_800 { channel[index] = (1_600..<3_200).contains(index) ? 0.2 : 0 }

    let levels = AudioRecorder.meterLevels(of: buffer, slices: 3)
    #expect(levels.count == 3)
    #expect(levels[0] == 0)
    #expect(levels[1] > 0)
    #expect(levels[2] == 0)
  }

  @Test func onlyANonDefaultMicrophoneIsBound() {
    #expect(AudioRecorder.uidToBind(resolvedUID: nil, systemDefaultUID: "built-in") == nil)
    #expect(AudioRecorder.uidToBind(resolvedUID: "built-in", systemDefaultUID: "built-in") == nil)
    #expect(AudioRecorder.uidToBind(resolvedUID: "usb-mic", systemDefaultUID: "headset") == "usb-mic")
    #expect(AudioRecorder.uidToBind(resolvedUID: "usb-mic", systemDefaultUID: nil) == "usb-mic")
  }

  @Test func anObjectiveCExceptionBecomesAThrownError() {
    #expect(throws: (any Error).self) {
      try AudioRecorder.guardingObjCExceptions {
        _ = NSArray().object(at: 1)
      }
    }
    struct Failure: Error {}
    #expect(throws: Failure.self) {
      try AudioRecorder.guardingObjCExceptions { throw Failure() }
    }
    #expect(throws: Never.self) {
      try AudioRecorder.guardingObjCExceptions {}
    }
  }
}
