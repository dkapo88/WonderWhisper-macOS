import Foundation

/// A tiny luminous crest bead that buds on sharp vocal onsets and rides the filament as it decays.
public struct ResonancePearl: Sendable, Equatable {
    /// Normalized horizontal position along the filament (`0.12...0.88`).
    public var u: Double
    /// Normalized vertical displacement matching the wave crest (`-1...1`).
    public var y: Double
    /// Drift velocity along `u` per second.
    public var driftVelocity: Double
    /// Age in seconds.
    public var age: Double
    /// Lifetime in seconds.
    public var lifetime: Double
    /// Relative size & intensity (`0.4...1.0`).
    public var intensity: Double

    public var opacity: Double {
        guard lifetime > 0 else { return 0 }
        let t = max(0, min(1, age / lifetime))
        // Crisp 15% rise, silky cubic fade out.
        if t < 0.15 {
            return (t / 0.15) * intensity
        }
        let fall = 1.0 - (t - 0.15) / 0.85
        return fall * fall * intensity
    }

    public var isAlive: Bool { age < lifetime }
}

/// Real-time 1D coupled harmonic string simulation for the Acoustic Filament visualiser.
///
/// Driven purely by derived `AudioSignalAnalyzer.Features`:
/// - Consonants / word onsets physically *pluck* the string, launching travelling wave packets.
/// - Sustained speech excites 1st/2nd/3rd standing modes scaled by loudness and articulation flux.
/// - Whispers form delicate single-arc silk curves; loud bursts build high-tension shimmer and pearls.
/// - Zero heap allocation per frame after initialization.
public struct FilamentPhysics: Sendable {
    public static let nodeCount: Int = 37

    // Physical string state (pinned at index 0 and nodeCount - 1).
    private var y: [Double]
    private var v: [Double]
    private var nextA: [Double]

    // Rendered curve samples (`-1...1`, smooth Hann-tapered to 0 at endpoints).
    public private(set) var primary: [Double]
    public private(set) var overtoneA: [Double]
    public private(set) var overtoneB: [Double]
    public private(set) var pearls: [ResonancePearl] = []

    // Deterministic organic phase accumulators (no RNG churn, reproducible offscreen & live).
    public private(set) var time: Double = 0
    private var phase1: Double = 0.4
    private var phase2: Double = 1.7
    private var phase3: Double = 3.1
    private var pluckIndex: Int = 0
    private var lastOnsetImpulse: Double = 0
    private var pearlCooldown: Double = 0

    /// Position (`0.16...0.84`) of the serene breathing glint pearl during silent listening.
    public var idleGlintU: Double {
        0.5 + 0.30 * sin(time * 1.15)
    }

    public init() {
        let n = Self.nodeCount
        self.y = [Double](repeating: 0, count: n)
        self.v = [Double](repeating: 0, count: n)
        self.nextA = [Double](repeating: 0, count: n)
        self.primary = [Double](repeating: 0, count: n)
        self.overtoneA = [Double](repeating: 0, count: n)
        self.overtoneB = [Double](repeating: 0, count: n)
        self.pearls.reserveCapacity(4)
    }

    public mutating func reset() {
        for i in 0..<Self.nodeCount {
            y[i] = 0
            v[i] = 0
            primary[i] = 0
            overtoneA[i] = 0
            overtoneB[i] = 0
        }
        pearls.removeAll(keepingCapacity: true)
        lastOnsetImpulse = 0
        pearlCooldown = 0
    }

    /// Injects an intentional visual pluck (e.g., on appear bloom or state impulse).
    public mutating func pluck(centerU: Double, strength: Double, width: Double = 0.14) {
        let n = Self.nodeCount
        for i in 1..<(n - 1) {
            let u = Double(i) / Double(n - 1)
            let d = (u - centerU) / max(0.04, width)
            let bell = exp(-0.5 * d * d)
            let window = sin(.pi * u)
            v[i] += strength * bell * window
        }
    }

    /// Advances the physical waveguide by `dt` seconds.
    /// - Parameters:
    ///   - dt: Frame delta in seconds.
    ///   - features: Derived vocal dynamics.
    ///   - activityScale: `1.0` when actively listening/speaking, `0.0` when damped (paused/done/cancelled).
    ///   - reduceMotion: When `true`, damps physical oscillations cleanly to zero.
    public mutating func step(
        dt: Double,
        features: AudioSignalAnalyzer.Features,
        activityScale: Double,
        reduceMotion: Bool
    ) {
        let clampedDT = max(0.0, min(0.05, dt))
        time += clampedDT
        pearlCooldown = max(0.0, pearlCooldown - clampedDT)

        let energy = features.fastEnvelope * activityScale
        let slow = features.slowEnvelope * activityScale
        let flux = features.flux * activityScale
        let onset = features.onset * activityScale
        let burst = features.burst * activityScale

        if reduceMotion {
            // Smoothly relax all physical string motion to zero without popping.
            for i in 0..<Self.nodeCount {
                y[i] = expApproach(current: y[i], target: 0, timeConstant: 0.08, dt: clampedDT)
                v[i] = 0
                primary[i] = y[i]
                overtoneA[i] = 0
                overtoneB[i] = 0
            }
            pearls.removeAll(keepingCapacity: true)
            return
        }

        // Advance organic harmonic oscillators faster when speech is energetic.
        let speedBoost = 1.0 + energy * 1.4 + burst * 0.8
        phase1 += clampedDT * 7.2 * speedBoost
        phase2 += clampedDT * 11.8 * speedBoost
        phase3 += clampedDT * 17.4 * (1.0 + flux * 1.3)

        // Pluck string when a sharp syllable onset arrives.
        if onset > 0.22 && onset > lastOnsetImpulse + 0.06 {
            // Deterministic varied pluck locations so every syllable has organic geometry.
            let pluckPoints: [Double] = [0.46, 0.58, 0.38, 0.62, 0.42, 0.54]
            let centerU = pluckPoints[pluckIndex % pluckPoints.count]
            let sign: Double = (pluckIndex % 2 == 0) ? 1.0 : -1.0
            pluckIndex += 1
            let impulse = sign * (3.8 + onset * 7.2 + burst * 4.5)
            pluck(centerU: centerU, strength: impulse, width: 0.13)

            // Bud a tiny luminous Resonance Pearl on articulate peaks.
            if pearlCooldown <= 0 && energy > 0.16 && pearls.count < 3 {
                let drift = (centerU < 0.5 ? 1.0 : -1.0) * (0.14 + flux * 0.18)
                pearls.append(
                    ResonancePearl(
                        u: centerU,
                        y: 0,
                        driftVelocity: drift,
                        age: 0,
                        lifetime: 0.36 + burst * 0.18,
                        intensity: min(1.0, 0.55 + onset * 0.45)
                    )
                )
                pearlCooldown = 0.12
            }
        }
        lastOnsetImpulse = onset

        // Sub-stepped 1D damped wave equation (dx = 1/(N-1), c tuned for graceful travelling ripples).
        let n = Self.nodeCount
        let maxSubStep = 1.0 / 240.0
        let subSteps = max(1, Int(ceil(clampedDT / maxSubStep)))
        let h = clampedDT / Double(subSteps)

        // Wave speed squared in node-index units (CFL condition: c_idx * h < 1).
        let waveC2: Double = 3800.0
        // Stronger damping when silent/inactive so the string settles swiftly and cleanly.
        let damping: Double = activityScale > 0.5 ? (7.8 + (1.0 - energy) * 4.2) : 22.0
        let restoring: Double = 28.0

        // Drive weights: whisper = mostly 1st mode; normal speech = 1st + 2nd + 3rd; loud = crisp high modes.
        let drive1 = (features.spectralTilt.low * 0.62 + energy * 0.78) * 52.0 * activityScale
        let drive2 = (features.spectralTilt.mid * 0.65 + flux * 0.75) * 44.0 * activityScale
        let drive3 = (features.spectralTilt.high * 0.78 + burst * 0.85) * 34.0 * activityScale

        for _ in 0..<subSteps {
            for i in 1..<(n - 1) {
                let u = Double(i) / Double(n - 1)
                let laplacian = y[i - 1] - 2.0 * y[i] + y[i + 1]
                let window = sin(.pi * u)

                // Continuous standing-mode vocal drive.
                let mode1 = sin(.pi * u) * sin(phase1) * drive1
                let mode2 = sin(2.0 * .pi * u) * sin(phase2 + 0.5) * drive2
                let mode3 = sin(3.0 * .pi * u) * sin(phase3 + 1.1) * drive3
                let externalDrive = (mode1 + mode2 + mode3) * window

                nextA[i] = waveC2 * laplacian - damping * v[i] - restoring * y[i] + externalDrive
            }
            for i in 1..<(n - 1) {
                v[i] += nextA[i] * h
                y[i] += v[i] * h
            }
            y[0] = 0; v[0] = 0
            y[n - 1] = 0; v[n - 1] = 0
        }

        // Compose rendered primary filament + 2 harmonic overtone threads with soft tanh headroom.
        // In silence, maintain an almost imperceptible 0.015 slow breath so the filament stays alive.
        let idleMicroBreath = (1.0 - min(1.0, energy * 6.0)) * 0.022 * activityScale
        let overtoneMix = min(1.0, slow * 1.15 + energy * 0.65)

        for i in 0..<n {
            let u = Double(i) / Double(n - 1)
            // Tapered window pins both ends cleanly to y = 0.
            let taper = pow(sin(.pi * u), 1.25)

            let rawPrimary = y[i] * 1.85 + sin(.pi * u) * sin(time * 2.1 + u * 2.4) * idleMicroBreath
            let shapedPrimary = tanh(rawPrimary * 1.25) * taper

            // Overtone A: phase-shifted luminous harmonic companion (slightly higher frequency).
            let rawOverA = (
                y[max(0, min(n - 1, i - 2))] * 0.74
                + sin(2.0 * .pi * u - phase2 * 0.85) * (0.34 * energy + 0.28 * flux)
            ) * overtoneMix
            let shapedOverA = tanh(rawOverA * 1.32) * taper

            // Overtone B: inverted silk-veil counter-harmonic forming translucent ribbon body.
            let rawOverB = (
                -y[max(0, min(n - 1, i + 2))] * 0.58
                + sin(3.0 * .pi * u + phase1 * 0.7) * (0.24 * energy + 0.24 * burst)
            ) * overtoneMix
            let shapedOverB = tanh(rawOverB * 1.26) * taper

            primary[i] = abs(shapedPrimary) < 0.0005 ? 0 : shapedPrimary
            overtoneA[i] = abs(shapedOverA) < 0.0005 ? 0 : shapedOverA
            overtoneB[i] = abs(shapedOverB) < 0.0005 ? 0 : shapedOverB
        }

        // Update Resonance Pearls so they ride the physical wave crests.
        var idx = pearls.count - 1
        while idx >= 0 {
            pearls[idx].age += clampedDT
            if !pearls[idx].isAlive {
                pearls.remove(at: idx)
            } else {
                let nextU = max(0.14, min(0.86, pearls[idx].u + pearls[idx].driftVelocity * clampedDT))
                pearls[idx].u = nextU
                pearls[idx].y = sampleCurve(primary, atU: nextU)
            }
            idx -= 1
        }
    }

    /// Linear interpolation of a curve sample array at normalized `u ∈ [0, 1]`.
    public func sampleCurve(_ curve: [Double], atU u: Double) -> Double {
        let clamped = max(0, min(1, u))
        let f = clamped * Double(curve.count - 1)
        let i0 = Int(floor(f))
        let i1 = min(curve.count - 1, i0 + 1)
        let frac = f - Double(i0)
        return curve[i0] + (curve[i1] - curve[i0]) * frac
    }
}
