import Foundation
import RecordingBar

/// Deterministic speech-like level, shaped like the app's meter output (0...1, already
/// perceptually boosted). Syllables have real attacks, vowel holds and releases; words are
/// grouped with short gaps; phrases are separated by pauses.
struct SyntheticVoice {
  struct Syllable { var start, attack, hold, release, peak: Double }

  /// Speech starting at absolute time `at` for `seconds`, at a `loudness`
  /// (0.15 whisper, 0.55 normal, 0.95 shout). Silence everywhere else.
  struct Part {
    var at, seconds, loudness: Double
    var rate = 1.0
  }

  private(set) var syllables: [Syllable] = []
  private(set) var duration: Double = 0
  private var rng = Rng(seed: 7)

  init(_ parts: [Part]) {
    for p in parts {
      duration = max(duration, speak(from: p.at, until: p.at + p.seconds, loud: p.loudness,
                                     rate: p.rate))
    }
  }

  private mutating func speak(from start: Double, until end: Double, loud: Double, rate: Double)
    -> Double {
    var t = start
    while t < end - 0.3 {
      let syllablesInWord = 1 + Int(rng.unit() * 3)
      for s in 0..<syllablesInWord {
        // Stressed syllables are louder and longer.
        let stress = s == 0 ? 1.0 : 0.72 + 0.2 * rng.unit()
        let attack = (0.02 + 0.03 * rng.unit()) / rate
        let hold = (0.07 + 0.13 * rng.unit()) * (0.8 + 0.4 * stress) / rate
        let release = (0.05 + 0.08 * rng.unit()) / rate
        let peak = min(1, loud * stress * (0.82 + 0.3 * rng.unit()))
        syllables.append(Syllable(start: t, attack: attack, hold: hold, release: release, peak: peak))
        t += attack + hold + release * 0.45
      }
      // Gap between words; now and then a longer breath.
      t += (0.04 + 0.12 * rng.unit()) / rate
      if rng.unit() < 0.12 { t += 0.18 }
    }
    return t
  }

  /// Instantaneous envelope at time t.
  func envelope(_ t: Double) -> Double {
    var v = 0.0
    for s in syllables where t >= s.start && t < s.start + s.attack + s.hold + s.release * 4 {
      let local = t - s.start
      var e: Double
      if local < s.attack {
        e = local / s.attack
      } else if local < s.attack + s.hold {
        // Vowel: slight sag plus a glottal flutter.
        let h = (local - s.attack) / s.hold
        e = 1 - 0.25 * h + 0.06 * sin(local * 2 * .pi * 7)
      } else {
        e = 0.75 * exp(-(local - s.attack - s.hold) / s.release)
      }
      v = max(v, e * s.peak)
    }
    // Room tone below the app's noise gate.
    let floor = 0.008 + 0.006 * (0.5 + 0.5 * sin(t * 13.1) * sin(t * 3.7))
    return max(v, floor)
  }

  /// What the app's meter would publish at time t for a buffer of length `window`:
  /// a mix of mean and peak over the window, like `MeetingAudioMeter.level(rms:peak:)`.
  func meter(_ t: Double, window: Double) -> Float {
    var sum = 0.0, peak = 0.0
    let n = 6
    for i in 0..<n {
      let v = envelope(t - window * Double(i) / Double(n))
      sum += v
      peak = max(peak, v)
    }
    return Float(min(1, (sum / Double(n)) * 0.7 + peak * 0.3))
  }
}

struct Rng {
  private var state: UInt64
  init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }
  mutating func unit() -> Double {
    state &+= 0x9E3779B97F4A7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
  }
}

/// A scripted life cycle: state changes, a voice track, and captions for the videos.
struct Script {
  var duration: Double
  var states: [(Double, RecordingBarState)]
  var voice: SyntheticVoice
  var captions: [(Double, String)]
  var device: String? = "AirPods Pro"

  func caption(at t: Double) -> String {
    captions.last(where: { $0.0 <= t })?.1 ?? ""
  }

  /// The full life cycle: speech with pauses, a shout, a whisper, processing, done; then a
  /// silent start (no-input hint) that gets cancelled; then a failed transcription.
  static let hero: Script = {
    let voice = SyntheticVoice([
      .init(at: 1.65, seconds: 2.9, loudness: 0.55),
      .init(at: 5.3, seconds: 1.0, loudness: 0.97, rate: 0.85),   // shout
      .init(at: 7.0, seconds: 2.1, loudness: 0.17, rate: 0.9),    // whisper
      .init(at: 9.8, seconds: 2.5, loudness: 0.6),
      .init(at: 19.8, seconds: 1.15, loudness: 0.5),              // clears the hint
      .init(at: 22.4, seconds: 1.6, loudness: 0.55),
    ])
    return Script(
      duration: 28.6,
      states: [
        (0.4, .listening), (12.55, .processing), (14.05, .done),
        (15.9, .listening), (21.0, .cancelled),
        (21.9, .listening), (24.15, .processing), (25.45, .error("Transcription failed")),
      ],
      voice: voice,
      captions: [
        (0, ""), (0.4, "appear"), (0.9, "listening · silence"), (1.65, "speaking"),
        (4.6, "pause"), (5.3, "loud burst"), (6.4, "pause"), (7.0, "whisper"),
        (9.2, "pause"), (9.8, "speaking"), (10.4, "speaking · timer appears at 10 s"),
        (12.55, "stop → transcribing"), (14.05, "done"), (15.1, "dismiss"),
        (15.9, "appear · new dictation"), (18.4, "no sound for 2.5 s → input hint"),
        (19.8, "speaking clears the hint"), (21.0, "cancel"), (21.9, "appear · third dictation"),
        (24.15, "transcribing"), (25.45, "error"), (28.05, "dismiss"),
      ]
    )
  }()

  /// Short cycle for the appearance × wallpaper montage.
  static let short: Script = {
    let voice = SyntheticVoice([
      .init(at: 0.9, seconds: 2.0, loudness: 0.55),
      .init(at: 3.3, seconds: 0.9, loudness: 0.95, rate: 0.85),
      .init(at: 4.6, seconds: 1.2, loudness: 0.2),
    ])
    return Script(
      duration: 9.6,
      states: [(0.3, .listening), (6.0, .processing), (7.4, .done)],
      voice: voice,
      captions: [(0, "")]
    )
  }()

  /// Pause exists only in this prototype (the app has no pause today).
  static let paused: Script = {
    let voice = SyntheticVoice([.init(at: 0.6, seconds: 1.5, loudness: 0.5)])
    return Script(duration: 4, states: [(0.2, .listening), (2.3, .paused)], voice: voice,
                  captions: [(0, "")])
  }()
}

/// Replays a script into a model at a fixed frame rate, with the meter at `meterHz`.
struct ScriptPlayer {
  let script: Script
  let model: RecordingBarModel
  let meterHz: Double
  private var nextState = 0
  private var nextMeter = 0.0
  private(set) var t = 0.0

  init(script: Script, model: RecordingBarModel, meterHz: Double = 30) {
    self.script = script
    self.model = model
    self.meterHz = meterHz
    model.inputDeviceName = script.device
  }

  mutating func advance(to time: Double, step: Double = 1.0 / 120) {
    while t < time - 1e-9 {
      let dt = min(step, time - t)
      t += dt
      while nextState < script.states.count && script.states[nextState].0 <= t {
        model.setState(script.states[nextState].1)
        nextState += 1
      }
      while nextMeter <= t {
        model.ingestLevel(script.voice.meter(nextMeter, window: 1 / meterHz))
        nextMeter += 1 / meterHz
      }
      model.step(dt)
    }
  }
}
