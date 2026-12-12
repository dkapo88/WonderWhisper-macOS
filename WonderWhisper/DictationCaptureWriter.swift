import Foundation
import Accelerate
import AVFAudio

/// Turns mono capture buffers into the dictation's 16 kHz mono Int16 audio in one pass: it
/// appends every converted buffer to the backup WAV, hands the same bytes to an attached
/// streaming sink, and leaves the file complete once `finish()` returns.
/// Not thread-safe: `AudioRecorder` drives it from its serial audio queue only.
final class DictationCaptureWriter {
  private let outputFormat: AVAudioFormat
  private let file: AVAudioFile
  private var converter: AVAudioConverter?
  /// Conversion failed: nothing more can be produced for either sink.
  private var failed = false
  /// The WAV write failed: the file is incomplete, but the live stream carries on.
  private var fileFailed = false
  private var finished = false
  private(set) var framesWritten: AVAudioFramePosition = 0

  /// Receives PCM16 mono 16 kHz bytes in ~100 ms chunks while attached. Replacing or detaching
  /// it first hands the old sink whatever is still pending, so no streamed audio is dropped.
  var streamSink: ((Data) -> Void)? {
    willSet { flushStream() }
  }
  private var pendingStream = Data()
  /// The converter's output buffer, reused for every tap and only replaced when a larger tap
  /// needs more room. Each fill is written out before the next one starts.
  private var outputBuffer: AVAudioPCMBuffer?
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
    guard buffer.frameLength > 0, !failed, !finished else { return }
    if let converter, converter.inputFormat != buffer.format {
      drain(converter)
    }
    if converter == nil {
      converter = AVAudioConverter(from: buffer.format, to: outputFormat)
    }
    guard let converter else {
      failed = true
      return
    }
    convert(using: converter, input: buffer)
  }

  /// The last step of stop, after the tap is removed and every queued buffer appended: flushes
  /// the converter into the file and the stream, closes the file, then detaches the stream.
  /// Later appends are ignored, so the file and the stream always hold the same frames.
  /// True when every write succeeded.
  func finish() -> Bool {
    if let converter { drain(converter) }
    file.close()
    streamSink = nil  // hands the attached sink its last partial chunk
    finished = true
    return !failed && !fileFailed
  }

  private func drain(_ converter: AVAudioConverter) {
    convert(using: converter, input: nil)
    self.converter = nil
  }

  /// Converts until the converter has nothing more to give: a large tap needs several output
  /// buffers. `input == nil` signals end of stream, which flushes the resampler.
  private func convert(using converter: AVAudioConverter, input: AVAudioPCMBuffer?) {
    let ratio = outputFormat.sampleRate / converter.inputFormat.sampleRate
    let capacity = AVAudioFrameCount(max(ceil(Double(input?.frameLength ?? 0) * ratio) + 256, 1_024))
    var supplied = false
    guard let output = reusableOutputBuffer(capacity: capacity) else {
      failed = true
      return
    }
    while !failed {
      output.frameLength = 0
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
      write(output)
      if output.frameLength == 0 || status == .endOfStream { return }
    }
  }

  private func reusableOutputBuffer(capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
    if let outputBuffer, outputBuffer.frameCapacity >= capacity { return outputBuffer }
    outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
    return outputBuffer
  }

  private func write(_ output: AVAudioPCMBuffer) {
    guard output.frameLength > 0 else { return }
    if !fileFailed {
      do {
        try file.write(from: output)
        framesWritten += AVAudioFramePosition(output.frameLength)
      } catch {
        fileFailed = true
        AppLog.dictation.error("Backup recording write failed: \(error.localizedDescription, privacy: .public)")
      }
    }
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
    pendingStream.removeAll(keepingCapacity: true)
  }
}

/// The session's one mono channel, shared by the file, stream, meter, chime gate and tail.
/// Any input is first normalised to deinterleaved Float32 at its own channel count by
/// `AVAudioConverter`. Channel 1 is used until the first buffer with any signal; if another
/// channel has more energy in that buffer, the session locks to it. The channel never changes
/// after that and channels are never mixed, so nothing can cancel out or step in level.
/// Not thread-safe: used from the audio queue only.
final class DictationMonoInput {
  private var normalizer: AVAudioConverter?
  /// Zero-based; nil until a buffer with signal arrives.
  private(set) var lockedChannel: Int?

  func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    // Already one deinterleaved Float32 channel: that channel is the output, no copy needed.
    // Channel 1 is the only one there is, so locking to it changes nothing but the record.
    let format = buffer.format
    if format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount == 1 {
      if lockedChannel == nil, let data = buffer.floatChannelData, buffer.frameLength > 0 {
        var peak: Float = 0
        vDSP_maxmgv(data[0], 1, &peak, vDSP_Length(buffer.frameLength))
        if peak > 0 { lockedChannel = 0 }
      }
      return buffer
    }
    guard let planar = planarFloat(buffer), let data = planar.floatChannelData else { return nil }
    let frames = Int(planar.frameLength)
    let channels = Int(planar.format.channelCount)
    if lockedChannel == nil {
      let energy = (0..<channels).map { channel in
        UnsafeBufferPointer(start: data[channel], count: frames).reduce(Float(0)) { $0 + $1 * $1 }
      }
      // `max(by:)` keeps the first of equal values, so a tie stays on channel 1.
      if energy.contains(where: { $0 > 0 }) { lockedChannel = energy.indices.max { energy[$0] < energy[$1] } }
    }
    let channel = min(lockedChannel ?? 0, channels - 1)
    guard let format = AVAudioFormat(standardFormatWithSampleRate: planar.format.sampleRate, channels: 1),
          let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: planar.frameLength),
          let output = mono.floatChannelData?[0] else { return nil }
    output.update(from: data[channel], count: frames)
    mono.frameLength = planar.frameLength
    return mono
  }

  private func planarFloat(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    let format = buffer.format
    if format.commonFormat == .pcmFormatFloat32, !format.isInterleaved { return buffer }
    if normalizer?.inputFormat != format {
      guard let layout = format.channelLayout
              ?? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | format.channelCount)
      else { return nil }
      let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, interleaved: false, channelLayout: layout
      )
      normalizer = AVAudioConverter(from: format, to: target)
    }
    guard let normalizer,
          let output = AVAudioPCMBuffer(pcmFormat: normalizer.outputFormat, frameCapacity: buffer.frameLength),
          (try? normalizer.convert(to: output, from: buffer)) != nil else { return nil }
    return output
  }
}
