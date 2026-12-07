import Foundation

/// A stand-in for the app's meter: a speech-shaped level in 0...1, built from
/// syllables grouped into words and phrases. No microphone is involved.
///
/// Levels are in the same domain as the app's meter curve, where a whisper sits near
/// 0.1, ordinary dictation at 0.3 to 0.55 and a raised voice above 0.8.
struct SyntheticSpeech {
  struct Phrase {
    var start: Double
    var duration: Double
    var loudness: Double
    var pace: Double = 1
  }

  private struct Syllable {
    var start: Double
    var attack: Double
    var hold: Double
    var decay: Double
    var peak: Double
    var end: Double
  }

  private var syllables: [Syllable] = []

  init(phrases: [Phrase], seed: UInt64 = 7) {
    var state = seed
    func unit() -> Double {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    for phrase in phrases {
      var t = phrase.start
      let end = phrase.start + phrase.duration
      while t < end - 0.08 {
        let roll = unit()
        let count = roll < 0.35 ? 1 : (roll < 0.75 ? 2 : (roll < 0.93 ? 3 : 4))
        for index in 0..<count where t < end - 0.06 {
          let length = (0.12 + 0.09 * unit()) / phrase.pace
          let stress = index == 0 ? 1.12 : 0.86
          let peak = min(1, phrase.loudness * stress * (0.72 + 0.5 * unit()))
          syllables.append(Syllable(
            start: t,
            attack: 0.016 + 0.012 * unit(),
            hold: length * 0.3,
            decay: length * 0.34,
            peak: peak,
            end: t + length * 1.9
          ))
          t += length * 0.86
        }
        // Mostly a real gap between words; now and then they run together.
        t += (unit() < 0.22 ? 0.05 : 0.17 + 0.16 * unit()) / phrase.pace
      }
    }
  }

  func level(at time: Double) -> Double {
    var value = 0.0
    for syllable in syllables where time >= syllable.start && time < syllable.end {
      let tau = time - syllable.start
      let shape: Double
      if tau < syllable.attack {
        let s = sin(Double.pi / 2 * tau / syllable.attack)
        shape = s * s
      } else if tau < syllable.attack + syllable.hold {
        shape = 1 - 0.08 * sin((tau - syllable.attack) * 60)
      } else {
        shape = exp(-(tau - syllable.attack - syllable.hold) / syllable.decay)
      }
      value = max(value, syllable.peak * shape)
    }
    return value
  }

  /// The meter the app has: the loudest reading over each 1/30 s, floored like the
  /// app's curve so room noise reads as zero.
  func meter(at time: Double) -> Float {
    var peak = 0.0
    for step in 0..<4 {
      peak = max(peak, level(at: time - Double(step) / 120))
    }
    return peak < 0.02 ? 0 : Float(peak)
  }
}
