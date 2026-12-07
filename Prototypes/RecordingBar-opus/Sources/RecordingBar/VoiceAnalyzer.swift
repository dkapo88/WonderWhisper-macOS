import Foundation

/// Turns the single meter level the app publishes (0...1, 10–30 Hz) into the few signals the
/// string needs: a smooth envelope, a slow loudness average, onsets (syllable attacks) and a
/// speaking flag with hysteresis. Everything is derived from level alone.
struct VoiceAnalyzer {
  static let noiseGate = 0.02
  static let speakingOn = 0.07
  static let speakingOff = 0.035

  /// Fast envelope: tracks syllables. Release is long enough to bridge a 10 Hz meter.
  private(set) var envelope = Follower(attack: 0.035, release: 0.16)
  /// Slow loudness: drives colour temperature so hue does not flicker per syllable.
  private(set) var loudness = Follower(attack: 0.25, release: 0.9)
  private(set) var isSpeaking = false
  private(set) var silentFor: Double = 0
  private(set) var heardVoice = false

  private var latest = 0.0
  private var previous = 0.0
  private var sinceSample = 0.0
  private var sinceOnset = 1.0
  private var pendingOnset = 0.0

  var env: Double { envelope.value }
  var loud: Double { loudness.value }

  mutating func reset() { self = VoiceAnalyzer() }

  /// Feed one meter reading. Rises between consecutive readings become onsets.
  mutating func ingest(_ raw: Double) {
    let level = raw < Self.noiseGate ? 0 : min(1, raw)
    let rise = level - previous
    // Plucks need a real attack, not meter jitter, and at most ~12 per second.
    if rise > 0.07, sinceOnset > 0.08 {
      pendingOnset = max(pendingOnset, min(1, rise * 1.4 + level * 0.35))
      sinceOnset = 0
    }
    previous = level
    latest = level
    sinceSample = 0
  }

  /// Returns the onset strength accumulated since the last step (0 if none).
  mutating func step(_ dt: Double) -> Double {
    sinceSample += dt
    sinceOnset += dt
    // A meter that stops reporting must read as silence, not as a frozen level.
    if sinceSample > 0.2 { latest *= exp(-dt / 0.12) }
    envelope.step(toward: latest, dt: dt)
    loudness.step(toward: latest, dt: dt)
    let e = envelope.value
    if isSpeaking {
      if e < Self.speakingOff { isSpeaking = false }
    } else if e > Self.speakingOn {
      isSpeaking = true
      heardVoice = true
    }
    silentFor = isSpeaking ? 0 : silentFor + dt
    let onset = pendingOnset
    pendingOnset = 0
    return onset
  }
}

/// The visualiser's physics: an ideal string pinned at both ends, simulated as a handful of
/// harmonic modes. Onsets pluck it, a sustained voice bows it, and the dampers close when the
/// voice stops so pauses read as stillness. Displacement is in "string heights" (±1 ≈ full).
struct StringField {
  static let modeCount = 6
  /// Fundamental in Hz. Slow enough to read as a string, fast enough to feel alive.
  static let fundamental = 2.9

  private(set) var amplitude = [Double](repeating: 0, count: modeCount)
  private var velocity = [Double](repeating: 0, count: modeCount)
  private var bowPhase: [Double] = [0.3, 1.9, 4.1, 2.6, 5.2, 0.9]
  private var rng = SplitMix(seed: 0x5EED)
  private var nextPluckAt = 0.5

  static func omega(_ k: Int) -> Double {
    let n = Double(k + 1)
    // A touch of inharmonicity keeps overtones from locking into a mechanical pattern.
    return 2 * .pi * fundamental * n * (1 + 0.015 * n * n)
  }

  var energy: Double {
    var e = 0.0
    for k in 0..<Self.modeCount {
      let w = Self.omega(k)
      e += amplitude[k] * amplitude[k] + (velocity[k] / w) * (velocity[k] / w)
    }
    return e
  }

  var isAtRest: Bool { energy < 1e-7 }

  mutating func reset() {
    for k in 0..<Self.modeCount { amplitude[k] = 0; velocity[k] = 0 }
  }

  /// Pluck at `position` (0...1 along the string). Near the middle excites the fundamental,
  /// near the ends excites brighter overtones: loud attacks land central, soft ones wander.
  mutating func pluck(strength: Double, loudness: Double) {
    let spread = 0.32 * (1 - 0.6 * loudness)
    var p = nextPluckAt
    p = min(0.85, max(0.15, p))
    nextPluckAt = 0.5 + (rng.unit() * 2 - 1) * spread
    for k in 0..<Self.modeCount {
      let n = Double(k + 1)
      let shape = sin(n * .pi * p) / pow(n, 1.15)
      // Alternate direction so consecutive syllables do not stack the same way.
      velocity[k] += strength * shape * Self.omega(k) * (rng.unit() > 0.5 ? 1 : -1) * 1.25
    }
  }

  mutating func step(_ dt: Double, drive: Double, speaking: Bool) {
    // Dampers: long ring while talking, short when the voice stops.
    let tau = speaking ? 0.62 : 0.24
    let bowGain: [Double] = [0.85, 0.6, 0.48, 0.26, 0.15, 0.1]
    let steps = max(1, Int((dt / (1.0 / 480.0)).rounded(.up)))
    let h = dt / Double(steps)
    for k in 0..<Self.modeCount {
      let w = Self.omega(k)
      let decay = 2 / (tau / pow(Double(k + 1), 0.55))
      // Bowing: resonant drive whose phase wanders, so vowels swell organically
      // instead of humming like a sine generator.
      bowPhase[k] += (rng.unit() - 0.5) * 2.4 * sqrt(dt)
      var a = amplitude[k]
      var v = velocity[k]
      for _ in 0..<steps {
        bowPhase[k] += w * h
        let force = drive * 95 * bowGain[k] * sin(bowPhase[k])
        let accel = -w * w * a - decay * v + force
        v += accel * h
        a += v * h
      }
      amplitude[k] = a
      velocity[k] = v
    }
    if !speaking && energy < 1e-7 { reset() }
  }

  /// Displacement at `u` in 0...1, soft-limited so loud bursts saturate gracefully.
  func displacement(at u: Double) -> Double {
    var y = 0.0
    for k in 0..<Self.modeCount {
      y += amplitude[k] * sin(Double(k + 1) * .pi * u)
    }
    return tanh(y)
  }
}

/// Small deterministic RNG so offscreen renders are repeatable frame for frame.
struct SplitMix {
  private var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E3779B97F4A7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    return z ^ (z >> 31)
  }
  mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
