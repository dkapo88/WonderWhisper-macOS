import Accelerate
import Foundation

/// Brings a quiet meeting microphone up to a level the transcriber can hear. A built-in laptop
/// microphone at half input volume gives speech around -40 dBFS, and Grok returns no words at
/// all for that; the same audio 26 dB louder is transcribed in full.
///
/// Learns the user's speaking level (`MeetingSpeakingLevelEstimator`, from speech-like 10 ms
/// frames: well above the quietest frame of the last half second, as syllables are and steady
/// noise is not) and applies the gain that puts it at `targetLevel`, at most `maximumGain` and
/// never below 0 dB, so a loud microphone is left as it is. Until the level is learned the
/// loudest speech-like frame so far sets the gain, rising 1 dB per speech-like frame. The gain drops at once
/// and then rises slowly, and a soft limiter keeps boosted peaks from clipping.
struct MeetingMicrophoneAutoGain {
  /// Where the user's speaking level is put (dBFS of a 10 ms frame, 80th percentile).
  static let targetLevel: Float = -16
  static let maximumGain: Float = 30
  /// How far the loudest frame sits above the speaking level, for the gain before it is learned.
  static let loudestAboveLevel: Float = 8
  /// dB per 10 ms frame the gain may rise (10 dB a second), and before the level is learned.
  static let riseStep: Float = 0.1
  static let learningRiseStep: Float = 1
  static let speechModulation: Float = 12
  static let quietestWindowFrames = 50
  static let lowestSpeechLevel: Float = -80
  static let limiterKnee: Float = 0.5

  private var estimator = MeetingSpeakingLevelEstimator(memory: 20, largeDrop: 20, largeDropFrames: 0)
  private var recentLevels: [Float] = []
  private var loudestSpeech: Float?
  /// The gain now applied, in dB; nil until speech has been heard.
  private(set) var gain: Float?
  /// Where the next sample is expected on the timeline, and how many exact-zero frames came
  /// last: a gap in the timeline, or a capture pause padded with silence, may mean another
  /// microphone, so the level is learned again (as the gate does).
  private var nextStartTime: TimeInterval?
  private var zeroFrames = 0

  /// Returns `samples` (starting at `startTime`) with the gain applied, frame by frame.
  /// `learns` false (audio the gate left out, such as a quieter voice in strict mode) gets the
  /// gain without teaching it: the user's level is learned from the user's speech only.
  mutating func process(_ samples: [Float], startTime: TimeInterval, learns: Bool = true) -> [Float] {
    var result = samples
    processInPlace(&result, range: 0..<result.count, startTime: startTime, learns: learns)
    return result
  }

  /// Applies auto-gain in place across `range` of `samples`, avoiding per-frame array copies.
  mutating func processInPlace(
    _ samples: inout [Float],
    range: Range<Int>,
    startTime: TimeInterval,
    learns: Bool = true
  ) {
    let totalCount = range.count
    if let nextStartTime, abs(startTime - nextStartTime) > 0.001 {
      reset()
    }
    nextStartTime = startTime + Double(totalCount) / Double(MeetingMicrophoneGate.sampleRate)
    guard totalCount > 0 else { return }

    let frame = MeetingMicrophoneGate.frameSampleCount
    for relativeOffset in stride(from: 0, to: totalCount, by: frame) {
      let start = range.lowerBound + relativeOffset
      let end = min(start + frame, range.upperBound)
      let time = startTime + Double(relativeOffset) / Double(MeetingMicrophoneGate.sampleRate)
      let previous = gain ?? 0
      let next = nextGain(for: samples[start..<end], at: time, learns: learns)
      apply(from: previous, to: next, to: &samples, range: start..<end)
    }
  }

  private mutating func nextGain(
    for frame: ArraySlice<Float>,
    at time: TimeInterval,
    learns: Bool
  ) -> Float {
    // Exact silence (muted, or a microphone that has not started) teaches nothing: as the
    // quietest frame it would make room noise look like speech.
    guard frame.contains(where: { $0 != 0 }) else {
      zeroFrames += 1
      return gain ?? 0
    }
    if zeroFrames >= MeetingMicrophoneGate.paddedPauseFrames {
      reset()
    }
    zeroFrames = 0
    let level = Self.level(of: frame)
    recentLevels.append(level)
    if recentLevels.count > Self.quietestWindowFrames { recentLevels.removeFirst() }
    let quietest = recentLevels.min() ?? level
    let speechLike = learns
      && level >= Self.lowestSpeechLevel
      && level >= quietest + Self.speechModulation
    if speechLike {
      estimator.add(level, at: time)
      loudestSpeech = max(loudestSpeech ?? level, level)
    }
    guard let speakingLevel = estimator.level
      ?? loudestSpeech.map({ $0 - Self.loudestAboveLevel }) else { return gain ?? 0 }
    let wanted = min(Self.maximumGain, max(0, Self.targetLevel - speakingLevel))
    let current = gain ?? 0
    // Until the user's level is learned (about 0.3 s of speech) each speech-like frame may raise
    // it 1 dB, so the first words of a quiet microphone are heard, yet one stray frame cannot
    // set a high gain on its own.
    let step = estimator.isLearned ? Self.riseStep : speechLike ? Self.learningRiseStep : 0
    let updated = wanted < current ? wanted : min(wanted, current + step)
    gain = updated
    return updated
  }

  /// Moves past muted audio (silent, and nothing to learn from) without starting afresh,
  /// unless it follows a gap in the timeline or 300 ms of exact zeros (as the gate does: muted
  /// sound ends a run of zeros like any other).
  mutating func skip(_ count: Int, startTime: TimeInterval) {
    if let nextStartTime, abs(startTime - nextStartTime) > 0.001 {
      reset()
    }
    if zeroFrames >= MeetingMicrophoneGate.paddedPauseFrames {
      reset()
    }
    zeroFrames = 0
    nextStartTime = startTime + Double(count) / Double(MeetingMicrophoneGate.sampleRate)
  }

  /// Forgets the level and the gain; the next speech sets them afresh.
  private mutating func reset() {
    estimator.reset()
    recentLevels.removeAll()
    loudestSpeech = nil
    gain = nil
    zeroFrames = 0
  }

  /// Ramps from the previous frame's gain to this one's across the frame, so a change does not
  /// click; boosted samples go through the limiter.
  private func apply(from previous: Float, to next: Float, to samples: inout [Float], range: Range<Int>) {
    guard previous > 0 || next > 0 else { return }
    let count = range.count
    guard count > 0 else { return }
    let startLinear: Float = previous > 0 ? powf(10, previous / 20) : 1
    let endLinear: Float = next > 0 ? powf(10, next / 20) : 1
    let knee = Self.limiterKnee

    samples.withUnsafeMutableBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      let ptr = base.advanced(by: range.lowerBound)
      if previous == next {
        var gainScalar = endLinear
        vDSP_vsmul(ptr, 1, &gainScalar, ptr, 1, vDSP_Length(count))
        var peak: Float = 0
        vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(count))
        if peak > knee {
          for i in 0..<count {
            let value = ptr[i]
            if abs(value) > knee {
              ptr[i] = Self.limit(value)
            }
          }
        }
      } else {
        let step = (endLinear - startLinear) / Float(count)
        var linear = startLinear
        for i in 0..<count {
          linear += step
          let boosted = ptr[i] * linear
          ptr[i] = abs(boosted) > knee ? Self.limit(boosted) : boosted
        }
      }
    }
  }

  /// Leaves samples under the knee alone and bends louder ones smoothly under full scale.
  static func limit(_ sample: Float) -> Float {
    let magnitude = abs(sample)
    guard magnitude > limiterKnee else { return sample }
    let room = 1 - limiterKnee
    let bent = limiterKnee + room * tanh((magnitude - limiterKnee) / room)
    return sample < 0 ? -bent : bent
  }

  private static func level(of frame: ArraySlice<Float>) -> Float {
    let totalCount = frame.count
    guard totalCount > 0 else { return -120 }
    return frame.withUnsafeBufferPointer { buffer in
      guard let ptr = buffer.baseAddress else { return -120 }
      var sum: Float = 0
      var finiteCount = 0
      for i in 0..<totalCount {
        let sample = ptr[i]
        if sample.isFinite {
          sum += sample
          finiteCount += 1
        }
      }
      guard finiteCount > 0 else { return -120 }
      let mean = sum / Float(finiteCount)
      var power: Float = 0
      if finiteCount == totalCount {
        for i in 0..<totalCount {
          let diff = ptr[i] - mean
          power += diff * diff
        }
      } else {
        for i in 0..<totalCount {
          let sample = ptr[i]
          if sample.isFinite {
            let diff = sample - mean
            power += diff * diff
          }
        }
      }
      return MeetingMicrophoneGate.decibels(power / Float(totalCount))
    }
  }
}
