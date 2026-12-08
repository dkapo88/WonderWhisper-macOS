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

  /// The stop sequence: the stream stays attached until `finish()`, which flushes the
  /// converter into both, closes the file and detaches the stream last.
  private static func record(
    _ buffers: [AVAudioPCMBuffer]
  ) throws -> (fileFrames: AVAudioFramePosition, streamedFrames: Int, url: URL) {
    let url = DictationAudioFixtures.temporaryURL()
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var streamedBytes = 0
    writer.streamSink = { streamedBytes += $0.count }
    for buffer in buffers { writer.append(buffer) }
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

  @Test func aCallbackAtAnyPointOfStopReachesBothSinksOrNeither() throws {
    let url = DictationAudioFixtures.temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try DictationCaptureWriter(fileURL: url, fileSettings: Self.wavSettings)
    var streamedBytes = 0
    writer.streamSink = { streamedBytes += $0.count }
    let buffers = Self.hardwareBuffers(seconds: 1.0, sampleRate: 48_000)
    for buffer in buffers.prefix(25) { writer.append(buffer) }  // recording
    for buffer in buffers.dropFirst(25) { writer.append(buffer) }  // queued behind the tap removal
    #expect(writer.finish())
    for buffer in buffers.prefix(5) { writer.append(buffer) }  // a late callback after finish
    #expect(try Self.readFile(url).length == 16_000)
    #expect(streamedBytes == 16_000 * MemoryLayout<Int16>.size)
  }

  // MARK: - The session's one channel

  private static let sine = (0..<960).map { Float(0.3 * sin(2 * Double.pi * 440 * Double($0) / 48_000)) }

  /// A deinterleaved Float32 buffer with one array per channel.
  private static func planar(_ channels: [[Float]]) throws -> AVAudioPCMBuffer {
    let count = AVAudioChannelCount(channels.count)
    let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | count))
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count)))
    buffer.frameLength = AVAudioFrameCount(channels[0].count)
    let data = try #require(buffer.floatChannelData)
    for (channel, samples) in channels.enumerated() {
      for (index, sample) in samples.enumerated() { data[channel][index] = sample }
    }
    return buffer
  }

  private static func samples(_ buffer: AVAudioPCMBuffer?) -> [Float] {
    guard let buffer, let data = buffer.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
  }

  @Test(arguments: [2, 8])
  func aMicOnTheLastChannelIsRecordedAndMetered(channels: Int) throws {
    let silent = [Float](repeating: 0, count: Self.sine.count)
    let buffer = try Self.planar(Array(repeating: silent, count: channels - 1) + [Self.sine])
    let input = DictationMonoInput()
    let mono = try #require(input.mono(buffer))
    #expect(input.lockedChannel == channels - 1)
    #expect(Self.samples(mono) == Self.sine)
    #expect(AudioRecorder.meterLevels(of: mono, slices: 1).allSatisfy { $0 > 0 })
    let result = try Self.record(Array(repeating: mono, count: 25))
    defer { try? FileManager.default.removeItem(at: result.url) }
    #expect(try #require(DictationSilenceGate.analyze(fileURL: result.url)).isSilent == false)
  }

  @Test func interleavedStereoIsNormalisedBeforeTheChannelIsPicked() throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    buffer.frameLength = 960
    let data = try #require(buffer.floatChannelData?[0])
    for (index, sample) in Self.sine.enumerated() {
      data[2 * index] = 0
      data[2 * index + 1] = sample
    }
    let input = DictationMonoInput()
    #expect(Self.samples(input.mono(buffer)) == Self.sine)
    #expect(input.lockedChannel == 1)
  }

  @Test func int16InputIsNormalisedToFloat() throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    buffer.frameLength = 960
    let data = try #require(buffer.int16ChannelData?[0])
    for (index, sample) in Self.sine.enumerated() {
      data[2 * index] = Int16(sample * 32_767)
      data[2 * index + 1] = 0
    }
    let output = Self.samples(DictationMonoInput().mono(buffer))
    #expect(output.count == 960)
    #expect(zip(output, Self.sine).allSatisfy { abs($0 - $1) < 0.001 })
  }

  @Test func oppositePolarityChannelsCannotCancel() throws {
    let output = Self.samples(DictationMonoInput().mono(try Self.planar([Self.sine, Self.sine.map { -$0 }])))
    #expect(output == Self.sine)
  }

  @Test func aSignalAppearingLaterOnAnotherChannelChangesNothing() throws {
    let input = DictationMonoInput()
    let silent = [Float](repeating: 0, count: Self.sine.count)
    #expect(Self.samples(input.mono(try Self.planar([silent, silent]))) == silent)
    #expect(Self.samples(input.mono(try Self.planar([Self.sine, silent]))) == Self.sine)
    // A louder signal on channel 2 later: the session stays on channel 1, at the same level.
    let later = try Self.planar([Self.sine, Self.sine.map { $0 * 2 }])
    #expect(Self.samples(input.mono(later)) == Self.sine)
    #expect(input.lockedChannel == 0)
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
