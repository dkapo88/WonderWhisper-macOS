import Foundation
import Accelerate

/// Decides when a dictation's microphone is really delivering audio, so the start chime plays
/// then and not before. A wired or built-in mic counts from its first buffer. A Bluetooth headset
/// streams near-digital silence for up to a second or so while it switches to call mode, so it
/// counts from the first buffer at room-noise level, with a cap so a dead-quiet room still hears
/// the chime. The gate only times the chime; recording has already started.
struct DictationFirstAudioGate {
  /// Above the headset's profile-switch silence, below any real room.
  static let bluetoothFloorDBFS: Float = -70
  static let bluetoothCap: TimeInterval = 2.5

  let waitsForSignal: Bool
  private(set) var isOpen = false

  init(waitsForSignal: Bool) {
    self.waitsForSignal = waitsForSignal
  }

  /// Feeds one buffer's RMS level (`nil` for a timer tick with no buffer). True exactly once,
  /// when the gate opens.
  mutating func observe(rmsDBFS: Float?, secondsSinceStart: TimeInterval) -> Bool {
    guard !isOpen else { return false }
    let heard = rmsDBFS.map { !waitsForSignal || $0 >= Self.bluetoothFloorDBFS } ?? false
    guard heard || secondsSinceStart >= Self.bluetoothCap else { return false }
    isOpen = true
    return true
  }

  /// RMS level of samples in dBFS (full scale 1.0); -160 for silence or no samples.
  static func rmsDBFS(_ samples: UnsafeBufferPointer<Float>) -> Float {
    guard let base = samples.baseAddress, !samples.isEmpty else { return -160 }
    var meanSquare: Float = 0
    vDSP_measqv(base, 1, &meanSquare, vDSP_Length(samples.count))
    guard meanSquare > 0, meanSquare.isFinite else { return -160 }
    return max(-160, 10 * log10(meanSquare))
  }
}
