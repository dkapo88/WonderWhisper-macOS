import Foundation
import AVFAudio

/// Turns hardware input buffers into the dictation's 16 kHz mono Int16 audio in one pass: it
/// appends every converted buffer to the backup WAV, hands the same bytes to an attached
/// streaming sink, and leaves the file complete once `finish()` returns.
/// Not thread-safe: `AudioRecorder` drives it from its serial audio queue only.
final class DictationCaptureWriter {
  private let outputFormat: AVAudioFormat
  private let file: AVAudioFile
  private var converter: AVAudioConverter?
  private var failed = false
  private(set) var framesWritten: AVAudioFramePosition = 0

  /// Receives PCM16 mono 16 kHz bytes in ~100 ms chunks while attached. Replacing or detaching
  /// it first hands the old sink whatever is still pending, so no streamed audio is dropped.
  var streamSink: ((Data) -> Void)? {
    willSet { flushStream() }
  }
  private var pendingStream = Data()
  /// 1,600 frames: the ~100 ms frames the streaming engines have always received.
  static let streamChunkBytes = 3_200

  init(fileURL: URL, fileSettings: [String: Any]) throws {
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false
    ) else {
      throw NSError(domain: "DictationCaptureWriter", code: -1, userInfo: [
        NSLocalizedDescriptionKey: "Could not create the 16 kHz capture format"
      ])
    }
    outputFormat = format
    file = try AVAudioFile(
      forWriting: fileURL, settings: fileSettings, commonFormat: .pcmFormatInt16, interleaved: false
    )
  }

  /// Converts and stores one hardware buffer. A buffer in a new format (the route changed
  /// mid-recording) drains the old converter first, so no converted audio is lost.
  func append(_ buffer: AVAudioPCMBuffer) {
    guard buffer.frameLength > 0, !failed else { return }
    if let converter, converter.inputFormat != buffer.format {
      drain(converter)
    }
    if converter == nil {
      converter = AVAudioConverter(from: buffer.format, to: outputFormat)
      // Mix all input channels so a multi-channel interface with the mic on channel 2 still records.
      converter?.downmix = true
    }
    guard let converter else {
      failed = true
      return
    }
    convert(using: converter, input: buffer)
  }

  /// Flushes the converter, detaches the sink and closes the file. True when every write succeeded.
  func finish() -> Bool {
    if let converter { drain(converter) }
    streamSink = nil  // flushes the pending chunk to the attached sink
    file.close()
    return !failed
  }

  private func drain(_ converter: AVAudioConverter) {
    convert(using: converter, input: nil)
    self.converter = nil
  }

  /// One conversion pass. `input == nil` signals end of stream, which flushes the resampler.
  private func convert(using converter: AVAudioConverter, input: AVAudioPCMBuffer?) {
    let ratio = outputFormat.sampleRate / converter.inputFormat.sampleRate
    let expected = ceil(Double(input?.frameLength ?? 0) * ratio)
    let capacity = AVAudioFrameCount(max(expected + 256, 1_024))
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
      failed = true
      return
    }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, outStatus in
      guard let input, !supplied else {
        outStatus.pointee = input == nil ? .endOfStream : .noDataNow
        return nil
      }
      supplied = true
      outStatus.pointee = .haveData
      return input
    }
    guard status != .error else {
      failed = true
      AppLog.dictation.error("Capture conversion failed: \(error?.localizedDescription ?? "unknown", privacy: .public)")
      return
    }
    guard output.frameLength > 0 else { return }
    do {
      try file.write(from: output)
    } catch {
      failed = true
      AppLog.dictation.error("Backup recording write failed: \(error.localizedDescription, privacy: .public)")
      return
    }
    framesWritten += AVAudioFramePosition(output.frameLength)
    if streamSink != nil, let samples = output.int16ChannelData {
      pendingStream.append(
        UnsafeBufferPointer(start: samples.pointee, count: Int(output.frameLength))
      )
      if pendingStream.count >= Self.streamChunkBytes { flushStream() }
    }
  }

  private func flushStream() {
    guard !pendingStream.isEmpty else { return }
    streamSink?(pendingStream)
    pendingStream = Data()
  }
}
