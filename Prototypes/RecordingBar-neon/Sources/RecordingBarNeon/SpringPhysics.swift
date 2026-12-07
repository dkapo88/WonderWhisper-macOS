import Foundation

/// Second-order damped harmonic spring for continuously interruptible motion.
/// Changing `target` mid-flight preserves current position and velocity with zero pop.
public struct SpringValue: Sendable, Equatable {
    public var value: Double
    public var velocity: Double
    public var target: Double
    public var stiffness: Double
    public var damping: Double

    public init(
        value: Double,
        target: Double? = nil,
        stiffness: Double = 320,
        damping: Double = 28
    ) {
        self.value = value
        self.velocity = 0
        self.target = target ?? value
        self.stiffness = stiffness
        self.damping = damping
    }

    /// Creates a spring parameterized by angular response (seconds) and damping ratio.
    /// `dampingRatio = 1.0` is critically damped; `0.78...0.90` gives crisp organic settle.
    public static func make(
        value: Double,
        response: Double,
        dampingRatio: Double
    ) -> SpringValue {
        let omega = (2.0 * .pi) / max(0.04, response)
        let stiffness = omega * omega
        let damping = 2.0 * dampingRatio * omega
        return SpringValue(value: value, target: value, stiffness: stiffness, damping: damping)
    }

    public mutating func setResponse(_ response: Double, dampingRatio: Double) {
        let omega = (2.0 * .pi) / max(0.04, response)
        self.stiffness = omega * omega
        self.damping = 2.0 * dampingRatio * omega
    }

    /// Advances the spring using semi-implicit Euler sub-steps (<= 1/240 s) for unconditional stability.
    public mutating func step(dt: Double) {
        guard dt > 0 else { return }
        let clampedDT = min(dt, 0.05)
        let maxStep = 1.0 / 240.0
        let steps = max(1, Int(ceil(clampedDT / maxStep)))
        let h = clampedDT / Double(steps)

        for _ in 0..<steps {
            let displacement = value - target
            let force = -stiffness * displacement - damping * velocity
            velocity += force * h
            value += velocity * h
        }

        if abs(value - target) < 0.0002 && abs(velocity) < 0.0005 {
            value = target
            velocity = 0
        }
    }

    public mutating func snap(to newValue: Double) {
        value = newValue
        target = newValue
        velocity = 0
    }

    public var isSettled: Bool {
        abs(value - target) < 0.0005 && abs(velocity) < 0.001
    }
}

/// Smooth exponential approach helper for Reduce Motion cross-fades and envelope tracking.
@inline(__always)
public func expApproach(current: Double, target: Double, timeConstant: Double, dt: Double) -> Double {
    guard dt > 0 else { return current }
    if timeConstant <= 0.0001 { return target }
    let alpha = 1.0 - exp(-min(dt, 0.1) / timeConstant)
    return current + (target - current) * alpha
}

/// RGB triple with spring-interpolated color transitions so state palettes morph seamlessly.
public struct LinearRGB: Sendable, Equatable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public func mixed(with other: LinearRGB, t: Double) -> LinearRGB {
        let u = max(0, min(1, t))
        return LinearRGB(
            r + (other.r - r) * u,
            g + (other.g - g) * u,
            b + (other.b - b) * u
        )
    }
}

public struct SpringRGB: Sendable, Equatable {
    public var r: SpringValue
    public var g: SpringValue
    public var b: SpringValue

    public init(color: LinearRGB, response: Double = 0.28, dampingRatio: Double = 1.0) {
        self.r = .make(value: color.r, response: response, dampingRatio: dampingRatio)
        self.g = .make(value: color.g, response: response, dampingRatio: dampingRatio)
        self.b = .make(value: color.b, response: response, dampingRatio: dampingRatio)
    }

    public var color: LinearRGB {
        LinearRGB(
            max(0, min(1, r.value)),
            max(0, min(1, g.value)),
            max(0, min(1, b.value))
        )
    }

    public mutating func setTarget(_ color: LinearRGB) {
        r.target = color.r
        g.target = color.g
        b.target = color.b
    }

    public mutating func snap(to color: LinearRGB) {
        r.snap(to: color.r)
        g.snap(to: color.g)
        b.snap(to: color.b)
    }

    public mutating func step(dt: Double) {
        r.step(dt: dt)
        g.step(dt: dt)
        b.step(dt: dt)
    }

    public var isSettled: Bool {
        r.isSettled && g.isSettled && b.isSettled
    }
}
