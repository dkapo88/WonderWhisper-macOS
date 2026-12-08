import Foundation

/// One lowered output: its volume before dictation and how far it is lowered now. Ramps scale
/// every channel by the same factor, so a left/right balance survives. Not thread-safe:
/// `SystemAudioController` drives it on its serial queue.
final class OutputDuck {
  /// `userChanged`: the volume was set by someone else mid-ramp; the ramp stopped there.
  /// `interrupted` also covers an output that refused every write, so its state is kept.
  enum RampResult: Equatable { case done, interrupted, failed, userChanged }

  static let lowerDuration: TimeInterval = 0.12
  static let restoreDuration: TimeInterval = 1.0
  static let tick: TimeInterval = 0.016
  /// Some devices read back a written volume late or rounded; until this has passed after a
  /// write, a different reading is not taken as the user's own change.
  static let settle: TimeInterval = 0.5
  static let tolerance: Float = 0.002

  let control: OutputVolumeControl
  let originals: [Float]
  private(set) var factor: Float = 1
  private var expected: [Float]
  private var lastWriteAt: TimeInterval
  /// The factors the last ramp moved between: a late readback lies inside them.
  private var rampSpan: ClosedRange<Float> = 1...1
  private let now: () -> TimeInterval
  private let sleep: (TimeInterval) -> Void

  /// Nil when the output's volume cannot be read.
  init?(
    control: OutputVolumeControl,
    now: @escaping () -> TimeInterval,
    sleep: @escaping (TimeInterval) -> Void
  ) {
    guard let originals = control.read(), !originals.isEmpty else { return nil }
    self.control = control
    self.originals = originals
    self.expected = originals
    self.now = now
    self.sleep = sleep
    lastWriteAt = now()
  }

  /// The volume no longer reads as what was last written: the user changed it, so it must not
  /// be overwritten. Until a write has settled, a device may still report a value from earlier
  /// in the ramp, so only a reading outside the ramp's range (plus rounding) counts.
  /// A failed read is not evidence of a change, so the original volume is kept for restoring.
  func userChanged() -> Bool {
    guard let current = control.read(), current.count == expected.count else { return false }
    guard now() - lastWriteAt >= Self.settle else { return outsideRamp(current) }
    return zip(current, expected).contains { abs($0 - $1) > Self.tolerance }
  }

  private func outsideRamp(_ current: [Float]) -> Bool {
    zip(current, originals).contains { value, original in
      value < original * rampSpan.lowerBound - Self.roundingTolerance
        || value > original * rampSpan.upperBound + Self.roundingTolerance
    }
  }

  /// Once a write has settled, takes the device's own reading as the reference when it is only
  /// the device rounding (within `roundingTolerance`), so that is not mistaken for a manual
  /// change; a bigger difference is the user's and stays detectable. One read, no polling.
  func noteSettledReading() {
    guard now() - lastWriteAt >= Self.settle, let current = control.read(),
          current.count == expected.count,
          zip(current, expected).allSatisfy({ abs($0 - $1) <= Self.roundingTolerance }) else {
      return
    }
    expected = current
  }

  /// Half of a coarse 1/16 volume step, the most a rounding device moves a written value.
  static let roundingTolerance: Float = 0.035

  /// Eases the factor to `target` (smoothstep) in 16 ms steps, stopping early when
  /// `shouldContinue` turns false or the user sets the volume outside the ramp's range. A failed
  /// write puts every channel back to its original value.
  func ramp(
    to target: Float, over duration: TimeInterval, shouldContinue: () -> Bool
  ) -> RampResult {
    let start = factor
    let end: Float = control.isStepped ? (target >= 1 ? 1 : 0) : target
    rampSpan = min(start, end)...max(start, end)
    let steps = control.isStepped ? 1 : max(1, Int((duration / Self.tick).rounded(.up)))
    for step in 1...steps {
      guard shouldContinue() else { return .interrupted }
      if step > 1, let current = control.read(), current.count == originals.count,
         outsideRamp(current) {
        return .userChanged
      }
      let t = Float(step) / Float(steps)
      // A mute switch is either off or on.
      let next = control.isStepped ? end : start + (end - start) * t * t * (3 - 2 * t)
      let values = originals.map { $0 * next }
      guard control.write(values) else {
        // If even the rollback fails, keep the originals so a later start, stop or quit retries.
        guard control.write(originals) else { return .interrupted }
        factor = 1
        return .failed
      }
      factor = next
      expected = values
      lastWriteAt = now()
      if step < steps { sleep(Self.tick) }
    }
    return .done
  }

  /// Puts the original volume straight back unless the user changed it. False when the output
  /// refused the write, so the caller can keep this duck and retry.
  @discardableResult
  func restoreAtOnce() -> Bool {
    guard !userChanged() else { return true }
    guard control.write(originals) else { return false }
    factor = 1
    return true
  }
}
