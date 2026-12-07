import Foundation

/// A damped spring advanced with its closed-form solution.
///
/// It is stable at any frame rate, and retargeting mid-flight keeps both value and
/// velocity, which is what lets every state of the bar interrupt every other one
/// without a pop.
public struct Spring {
  public var value: Double
  public var velocity: Double = 0
  public var target: Double
  /// Period-like stiffness in seconds, as in SwiftUI's `spring(response:dampingFraction:)`.
  public var response: Double
  /// 1 is critically damped; below 1 overshoots.
  public var damping: Double

  public init(_ value: Double, response: Double = 0.4, damping: Double = 1) {
    self.value = value
    self.target = value
    self.response = response
    self.damping = damping
  }

  public mutating func step(_ dt: Double) {
    guard dt > 0 else { return }
    let omega = 2 * Double.pi / max(response, 0.001)
    let x0 = value - target
    let v0 = velocity
    if damping < 0.999 {
      let wd = omega * (1 - damping * damping).squareRoot()
      let decay = exp(-damping * omega * dt)
      let c = cos(wd * dt)
      let s = sin(wd * dt)
      let b = (v0 + damping * omega * x0) / wd
      value = target + decay * (x0 * c + b * s)
      velocity = decay * (v0 * c - (damping * omega * b + wd * x0) * s)
    } else {
      let decay = exp(-omega * dt)
      let b = v0 + omega * x0
      value = target + decay * (x0 + b * dt)
      velocity = decay * (b - omega * (x0 + b * dt))
    }
  }

  public mutating func snap(to newValue: Double) {
    value = newValue
    target = newValue
    velocity = 0
  }

  public func isSettled(tolerance: Double = 0.001) -> Bool {
    abs(value - target) < tolerance && abs(velocity) < tolerance * 20
  }
}

/// Small deterministic generator so the handwriting is repeatable in tests and renders.
struct SplitMix64 {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
  /// Uniform in 0..<1.
  mutating func unit() -> Double {
    Double(next() >> 11) / Double(1 << 53)
  }
}

@inline(__always) func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
@inline(__always) func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
  guard e1 != e0 else { return x < e0 ? 0 : 1 }
  let t = clamp01((x - e0) / (e1 - e0))
  return t * t * (3 - 2 * t)
}
