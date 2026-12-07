import Foundation

/// Turns the app's single meter level (0...1, delivered at about 30 Hz) into the few
/// features the bar draws from: a fast envelope, a voiced gate, syllable onsets and
/// how long it has been quiet.
public struct LevelAnalyser {
  /// Fast attack, eased release. This is what the pen's stroke height follows.
  public private(set) var envelope: Double = 0
  /// Phrase-level loudness, used by the calm Reduce Motion line.
  public private(set) var slow: Double = 0
  /// True while there is speech, with hysteresis and a short hold so the gaps between
  /// syllables do not lift the pen but the gaps between words do.
  public private(set) var isVoiced = false
  /// Seconds since the gate last closed (0 while voiced).
  public private(set) var silence: Double = 0
  /// Whether any speech has been seen since `reset()`.
  public private(set) var everHeard = false

  private var held: Double = 0
  private var sinceSample: Double = 0
  private var lastSample: Double = 0
  private var pendingOnset: Double = 0
  private var belowFor: Double = 0
  /// A quicker follower just for the gate, so a pause between words lifts the pen
  /// while the slower envelope still gives strokes a soft decay.
  private var gate: Double = 0

  static let openThreshold = 0.05
  static let closeThreshold = 0.03
  static let hold = 0.05

  public init() {}

  public mutating func reset() { self = LevelAnalyser() }

  /// The latest meter reading. Safe to call at any cadence.
  public mutating func push(_ level: Double) {
    let value = clamp01(level)
    let rise = value - lastSample
    if rise > 0.09 && value > 0.12 { pendingOnset = max(pendingOnset, rise) }
    lastSample = value
    held = value
    sinceSample = 0
  }

  /// True when the last reading alone is enough to need animation frames.
  public var isAudible: Bool { held > Self.closeThreshold || envelope > 0.012 }

  /// Returns the strength of a syllable onset that landed in this step, or 0.
  @discardableResult
  public mutating func step(_ dt: Double) -> Double {
    sinceSample += dt
    // A meter that stops reporting reads as silence rather than a stuck level.
    if sinceSample > 0.12 { held *= exp(-dt / 0.05) }
    let tau = held > envelope ? 0.016 : 0.15
    envelope += (held - envelope) * (1 - exp(-dt / tau))
    if envelope < 0.0015 { envelope = 0 }
    let slowTau = held > slow ? 0.12 : 0.38
    slow += (held - slow) * (1 - exp(-dt / slowTau))
    if slow < 0.0015 { slow = 0 }

    gate += (held - gate) * (1 - exp(-dt / (held > gate ? 0.012 : 0.045)))
    if gate > Self.openThreshold {
      isVoiced = true
      everHeard = true
      belowFor = 0
    } else if gate < Self.closeThreshold {
      belowFor += dt
      if belowFor > Self.hold { isVoiced = false }
    }
    silence = isVoiced ? 0 : silence + dt

    let onset = pendingOnset
    pendingOnset = 0
    return onset
  }
}
