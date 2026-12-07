import Foundation

/// Deterministic realistic speech envelope synthesizer matching WonderWhisper's
/// `MeetingAudioMeter` scalar level (`0...1`) updated at ~30 Hz.
///
/// Includes:
/// - Natural syllable bursts with sharp consonant attacks and softer vowel tails
/// - Inter-word micro-pauses and phrase breathing pauses
/// - Soft whisper passages (`~0.12...0.24`)
/// - Conversational speech (`~0.32...0.62`)
/// - Loud emphatic burst (`~0.78...0.96`)
public enum SyntheticSpeech {
    public struct Syllable: Sendable {
        public let start: Double
        public let duration: Double
        public let peak: Double
        public let sharpness: Double // higher = snappier consonant attack

        public init(start: Double, duration: Double, peak: Double, sharpness: Double = 3.0) {
            self.start = start
            self.duration = duration
            self.peak = peak
            self.sharpness = sharpness
        }
    }

    /// Evaluates a speech timeline at time `t` (seconds) into a scalar `0...1` level.
    public static func level(at t: Double, syllables: [Syllable]) -> Double {
        var total = 0.0
        for s in syllables {
            guard t >= s.start && t <= s.start + s.duration else { continue }
            let u = (t - s.start) / max(0.01, s.duration)
            // Skewed beta-like syllable envelope: fast consonant rise, smooth vowel decay.
            let rise = pow(u, 1.0 / max(1.0, s.sharpness))
            let fall = pow(1.0 - u, 1.65)
            // Normalize approximate peak of u^(1/k) * (1-u)^1.65
            let raw = rise * fall * 3.1
            // Micro formant shimmer inside the syllable
            let shimmer = 0.86 + 0.14 * sin(t * 42.0 + s.start * 17.0)
            total = max(total, min(1.0, raw * s.peak * shimmer))
        }
        // Subtle room noise floor below gate (`~0.008`)
        let floor = 0.006 + 0.003 * sin(t * 19.3)
        return max(floor, min(1.0, total))
    }

    /// A rich 10-second speech passage covering:
    /// - 0.0...0.8 s: silence (listening)
    /// - 0.8...3.1 s: crisp conversational phrase 1
    /// - 3.1...3.9 s: breathing pause
    /// - 3.9...5.6 s: soft intimate whisper phrase
    /// - 5.6...6.2 s: brief pause
    /// - 6.2...8.4 s: energetic phrase with a loud emphatic burst (`peak ~0.95`)
    /// - 8.4...10.0 s: calm concluding words + silence
    public static let heroSpeechSyllables: [Syllable] = [
        // Phrase 1: conversational ("Hey, send the updated design notes to the team")
        Syllable(start: 0.80, duration: 0.19, peak: 0.48, sharpness: 4.0),
        Syllable(start: 1.05, duration: 0.24, peak: 0.56, sharpness: 3.5),
        Syllable(start: 1.34, duration: 0.14, peak: 0.34, sharpness: 4.5),
        Syllable(start: 1.52, duration: 0.28, peak: 0.62, sharpness: 3.2),
        Syllable(start: 1.85, duration: 0.18, peak: 0.44, sharpness: 3.8),
        Syllable(start: 2.08, duration: 0.26, peak: 0.58, sharpness: 3.4),
        Syllable(start: 2.38, duration: 0.15, peak: 0.38, sharpness: 4.2),
        Syllable(start: 2.58, duration: 0.32, peak: 0.52, sharpness: 2.8),

        // Pause 3.0...3.85 s

        // Phrase 2: soft whisper ("just make sure it stays quiet and small")
        Syllable(start: 3.90, duration: 0.26, peak: 0.19, sharpness: 2.2),
        Syllable(start: 4.22, duration: 0.22, peak: 0.16, sharpness: 2.0),
        Syllable(start: 4.50, duration: 0.30, peak: 0.23, sharpness: 2.4),
        Syllable(start: 4.86, duration: 0.24, peak: 0.18, sharpness: 2.1),
        Syllable(start: 5.16, duration: 0.34, peak: 0.21, sharpness: 1.9),

        // Brief pause 5.55...6.10 s

        // Phrase 3: energetic phrase with loud emphatic burst!
        Syllable(start: 6.12, duration: 0.20, peak: 0.54, sharpness: 4.2),
        Syllable(start: 6.36, duration: 0.26, peak: 0.72, sharpness: 4.5),
        Syllable(start: 6.66, duration: 0.34, peak: 0.96, sharpness: 5.0), // Loud burst!
        Syllable(start: 7.04, duration: 0.24, peak: 0.86, sharpness: 4.6),
        Syllable(start: 7.34, duration: 0.18, peak: 0.58, sharpness: 3.8),
        Syllable(start: 7.58, duration: 0.28, peak: 0.68, sharpness: 3.5),
        Syllable(start: 7.92, duration: 0.22, peak: 0.45, sharpness: 3.2),
        Syllable(start: 8.20, duration: 0.30, peak: 0.36, sharpness: 2.6),

        // Gentle phrase during hover timer showcase (8.9...11.2 s)
        Syllable(start: 8.95, duration: 0.22, peak: 0.44, sharpness: 3.6),
        Syllable(start: 9.24, duration: 0.28, peak: 0.58, sharpness: 3.4),
        Syllable(start: 9.58, duration: 0.20, peak: 0.48, sharpness: 4.0),
        Syllable(start: 9.84, duration: 0.32, peak: 0.64, sharpness: 3.2),
        Syllable(start: 10.24, duration: 0.24, peak: 0.40, sharpness: 3.0),
        Syllable(start: 10.56, duration: 0.28, peak: 0.30, sharpness: 2.5)
    ]

    /// Shorter 5-second lively speech loop for montage & live demo cycling.
    public static let loopSpeechSyllables: [Syllable] = [
        Syllable(start: 0.40, duration: 0.20, peak: 0.45, sharpness: 3.8),
        Syllable(start: 0.66, duration: 0.26, peak: 0.62, sharpness: 3.5),
        Syllable(start: 0.98, duration: 0.18, peak: 0.38, sharpness: 4.2),
        Syllable(start: 1.22, duration: 0.30, peak: 0.55, sharpness: 3.2),
        // Whisper
        Syllable(start: 1.85, duration: 0.28, peak: 0.20, sharpness: 2.2),
        Syllable(start: 2.20, duration: 0.32, peak: 0.23, sharpness: 2.1),
        // Loud burst
        Syllable(start: 2.85, duration: 0.22, peak: 0.68, sharpness: 4.5),
        Syllable(start: 3.12, duration: 0.34, peak: 0.94, sharpness: 5.0),
        Syllable(start: 3.52, duration: 0.24, peak: 0.74, sharpness: 4.0),
        Syllable(start: 3.84, duration: 0.28, peak: 0.46, sharpness: 3.2)
    ]
}
