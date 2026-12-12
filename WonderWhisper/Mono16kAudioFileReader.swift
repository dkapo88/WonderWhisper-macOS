import Foundation
import AVFoundation

/// Reads a file that is already 16 kHz mono (the dictation backup WAV) straight into the Float32
/// samples the local models take, in one read with no converter.
///
/// FluidAudio's `AudioConverter.resampleAudioFile` gives the same samples for such a file (its
/// own fast path also only reads), but it reads in one-second chunks into a growing array, and
/// callers that check the file first open it twice. Anything else (another rate, stereo, a read
/// error) returns nil so the caller keeps its resampling path.
enum Mono16kAudioFileReader {
  static let sampleRate: Double = 16_000

  /// True when `file` decodes to one deinterleaved Float32 channel at 16 kHz.
  static func isMono16k(_ file: AVAudioFile) -> Bool {
    let format = file.processingFormat
    return format.sampleRate == sampleRate
      && format.channelCount == 1
      && format.commonFormat == .pcmFormatFloat32
      && !format.isInterleaved
  }

  /// Every sample of an already-16 kHz mono file, or nil when the file is any other shape or
  /// cannot be read in one pass. Reads from the start, whatever the file's current position.
  static func samples(from file: AVAudioFile) -> [Float]? {
    guard isMono16k(file) else { return nil }
    let length = file.length
    guard length > 0 else { return [] }
    // One buffer's byte size is a UInt32 (about 18 hours at 16 kHz).
    guard length <= AVAudioFramePosition(UInt32.max) / 4 else { return nil }
    let frames = Int(length)
    let format = file.processingFormat
    file.framePosition = 0
    do {
      // The file is decoded directly into the array's storage: one copy, no staging buffer.
      let samples = try [Float](unsafeUninitializedCapacity: frames) { storage, initialized in
        initialized = 0
        guard let base = storage.baseAddress else { return }
        var bufferList = AudioBufferList(
          mNumberBuffers: 1,
          mBuffers: AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(base)
          )
        )
        // The list outlives every use of the buffer that points at it.
        try withUnsafeMutablePointer(to: &bufferList) { list in
          guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, bufferListNoCopy: list, deallocator: nil
          ) else { throw CocoaError(.fileReadUnknown) }
          buffer.frameLength = 0
          try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
          initialized = Int(buffer.frameLength)
        }
      }
      // A short read means the file is not what its header says: leave it to the full path.
      return samples.count == frames ? samples : nil
    } catch {
      return nil
    }
  }

  /// `samples(from:)` for a URL; nil also when the file cannot be opened.
  static func samples(contentsOf url: URL) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: url) else { return nil }
    return samples(from: file)
  }
}
