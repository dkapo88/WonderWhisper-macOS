import Foundation

/// Derives rich perceptual speech features from a single scalar audio level (`0...1`),
/// with optional multi-band FFT spectrum input when available.
///
/// Matches WonderWhisper's existing `audioLevel` stream (~30 Hz updates from `MeetingAudioMeter`),
/// extracting fast/slow envelopes, consonant onset impulses, vocal rhythm flux, and clean
/// speaking/silence hysteresis.
public struct AudioSignalAnalyzer: Sendable {
    /// Derived frame-by-frame features consumed by the filament physics and glow.
    public struct Features: Sendable, Equatable {
        /// Instantaneous gated & shaped level (`0...1`).
        public var instant: Double = 0
        /// Fast syllable-tracking envelope (`0...1`).
        public var fastEnvelope: Double = 0
        /// Slower phrase-momentum envelope (`0...1`).
        public var slowEnvelope: Double = 0
        /// Rectified positive transient impulse (`0...1`) that fires on word/consonant starts.
        public var onset: Double = 0
        /// Short-window vocal articulation flux (`0...1`): high for crisp speech, low for steady hum.
        public var flux: Double = 0
        /// Peak-hold accent (`0...1`) for subtle loud-burst detection.
        public var burst: Double = 0
        /// Hysteresis-stabilized speech activity flag.
        public var isSpeaking: Bool = false
        /// Optional low/mid/high spectral tilt (`0...1` each), synthesized from dynamics if no FFT is fed.
        public var spectralTilt: (low: Double, mid: Double, high: Double) = (0, 0, 0)

        public static func == (lhs: Features, rhs: Features) -> Bool {
            lhs.instant == rhs.instant &&
            lhs.fastEnvelope == rhs.fastEnvelope &&
            lhs.slowEnvelope == rhs.slowEnvelope &&
            lhs.onset == rhs.onset &&
            lhs.flux == rhs.flux &&
            lhs.burst == rhs.burst &&
            lhs.isSpeaking == rhs.isSpeaking &&
            lhs.spectralTilt.low == rhs.spectralTilt.low &&
            lhs.spectralTilt.mid == rhs.spectralTilt.mid &&
            lhs.spectralTilt.high == rhs.spectralTilt.high
        }
    }

    public private(set) var features = Features()

    // Held input peak between meter updates (~30 Hz) and display frames (60/120 Hz).
    private var heldPeakLevel: Double = 0
    private var lastRawInputTime: Double = 0
    private var clock: Double = 0
    private var prevFastEnvelope: Double = 0
    private var silenceHoldTimer: Double = 0
    private var onsetCooldown: Double = 0

    // Fixed-size ring buffer (zero heap allocation during stepping) for flux calculation.
    private var history = [Double](repeating: 0, count: 24)
    private var historyIndex: Int = 0
    private var historySampleTimer: Double = 0

    // Optional external FFT bands (low, mid, high) when provided by a future engine.
    private var externalBands: (low: Double, mid: Double, high: Double)?

    // Thresholds tuned to `MeetingAudioMeter` + `AudioVisualizerSensitivity`
    private let noiseGate: Double = 0.018
    private let speechOpenThreshold: Double = 0.055
    private let speechCloseThreshold: Double = 0.028
    private let speechHangoverSeconds: Double = 0.34

    public init() {}

    /// Push a new scalar audio level (`0...1`), identical to `DictationViewModel.$audioLevel`.
    /// Retains the loudest sample between render frames so short syllables are never lost.
    public mutating func pushLevel(_ rawLevel: Double) {
        let clamped = max(0.0, min(1.0, rawLevel))
        heldPeakLevel = max(heldPeakLevel, clamped)
        lastRawInputTime = clock
    }

    /// Optional future-ready FFT spectrum input (arbitrary bin count, normalized `0...1`).
    public mutating func pushSpectrum(_ bands: [Double]) {
        guard !bands.isEmpty else {
            externalBands = nil
            return
        }
        let n = bands.count
        let third = max(1, n / 3)
        let low = bands[0..<min(third, n)].reduce(0, +) / Double(min(third, n))
        let midStart = min(third, n - 1)
        let midEnd = min(third * 2, n)
        let mid = midEnd > midStart ? bands[midStart..<midEnd].reduce(0, +) / Double(midEnd - midStart) : low
        let highStart = min(third * 2, n - 1)
        let high = n > highStart ? bands[highStart..<n].reduce(0, +) / Double(n - highStart) : mid
        externalBands = (
            max(0, min(1, low)),
            max(0, min(1, mid)),
            max(0, min(1, high))
        )
    }

    public mutating func reset() {
        features = Features()
        heldPeakLevel = 0
        prevFastEnvelope = 0
        silenceHoldTimer = 0
        onsetCooldown = 0
        history = [Double](repeating: 0, count: history.count)
        historyIndex = 0
        externalBands = nil
    }

    /// Advance signal analysis by `dt` seconds.
    @discardableResult
    public mutating func step(dt: Double) -> Features {
        let safeDT = max(0.0, min(0.1, dt))
        clock += safeDT
        onsetCooldown = max(0.0, onsetCooldown - safeDT)

        // Soft-knee gate + perceptual compression so whispers stay legible and loud bursts don't clip flat.
        let gated: Double
        if heldPeakLevel <= noiseGate {
            gated = 0
        } else {
            let normalized = (heldPeakLevel - noiseGate) / (1.0 - noiseGate)
            gated = pow(min(1.0, normalized), 0.72)
        }

        // Decay the held peak smoothly so dropped meter updates read cleanly as silence.
        let frames60 = safeDT * 60.0
        heldPeakLevel *= pow(0.76, frames60)
        if heldPeakLevel < 0.004 { heldPeakLevel = 0 }

        // Fast syllable envelope (snappy attack 16 ms, articulate release 75 ms).
        let fastTC = gated > features.fastEnvelope ? 0.016 : 0.075
        let newFast = expApproach(current: features.fastEnvelope, target: gated, timeConstant: fastTC, dt: safeDT)

        // Slow phrase envelope (110 ms rise, 360 ms gentle release).
        let slowTC = newFast > features.slowEnvelope ? 0.110 : 0.360
        let newSlow = expApproach(current: features.slowEnvelope, target: newFast, timeConstant: slowTC, dt: safeDT)

        // Onset detector: positive derivative of fast envelope relative to local floor.
        let riseRate = safeDT > 0.0001 ? max(0.0, (newFast - prevFastEnvelope) / (safeDT * 60.0)) : 0.0
        let rawOnset = max(0.0, (newFast - features.slowEnvelope * 0.72)) * 2.1 + riseRate * 2.8
        let pulsedOnset: Double
        if rawOnset > 0.16 && onsetCooldown <= 0 {
            pulsedOnset = min(1.0, rawOnset)
            onsetCooldown = 0.075
        } else {
            pulsedOnset = max(0.0, features.onset * pow(0.78, frames60))
        }
        prevFastEnvelope = newFast

        // Record rolling history at ~60 Hz cadence for articulation flux.
        historySampleTimer += safeDT
        if historySampleTimer >= 1.0 / 60.0 {
            historySampleTimer = 0
            history[historyIndex] = newFast
            historyIndex = (historyIndex + 1) % history.count
        }
        var mean = 0.0
        for v in history { mean += v }
        mean /= Double(history.count)
        var variance = 0.0
        for v in history {
            let d = v - mean
            variance += d * d
        }
        let stdDev = sqrt(variance / Double(history.count))
        let targetFlux = min(1.0, stdDev * 4.5)
        let newFlux = expApproach(current: features.flux, target: targetFlux, timeConstant: 0.09, dt: safeDT)

        // Loud burst detector (excites subtle capsule width breath & high-harmonic shimmer).
        let burstRaw = max(0.0, (newFast - 0.52) / 0.48)
        let burstTC = burstRaw > features.burst ? 0.035 : 0.24
        let newBurst = expApproach(current: features.burst, target: burstRaw, timeConstant: burstTC, dt: safeDT)

        // Speech activity hysteresis with brief hangover across inter-word gaps.
        var speaking = features.isSpeaking
        if newFast >= speechOpenThreshold {
            speaking = true
            silenceHoldTimer = speechHangoverSeconds
        } else if speaking {
            if newFast < speechCloseThreshold {
                silenceHoldTimer -= safeDT
                if silenceHoldTimer <= 0 {
                    speaking = false
                    silenceHoldTimer = 0
                }
            } else {
                silenceHoldTimer = speechHangoverSeconds * 0.5
            }
        }

        // Spectral tilt: use real FFT bands if fed, otherwise synthesize organic proxy from
        // slow envelope (warm fundamental), fast envelope (mid voice), and onset+flux (high harmonics).
        let tilt: (low: Double, mid: Double, high: Double)
        if let ext = externalBands {
            tilt = ext
        } else {
            tilt = (
                low: min(1.0, newSlow * 1.1),
                mid: min(1.0, newFast),
                high: min(1.0, pulsedOnset * 0.65 + newFlux * 0.55 + newBurst * 0.35)
            )
        }

        features = Features(
            instant: gated,
            fastEnvelope: newFast < 0.002 ? 0 : newFast,
            slowEnvelope: newSlow < 0.002 ? 0 : newSlow,
            onset: pulsedOnset < 0.005 ? 0 : pulsedOnset,
            flux: newFlux < 0.002 ? 0 : newFlux,
            burst: newBurst < 0.002 ? 0 : newBurst,
            isSpeaking: speaking,
            spectralTilt: tilt
        )
        return features
    }
}
