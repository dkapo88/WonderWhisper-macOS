import AVFoundation
import Foundation

/// Stateful mono Float32 resampler backed by a persistent `AVAudioConverter` and reusable
/// `AVAudioPCMBuffer`s. Reuses the converter across consecutive chunks at the same input
/// sample rate so CoreAudio's polyphase FIR state is preserved across chunk boundaries and
/// per-chunk converter/buffer allocations are avoided.
final class StatefulMonoResampler {
  enum ResamplerError: LocalizedError {
    case invalidFormat
    case bufferAllocationFailed
    case conversionFailed(String)

    var errorDescription: String? {
      switch self {
      case .invalidFormat:
        return "Could not configure audio resampler format."
      case .bufferAllocationFailed:
        return "Could not allocate audio resampler buffer."
      case .conversionFailed(let message):
        return "Audio resampling failed: \(message)"
      }
    }
  }

  let targetSampleRate: Double
  private let outputFormat: AVAudioFormat
  private var configuredInputRate: Double?
  private var converter: AVAudioConverter?
  private var inputFormat: AVAudioFormat?
  private var inputBuffer: AVAudioPCMBuffer?
  private var outputBuffer: AVAudioPCMBuffer?

  init(targetSampleRate: Double = 16_000) {
    self.targetSampleRate = targetSampleRate
    self.outputFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: targetSampleRate,
      channels: 1,
      interleaved: false
    )!
  }

  func reset() {
    converter?.reset()
    converter = nil
    inputFormat = nil
    configuredInputRate = nil
    inputBuffer = nil
    outputBuffer = nil
  }

  func resample(_ samples: [Float], from sampleRate: Double) throws -> [Float] {
    guard !samples.isEmpty else { return [] }
    guard sampleRate > 0 else { throw ResamplerError.invalidFormat }
    if abs(sampleRate - targetSampleRate) < 0.5 {
      return samples
    }

    try ensureConverter(for: sampleRate)
    guard let converter, let inputFormat else {
      throw ResamplerError.invalidFormat
    }

    let inFrameCount = AVAudioFrameCount(samples.count)
    let inBuffer: AVAudioPCMBuffer
    if let existing = inputBuffer, existing.frameCapacity >= inFrameCount {
      inBuffer = existing
    } else {
      guard let allocated = AVAudioPCMBuffer(
        pcmFormat: inputFormat,
        frameCapacity: max(inFrameCount, 4_800)
      ) else {
        throw ResamplerError.bufferAllocationFailed
      }
      inputBuffer = allocated
      inBuffer = allocated
    }
    guard let inChannel = inBuffer.floatChannelData?.pointee else {
      throw ResamplerError.bufferAllocationFailed
    }
    inBuffer.frameLength = inFrameCount
    samples.withUnsafeBufferPointer { src in
      guard let base = src.baseAddress else { return }
      inChannel.update(from: base, count: samples.count)
    }

    let ratio = targetSampleRate / sampleRate
    let estimatedOutFrames = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 64
    let outBuffer: AVAudioPCMBuffer
    if let existing = outputBuffer, existing.frameCapacity >= estimatedOutFrames {
      outBuffer = existing
    } else {
      guard let allocated = AVAudioPCMBuffer(
        pcmFormat: outputFormat,
        frameCapacity: max(estimatedOutFrames, 2_048)
      ) else {
        throw ResamplerError.bufferAllocationFailed
      }
      outputBuffer = allocated
      outBuffer = allocated
    }
    var result: [Float] = []
    result.reserveCapacity(Int(estimatedOutFrames))
    var consumedInput = false

    while true {
      outBuffer.frameLength = 0
      var conversionError: NSError?
      let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
        if consumedInput {
          outStatus.pointee = .noDataNow
          return nil
        }
        consumedInput = true
        outStatus.pointee = .haveData
        return inBuffer
      }

      if let conversionError {
        throw ResamplerError.conversionFailed(conversionError.localizedDescription)
      }
      guard status != .error else {
        throw ResamplerError.conversionFailed("AVAudioConverter returned error status")
      }
      if outBuffer.frameLength > 0, let outChannel = outBuffer.floatChannelData?.pointee {
        result.append(contentsOf: UnsafeBufferPointer(start: outChannel, count: Int(outBuffer.frameLength)))
      }
      if status != .haveData || outBuffer.frameLength == 0 {
        break
      }
    }
    return result
  }

  /// Flushes the converter's remaining FIR delay tail at end-of-stream or before a sample-rate switch.
  func flush() -> [Float] {
    guard let converter else { return [] }
    defer { reset() }
    let outBuffer: AVAudioPCMBuffer
    if let existing = outputBuffer, existing.frameCapacity >= 1_024 {
      outBuffer = existing
    } else if let allocated = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 1_024) {
      outputBuffer = allocated
      outBuffer = allocated
    } else {
      return []
    }

    var result: [Float] = []
    while true {
      outBuffer.frameLength = 0
      var conversionError: NSError?
      let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
        outStatus.pointee = .endOfStream
        return nil
      }
      if conversionError != nil || status == .error {
        break
      }
      if outBuffer.frameLength > 0, let outChannel = outBuffer.floatChannelData?.pointee {
        result.append(contentsOf: UnsafeBufferPointer(start: outChannel, count: Int(outBuffer.frameLength)))
      }
      if status == .endOfStream || outBuffer.frameLength == 0 {
        break
      }
    }
    return result
  }

  private func ensureConverter(for sampleRate: Double) throws {
    if let configuredInputRate, abs(configuredInputRate - sampleRate) < 0.5, converter != nil {
      return
    }
    guard let newInputFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: sampleRate,
      channels: 1,
      interleaved: false
    ), let newConverter = AVAudioConverter(from: newInputFormat, to: outputFormat) else {
      throw ResamplerError.invalidFormat
    }
    configuredInputRate = sampleRate
    inputFormat = newInputFormat
    converter = newConverter
    inputBuffer = nil
    outputBuffer = nil
  }
}
