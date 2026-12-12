import AVFoundation
import FluidAudio
import Foundation

/// Reads an audio file as 16 kHz mono Float32, the input Qwen3-ASR expects.
enum QwenAudioDecoder {
  static func decode16kMonoFloat(from url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard file.length > 0 else { throw QwenASRError.emptyAudio }
    // The dictation backup is already 16 kHz mono: read it as is, from the file just opened.
    if let samples = Mono16kAudioFileReader.samples(from: file) { return samples }
    do {
      // `.fast` is the resampler the previous hand-written decoder used (bit-identical output).
      return try AudioConverter(resamplerQuality: .fast).resampleAudioFile(url)
    } catch AudioConverterError.conversionFailed(let underlying) {
      throw underlying ?? QwenASRError.decodeFailed
    } catch is AudioConverterError {
      throw QwenASRError.decodeFailed
    }
  }
}
