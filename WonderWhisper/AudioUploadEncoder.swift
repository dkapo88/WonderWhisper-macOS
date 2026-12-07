import AVFoundation
import Foundation
import OSLog

/// Losslessly compresses uncompressed PCM upload files (`.wav`, `.caf`, `.aiff`) into FLAC
/// before uploading to cloud transcription APIs. Falls back cleanly to the original file
/// whenever encoding fails or does not shrink the payload.
enum AudioUploadEncoder {
  struct PreparedUpload: Sendable {
    let data: Data
    let filename: String
    let mimeType: String
    let fileExtension: String
    let originalByteCount: Int
    let wasCompressed: Bool
  }

  private static let compressibleExtensions: Set<String> = ["wav", "caf", "aif", "aiff"]
  private static let chunkFrameCount: AVAudioFrameCount = 65_536

  /// Returns upload-ready audio data, preferring lossless FLAC for uncompressed inputs.
  static func prepareUpload(
    fileURL: URL,
    originalMimeType: String,
    allowFLAC: Bool = true
  ) throws -> PreparedUpload {
    let ext = fileURL.pathExtension.lowercased()
    let originalData = try Data(contentsOf: fileURL)

    guard allowFLAC,
          compressibleExtensions.contains(ext),
          originalData.count >= 1_024,
          let flacData = encodeToFLAC(fileURL: fileURL),
          !flacData.isEmpty,
          flacData.count < originalData.count else {
      return PreparedUpload(
        data: originalData,
        filename: fileURL.lastPathComponent,
        mimeType: originalMimeType,
        fileExtension: ext,
        originalByteCount: originalData.count,
        wasCompressed: false
      )
    }

    let baseName = fileURL.deletingPathExtension().lastPathComponent
    let flacFilename = baseName.isEmpty ? "audio.flac" : "\(baseName).flac"
    return PreparedUpload(
      data: flacData,
      filename: flacFilename,
      mimeType: "audio/flac",
      fileExtension: "flac",
      originalByteCount: originalData.count,
      wasCompressed: true
    )
  }

  /// Losslessly transcodes an audio file readable by `AVAudioFile` to FLAC bytes.
  static func encodeToFLAC(fileURL: URL) -> Data? {
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-upload-\(UUID().uuidString).flac")
    defer { try? FileManager.default.removeItem(at: tempURL) }

    do {
      let inputFile = try AVAudioFile(forReading: fileURL)
      let fileFormat = inputFile.fileFormat
      let processingFormat = inputFile.processingFormat
      guard inputFile.length > 0,
            fileFormat.sampleRate > 0,
            fileFormat.channelCount > 0 else {
        return nil
      }

      let rawBitDepth = (fileFormat.settings[AVLinearPCMBitDepthKey] as? NSNumber)?.intValue ?? 16
      let bitDepth: Int
      switch rawBitDepth {
      case 8, 16, 24:
        bitDepth = rawBitDepth
      default:
        // FLAC on CoreAudio supports 8/16/24-bit integer PCM; 16-bit preserves full 16-bit
        // capture fidelity and avoids 32-bit float rejection.
        bitDepth = 16
      }

      let flacSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatFLAC,
        AVSampleRateKey: fileFormat.sampleRate,
        AVNumberOfChannelsKey: Int(fileFormat.channelCount),
        AVLinearPCMBitDepthKey: bitDepth
      ]

      do {
        let outputFile = try AVAudioFile(
          forWriting: tempURL,
          settings: flacSettings,
          commonFormat: processingFormat.commonFormat,
          interleaved: processingFormat.isInterleaved
        )
        guard let buffer = AVAudioPCMBuffer(
          pcmFormat: processingFormat,
          frameCapacity: chunkFrameCount
        ) else {
          return nil
        }

        while inputFile.framePosition < inputFile.length {
          let remaining = inputFile.length - inputFile.framePosition
          let framesToRead = AVAudioFrameCount(min(Int64(chunkFrameCount), remaining))
          buffer.frameLength = 0
          try inputFile.read(into: buffer, frameCount: framesToRead)
          guard buffer.frameLength > 0 else { break }
          try outputFile.write(from: buffer)
        }
      }

      return try Data(contentsOf: tempURL)
    } catch {
      AppLog.dictation.log(
        "AudioUploadEncoder: FLAC encode skipped (\(error.localizedDescription, privacy: .public)); using original audio"
      )
      return nil
    }
  }
}
