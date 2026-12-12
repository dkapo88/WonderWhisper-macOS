import Foundation
import AudioToolbox

/// The audio body a cloud batch provider uploads: the bytes plus the filename, MIME type and
/// format name that describe them.
struct AudioUpload: Sendable {
  let data: Data
  let filename: String
  let mimeType: String
  /// Short format name, as OpenRouter's `input_audio.format` takes it (`flac` or `wav`).
  let format: String
}

/// Shrinks dictation WAVs before a cloud upload by transcoding them losslessly to FLAC with the
/// system's own CoreAudio encoder. The recording on disk is never touched: callers keep reading,
/// caching and backing up the source WAV, and only the request body changes.
///
/// Anything that cannot be encoded losslessly (not a 16-bit integer PCM WAV, an encoder error,
/// or FLAC that is not smaller) falls back to the original WAV bytes unchanged.
enum AudioUploadEncoder {
  private static let framesPerRead: UInt32 = 8_192

  /// The upload for a WAV recording: FLAC when it encodes losslessly and smaller, otherwise the
  /// WAV itself. `data` is the file's bytes, already read by the caller for its cache key. The
  /// FLAC is staged in `temporaryDirectory` and removed before this returns.
  static func upload(
    forWAV fileURL: URL,
    data: Data,
    temporaryDirectory: URL = FileManager.default.temporaryDirectory
  ) -> AudioUpload {
    let wav = AudioUpload(
      data: data, filename: fileURL.lastPathComponent, mimeType: "audio/wav", format: "wav"
    )
    guard isPCMWAV(data), let flac = encodeFLAC(from: fileURL, in: temporaryDirectory),
          flac.count < data.count else {
      return wav
    }
    let name = fileURL.deletingPathExtension().lastPathComponent
    return AudioUpload(
      data: flac,
      filename: (name.isEmpty ? "audio" : name) + ".flac",
      mimeType: "audio/flac",
      format: "flac"
    )
  }

  /// A RIFF/WAVE container whose `fmt ` chunk says plain integer PCM (format tag 1, or the
  /// extensible tag 0xFFFE). Compressed or float WAVs are left as they are. Chunks before
  /// `fmt ` (CoreAudio writes a `JUNK` or `FLLR` one) are skipped.
  private static func isPCMWAV(_ data: Data) -> Bool {
    let bytes = [UInt8](data.prefix(4_096))
    guard bytes.count >= 20, bytes[0..<4] == [0x52, 0x49, 0x46, 0x46], // RIFF
          bytes[8..<12] == [0x57, 0x41, 0x56, 0x45] else { return false } // WAVE
    func uint32(_ at: Int) -> Int {
      Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
    }
    var offset = 12
    while offset + 10 <= bytes.count {
      if bytes[offset..<offset + 4] == [0x66, 0x6D, 0x74, 0x20] { // "fmt "
        let tag = Int(bytes[offset + 8]) | Int(bytes[offset + 9]) << 8
        return tag == 1 || tag == 0xFFFE
      }
      // Chunks are padded to an even size.
      let size = uint32(offset + 4)
      offset += 8 + size + (size & 1)
    }
    return false
  }

  /// Encodes the WAV at `sourceURL` to FLAC in a temporary file and returns its bytes, or nil
  /// when the source is not 16-bit integer PCM or CoreAudio fails. The temporary file is always
  /// removed before returning.
  private static func encodeFLAC(from sourceURL: URL, in temporaryDirectory: URL) -> Data? {
    var source: ExtAudioFileRef?
    guard ExtAudioFileOpenURL(sourceURL as CFURL, &source) == noErr, let source else { return nil }
    defer { ExtAudioFileDispose(source) }

    var sourceFormat = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard ExtAudioFileGetProperty(source, kExtAudioFileProperty_FileDataFormat, &size, &sourceFormat)
            == noErr,
          sourceFormat.mFormatID == kAudioFormatLinearPCM,
          sourceFormat.mBitsPerChannel == 16,
          sourceFormat.mFormatFlags & kAudioFormatFlagIsFloat == 0,
          sourceFormat.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
          (1...2).contains(sourceFormat.mChannelsPerFrame),
          sourceFormat.mSampleRate > 0 else { return nil }

    let channels = sourceFormat.mChannelsPerFrame
    var client = AudioStreamBasicDescription(
      mSampleRate: sourceFormat.mSampleRate,
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        | kAudioFormatFlagsNativeEndian,
      mBytesPerPacket: 2 * channels,
      mFramesPerPacket: 1,
      mBytesPerFrame: 2 * channels,
      mChannelsPerFrame: channels,
      mBitsPerChannel: 16,
      mReserved: 0
    )
    let clientSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard ExtAudioFileSetProperty(source, kExtAudioFileProperty_ClientDataFormat, clientSize, &client)
            == noErr else { return nil }

    var flacFormat = AudioStreamBasicDescription()
    flacFormat.mFormatID = kAudioFormatFLAC
    flacFormat.mSampleRate = sourceFormat.mSampleRate
    flacFormat.mChannelsPerFrame = channels
    flacFormat.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
    var infoSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &infoSize, &flacFormat)
            == noErr else { return nil }

    let tempURL = temporaryDirectory.appendingPathComponent("ww-upload-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: tempURL) }

    var destination: ExtAudioFileRef?
    guard ExtAudioFileCreateWithURL(
      tempURL as CFURL, kAudioFileFLACType, &flacFormat, nil,
      AudioFileFlags.eraseFile.rawValue, &destination
    ) == noErr, let destination else { return nil }
    // Disposing finalises the FLAC stream; it must happen before the file is read back.
    var disposed = false
    defer { if !disposed { ExtAudioFileDispose(destination) } }
    guard ExtAudioFileSetProperty(
      destination, kExtAudioFileProperty_ClientDataFormat, clientSize, &client
    ) == noErr else { return nil }

    let bytesPerRead = Int(framesPerRead * client.mBytesPerFrame)
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRead, alignment: 2)
    defer { buffer.deallocate() }
    while true {
      var frames = framesPerRead
      var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: channels, mDataByteSize: UInt32(bytesPerRead), mData: buffer
        )
      )
      guard ExtAudioFileRead(source, &frames, &list) == noErr else { return nil }
      if frames == 0 { break }
      list.mBuffers.mDataByteSize = frames * client.mBytesPerFrame
      guard ExtAudioFileWrite(destination, frames, &list) == noErr else { return nil }
    }
    disposed = true
    guard ExtAudioFileDispose(destination) == noErr,
          let encoded = try? Data(contentsOf: tempURL),
          encoded.prefix(4) == Data("fLaC".utf8) else { return nil }
    return encoded
  }
}
