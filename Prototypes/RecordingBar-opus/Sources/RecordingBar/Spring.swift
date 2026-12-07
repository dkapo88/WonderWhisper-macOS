import Foundation

/// A damped spring that keeps its own position and velocity, so retargeting mid-flight never
/// pops: the new target simply bends the existing motion. Parameterised like SwiftUI's
/// `.spring(response:dampingFraction:)` so values translate one to one.
public struct Spring {
  public var value: Double
  public var velocity: Double = 0
  public var target: Double
  public var response: Double
  public var damping: Double
  /// A target that takes effect after a delay (used for staggered choreography). Any later
  /// `set` cancels it, which is what makes every transition interruptible.
  private var pending: (target: Double, delay: Double)?

  public init(_ value: Double, response: Double = 0.4, damping: Double = 0.85) {
    self.value = value
    self.target = value
    self.response = response
    self.damping = damping
  }

  public mutating func set(
    _ target: Double, response: Double? = nil, damping: Double? = nil, delay: Double = 0
  ) {
    if let response { self.response = response }
    if let damping { self.damping = damping }
    if delay > 0 {
      pending = (target, delay)
    } else {
      pending = nil
      self.target = target
    }
  }

  /// Jump without animation (Reduce Motion, or seeding a start pose).
  public mutating func snap(_ value: Double) {
    pending = nil
    self.value = value
    self.target = value
    velocity = 0
  }

  public mutating func kick(_ velocity: Double) { self.velocity += velocity }

  public var isSettled: Bool {
    pending == nil && abs(value - target) < 0.0005 && abs(velocity) < 0.001
  }

  public mutating func step(_ dt: Double) {
    if var p = pending {
      p.delay -= dt
      if p.delay <= 0 { target = p.target; pending = nil } else { pending = p }
    }
    if isSettled { value = target; velocity = 0; return }
    let omega = 2 * Double.pi / max(0.01, response)
    let k = omega * omega
    let c = 2 * damping * omega
    // Semi-implicit Euler, sub-stepped so stiff springs stay stable at 30 Hz too.
    let steps = max(1, Int((dt / (1.0 / 480.0)).rounded(.up)))
    let h = dt / Double(steps)
    for _ in 0..<steps {
      let accel = -k * (value - target) - c * velocity
      velocity += accel * h
      value += velocity * h
    }
  }
}

/// Exponential smoothing with separate rise and fall time constants, frame-rate independent.
struct Follower {
  var value: Double = 0
  var attack: Double
  var release: Double

  mutating func step(toward input: Double, dt: Double) {
    let tau = input > value ? attack : release
    value += (input - value) * (1 - exp(-dt / max(0.001, tau)))
  }
}
