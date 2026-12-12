import Foundation
import AVFoundation
import OSLog

/// Simple, clean two-tone audio feedback for recording start/stop
final class SoundFeedback {
  private static let sampleRate: Double = 44100
  private static let toneDuration: Double = 0.06  // 60ms per tone - short and crisp
  private static let toneGap: Double = 0.01       // 10ms gap between tones
  private static let startBaseVolume: Float = 0.4  // Increased from 0.15 for better audibility
  private static let stopBaseVolume: Float = 0.5   // Increased from 0.25 for better audibility
  private static let chimeVolumeKey = "audio.chime.volume"
  private static var volumeScale: Float = {
    let defaults = AppConfig.defaults
    if defaults.object(forKey: chimeVolumeKey) == nil { return 1.0 }
    let stored = defaults.double(forKey: chimeVolumeKey)
    return clampScale(Float(stored))
  }()
  
  // Frequencies for the two tones
  private static let lowFreq: Double = 600   // Low tone (E5)
  private static let highFreq: Double = 800  // High tone (G#5)
  
  enum Chime {
    case start, stop
  }

  /// The two chimes as 16-bit mono WAV, synthesised once per process with their base volume
  /// built in. Playing one only rewinds a prepared player: no audio engine is started and no
  /// thread is blocked waiting for it to finish.
  static let startChimeWAV = makeTwoToneWAV(
    firstFreq: lowFreq, secondFreq: highFreq, volume: startBaseVolume
  )
  static let stopChimeWAV = makeTwoToneWAV(
    firstFreq: highFreq, secondFreq: lowFreq, volume: stopBaseVolume
  )

  @MainActor private static var players: [Chime: AVAudioPlayer] = [:]

  /// Play start sound: low → high (ascending)
  @MainActor
  static func playStart() {
    play(.start)
  }

  /// Play stop sound: high → low (descending)
  @MainActor
  static func playStop() {
    play(.stop)
  }

  /// The player volume for a chime at the current volume setting, or nil when it should stay
  /// silent (volume slider at zero).
  static func playbackVolume(for chime: Chime, scale: Float) -> Float? {
    let base = chime == .start ? startBaseVolume : stopBaseVolume
    let effective = max(0, min(1, base * scale))
    guard effective > 0.0001 else { return nil }
    // The base volume is already in the samples; the player applies only the user's scale.
    return clampScale(scale)
  }

  @MainActor
  @discardableResult
  static func play(_ chime: Chime) -> Bool {
    guard let volume = playbackVolume(for: chime, scale: volumeScale) else {
      AppLog.dictation.debug("Chime: muted (volumeScale=\(volumeScale))")
      return false
    }
    guard let player = player(for: chime) else { return false }
    player.volume = volume
    player.currentTime = 0
    let started = player.play()
    if !started { AppLog.dictation.error("Chime: playback did not start") }
    return started
  }

  @MainActor
  private static func player(for chime: Chime) -> AVAudioPlayer? {
    if let player = players[chime] { return player }
    do {
      let player = try AVAudioPlayer(data: chime == .start ? startChimeWAV : stopChimeWAV)
      player.prepareToPlay()
      players[chime] = player
      return player
    } catch {
      AppLog.dictation.error("Chime: could not create player: \(error.localizedDescription)")
      return nil
    }
  }

  static func setVolumeScale(_ scale: Double) {
    let clamped = clampScale(Float(scale))
    volumeScale = clamped
    AppConfig.defaults.set(Double(clamped), forKey: chimeVolumeKey)
  }

  static func currentVolumeScale() -> Double {
    Double(volumeScale)
  }

  @inline(__always)
  private static func clampScale(_ value: Float) -> Float {
    Float(max(0.0, min(1.0, value)))
  }
  
  /// The two tones and the gap between them as samples in -1...1.
  static func twoToneSamples(firstFreq: Double, secondFreq: Double, volume: Float) -> [Float] {
    let toneSamples = Int(toneDuration * sampleRate)
    let gapSamples = Int(toneGap * sampleRate)
    func tone(_ freq: Double) -> [Float] {
      (0..<toneSamples).map { i in
        let t = Double(i) / sampleRate
        let envelope = envelopeFactor(sample: i, totalSamples: toneSamples)
        return Float(sin(2.0 * .pi * freq * t) * envelope * Double(volume))
      }
    }
    return tone(firstFreq) + [Float](repeating: 0, count: gapSamples) + tone(secondFreq)
  }

  static func makeTwoToneWAV(firstFreq: Double, secondFreq: Double, volume: Float) -> Data {
    wavData(
      samples: twoToneSamples(firstFreq: firstFreq, secondFreq: secondFreq, volume: volume),
      sampleRate: Int(sampleRate)
    )
  }

  /// A canonical 44-byte-header PCM WAV file: mono, 16-bit little-endian.
  static func wavData(samples: [Float], sampleRate: Int) -> Data {
    let bytesPerSample = 2
    let dataSize = samples.count * bytesPerSample
    var data = Data(capacity: 44 + dataSize)
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36 + dataSize))
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8))
    append(UInt32(16))                                   // fmt chunk size
    append(UInt16(1))                                    // PCM
    append(UInt16(1))                                    // mono
    append(UInt32(sampleRate))
    append(UInt32(sampleRate * bytesPerSample))          // byte rate
    append(UInt16(bytesPerSample))                       // block align
    append(UInt16(16))                                   // bits per sample
    data.append(contentsOf: Array("data".utf8))
    append(UInt32(dataSize))
    for sample in samples {
      append(Int16((max(-1, min(1, sample)) * Float(Int16.max)).rounded()))
    }
    return data
  }

  /// Simple fade in/out envelope to avoid clicks and make sound smooth
  private static func envelopeFactor(sample: Int, totalSamples: Int) -> Double {
    let fadeLength = min(totalSamples / 8, Int(0.005 * sampleRate)) // 5ms fade or 1/8 of tone
    
    if sample < fadeLength {
      // Fade in
      return Double(sample) / Double(fadeLength)
    } else if sample > totalSamples - fadeLength {
      // Fade out
      return Double(totalSamples - sample) / Double(fadeLength)
    } else {
      // Full volume
      return 1.0
    }
  }
}
