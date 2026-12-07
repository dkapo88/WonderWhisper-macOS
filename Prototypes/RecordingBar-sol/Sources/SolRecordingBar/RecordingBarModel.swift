import Foundation

public enum RecordingBarState: Int, CaseIterable, Sendable {
  case hidden
  case recording
  case paused
  case processing
  case done
  case error
  case cancelled

  public var hasRecordingControls: Bool { self == .recording || self == .paused }
}

/// Presentation timing is driven by a monotonic clock. A host owns the dictation
/// lifecycle and can publish a new state at any point, including during dismissal.
public struct RecordingBarModel {
  package static let levelGate: Float = 0.018

  public private(set) var state: RecordingBarState = .hidden
  public var reduceMotion: Bool

  package private(set) var time: TimeInterval
  private var visibility = Spring()
  private var stages = RecordingBarState.allCases.map { _ in Spring() }
  private var captureStarted: TimeInterval?
  private var captured: TimeInterval = 0
  private var lastInput = -Double.infinity
  private var lastSpeech = -Double.infinity
  private var input = 0.0
  private var peak = 0.0
  private var envelope = 0.0
  private var average = 0.0
  private var history = EnvelopeHistory()

  public init(at time: TimeInterval = 0, reduceMotion: Bool = false) {
    self.time = time
    self.reduceMotion = reduceMotion
  }

  public mutating func setState(_ next: RecordingBarState, at now: TimeInterval) {
    guard next != state else { return }
    advance(to: now)

    if let start = captureStarted {
      captured += time - start
      captureStarted = nil
    }
    if next == .recording {
      if state != .paused {
        captured = 0
        history = EnvelopeHistory()
        envelope = 0
        average = 0
        lastSpeech = -.infinity
      }
      captureStarted = time
    } else if next == .paused && state != .recording {
      captured = 0
    }

    input = 0
    peak = 0
    lastInput = -.infinity
    state = next
    visibility.target = next == .hidden ? 0 : 1
    guard next != .hidden else { return }
    let wasInvisible = visibility.value == 0
    for stage in RecordingBarState.allCases {
      let destination = stage == next ? 1.0 : 0.0
      if wasInvisible {
        stages[stage.rawValue] = Spring(value: destination, target: destination)
      } else {
        stages[stage.rawValue].target = destination
      }
    }
  }

  /// Preserve short peaks between display frames. The recorder supplies a normalized
  /// level, typically at 30 Hz, with a different cadence for streaming providers.
  public mutating func receiveLevel(_ level: Float, at now: TimeInterval) {
    guard state == .recording else { return }
    let normalized = level.isFinite ? Double(min(1, max(0, level))) : 0
    let gate = Double(Self.levelGate)
    input = max(0, (normalized - gate) / (1 - gate))
    lastInput = max(time, now)
    guard input > 0 else { return }
    peak = max(peak, input)
    lastSpeech = lastInput
  }

  public mutating func advance(to now: TimeInterval) {
    guard now > time else { return }
    let elapsed = now - time
    time = now
    visibility.step(elapsed, reduceMotion: reduceMotion)
    for index in stages.indices where stages[index].moving {
      stages[index].step(elapsed, reduceMotion: reduceMotion)
    }

    let target = state == .recording && now - lastInput < 0.088 ? sqrt(max(input, peak)) : 0
    peak = 0
    let attackOrDecay = target > envelope ? 0.019 : 0.071
    envelope += (target - envelope) * (1 - exp(-elapsed / attackOrDecay))
    average += (target - average) * (1 - exp(-elapsed / 0.115))
    if envelope < 0.002 { envelope = 0 }
    if average < 0.002 { average = 0 }
    if envelope > 0 || now - lastSpeech < 0.8 {
      history.append(at: now, energy: envelope, onset: max(0, envelope - average))
    }
  }

  public func elapsed(at now: TimeInterval) -> TimeInterval {
    captured + (captureStarted.map { max(0, now - $0) } ?? 0)
  }

  public var isSpeaking: Bool { state == .recording && envelope > 0.035 }

  /// Silence needs no display link. Elapsed time can be redrawn once a second.
  public var needsFrames: Bool {
    if visibility.moving { return true }
    if state == .hidden { return false }
    return stages.contains(where: \.moving)
      || (state == .processing && !reduceMotion)
      || hasRibbonMotion
  }

  package var presence: Double { visibility.value }
  package var opacity: Double { min(1, max(0, presence) * 1.45) }
  package var energy: Double { envelope }
  package var hasRibbonMotion: Bool { time - lastSpeech < 0.8 || envelope > 0 }

  package func progress(_ state: RecordingBarState) -> Double {
    min(1, max(0, stages[state.rawValue].value))
  }

  package func ribbonSample(at fraction: Double) -> (energy: Double, onset: Double) {
    history.sample(at: time - (1 - fraction) * 0.43)
  }

  package func elapsedLabel(at now: TimeInterval) -> String {
    let seconds = Int(elapsed(at: now))
    if seconds < 3_600 { return String(format: "%02d:%02d", seconds / 60, seconds % 60) }
    return String(format: "%dh%02d", seconds / 3_600, seconds / 60 % 60)
  }
}

private struct Spring {
  var value = 0.0
  var target = 0.0
  var velocity = 0.0

  var moving: Bool { value != target || velocity != 0 }

  mutating func step(_ dt: TimeInterval, reduceMotion: Bool) {
    guard moving else { return }
    if reduceMotion {
      value = target + (value - target) * exp(-dt / 0.024)
      velocity = 0
    } else {
      // Unit mass, stiffness 320, damping 28. Closed form retains velocity on retarget.
      let decay = 14.0
      let frequency = sqrt(320 - decay * decay)
      let offset = value - target
      let phase = frequency * dt
      let companion = (velocity + decay * offset) / frequency
      let amplitude = offset * cos(phase) + companion * sin(phase)
      let attenuation = exp(-decay * dt)
      value = target + attenuation * amplitude
      velocity = attenuation * (
        frequency * (companion * cos(phase) - offset * sin(phase)) - decay * amplitude
      )
    }
    if abs(value - target) < 0.001 && abs(velocity) < 0.015 {
      value = target
      velocity = 0
    }
  }
}

private struct EnvelopeHistory {
  private struct Sample {
    var time = -Double.infinity
    var energy = 0.0
    var onset = 0.0
  }

  // Covers the entire trail at 120 Hz with spare capacity.
  private var samples = Array(repeating: Sample(), count: 96)
  private var next = 0
  private var count = 0

  mutating func append(at time: TimeInterval, energy: Double, onset: Double) {
    samples[next] = Sample(time: time, energy: energy, onset: onset)
    next = (next + 1) % samples.count
    count = min(count + 1, samples.count)
  }

  func sample(at time: TimeInterval) -> (Double, Double) {
    guard count > 0 else { return (0, 0) }
    var newer = samples[(next + samples.count - 1) % samples.count]
    guard time < newer.time else { return (newer.energy, newer.onset) }
    for offset in 2..<(count + 1) {
      let older = samples[(next + samples.count - offset) % samples.count]
      if time >= older.time {
        let blend = (time - older.time) / (newer.time - older.time)
        return (
          older.energy + (newer.energy - older.energy) * blend,
          older.onset + (newer.onset - older.onset) * blend
        )
      }
      newer = older
    }
    return (0, 0)
  }
}
