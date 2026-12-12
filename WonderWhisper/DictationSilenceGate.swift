import Foundation
import Accelerate
import AVFoundation

/// Decides whether a finished dictation recording holds anything worth transcribing.
///
/// The clip is cut into 30 ms windows that start every 15 ms (50% overlap). Each window's mean
/// is subtracted (DC removal) before its RMS is taken, and the level is `20·log10(rms)` against a
/// full scale of 1.0. A trailing window shorter than 15 ms is skipped, because the previous window
/// already covers its samples; a clip shorter than 15 ms is measured as one window. A clip whose
/// loudest window reaches -50 dBFS is speech. A quieter clip still passes when it holds sustained
/// sound well above its own noise floor (quiet speech on a low-gain mic in a quiet room): at
/// least 12 windows (180 ms of hops) at `max(-66, noise floor + 12)` dBFS or louder, one quiet
/// window bridged. A clip of exact zeros (`isDigitalSilence`) means the mic delivered no signal.
enum DictationSilenceGate {
  static let windowSeconds = 0.030
  static let hopSeconds = 0.015
  static let silenceThresholdDBFS: Double = -50
  /// Level reported for a window with no energy at all.
  static let floorDBFS: Double = -160
  /// The quiet-speech rescue: never below this level, at least this far above the noise floor,
  /// for at least this many loud windows in a run.
  static let quietSpeechMinimumDBFS: Double = -66
  static let quietSpeechAboveFloorDB: Double = 12
  static let quietSpeechWindows = 12

  struct Analysis: Equatable {
    var loudestWindowDBFS: Double
    var windowCount: Int
    /// Length of the analysed audio (0 for in-memory samples analysed without a file).
    var durationSeconds: Double = 0
    /// Every sample was exactly zero: the mic sent no signal at all (a real mic always has noise).
    var isDigitalSilence = false
    /// 10th-percentile window level, ignoring windows with no energy. Nil without such windows,
    /// and not measured (nil) for a clip whose loudest window reaches the silence threshold.
    var noiseFloorDBFS: Double?
    /// Loud windows in the longest run above the quiet-speech threshold; not measured (0) for a
    /// clip whose loudest window reaches the silence threshold.
    var sustainedWindows = 0

    var isSilent: Bool {
      guard windowCount > 0, !isDigitalSilence else { return true }
      return loudestWindowDBFS < DictationSilenceGate.silenceThresholdDBFS
        && sustainedWindows < DictationSilenceGate.quietSpeechWindows
    }
  }

  static func analyze(samples: [Float], sampleRate: Double) -> Analysis {
    samples.withUnsafeBufferPointer { analyze(samples: $0, sampleRate: sampleRate) }
  }

  static func analyze(samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> Analysis {
    let count = samples.count
    guard count > 0, sampleRate > 0 else {
      return Analysis(loudestWindowDBFS: floorDBFS, windowCount: 0)
    }
    let window = max(1, Int((windowSeconds * sampleRate).rounded()))
    let hop = max(1, Int((hopSeconds * sampleRate).rounded()))
    let minimumPartial = hop
    var levels: [Double] = []
    var start = 0
    while start < count {
      let end = min(start + window, count)
      let length = end - start
      // Short tails are already inside the previous overlapping window.
      if length < minimumPartial && start > 0 { break }
      levels.append(dcRemovedLevel(samples, start: start, end: end))
      if end == count { break }
      start += hop
    }
    var peak: Float = 0
    if let base = samples.baseAddress { vDSP_maxmgv(base, 1, &peak, vDSP_Length(count)) }
    let loudest = levels.max() ?? floorDBFS
    // A clip that reaches the threshold is speech whatever its noise floor, so the quiet-speech
    // rescue (a sort of every window, then a scan) is only measured for quieter clips.
    guard loudest < silenceThresholdDBFS else {
      return Analysis(
        loudestWindowDBFS: loudest,
        windowCount: levels.count,
        isDigitalSilence: peak == 0
      )
    }
    let floor = noiseFloor(levels)
    return Analysis(
      loudestWindowDBFS: loudest,
      windowCount: levels.count,
      isDigitalSilence: peak == 0,
      noiseFloorDBFS: floor,
      sustainedWindows: floor.map { sustainedRun(levels, threshold: max(quietSpeechMinimumDBFS, $0 + quietSpeechAboveFloorDB)) } ?? 0
    )
  }

  /// 10th-percentile level of the windows that carry any energy.
  static func noiseFloor(_ levels: [Double]) -> Double? {
    let energetic = levels.filter { $0 > floorDBFS }.sorted()
    guard !energetic.isEmpty else { return nil }
    return energetic[Int(Double(energetic.count - 1) * 0.1)]
  }

  /// Loud windows in the longest run at or above `threshold`. One quiet window inside a run is
  /// bridged (not counted); two in a row end it.
  static func sustainedRun(_ levels: [Double], threshold: Double) -> Int {
    var best = 0
    var current = 0
    var quietInARow = 0
    for level in levels {
      if level >= threshold {
        current += 1
        quietInARow = 0
        best = max(best, current)
      } else {
        quietInARow += 1
        if quietInARow >= 2 { current = 0 }
      }
    }
    return best
  }

  /// Reads `url` and analyses it. Nil when the file cannot be read, in which case callers must
  /// treat the clip as not silent (never drop audio on a read error).
  static func analyze(fileURL url: URL) -> Analysis? {
    guard let file = try? AVAudioFile(forReading: url) else { return nil }
    let format = file.processingFormat
    let frames = AVAudioFrameCount(file.length)
    let duration = format.sampleRate > 0 ? Double(frames) / format.sampleRate : 0
    guard frames > 0 else { return Analysis(loudestWindowDBFS: floorDBFS, windowCount: 0, durationSeconds: duration) }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
          (try? file.read(into: buffer)) != nil,
          let channels = buffer.floatChannelData else { return nil }
    // Dictation records mono; for more channels the loudest channel decides, and the clip is
    // exact zeros only when every channel is.
    var result: Analysis?
    var allZero = true
    for channel in 0..<Int(format.channelCount) {
      let samples = UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength))
      let analysis = analyze(samples: samples, sampleRate: format.sampleRate)
      allZero = allZero && analysis.isDigitalSilence
      if result.map({ analysis.loudestWindowDBFS > $0.loudestWindowDBFS }) ?? true { result = analysis }
    }
    result?.durationSeconds = duration
    result?.isDigitalSilence = allZero
    return result
  }

  private static func dcRemovedLevel(_ samples: UnsafeBufferPointer<Float>, start: Int, end: Int) -> Double {
    guard let base = samples.baseAddress, end > start else { return floorDBFS }
    let pointer = base + start
    let count = vDSP_Length(end - start)
    var mean: Float = 0
    var meanSquare: Float = 0
    vDSP_meanv(pointer, 1, &mean, count)
    vDSP_measqv(pointer, 1, &meanSquare, count)
    // Variance about the window mean: the DC-removed power.
    let variance = Double(meanSquare) - Double(mean) * Double(mean)
    guard variance > 0, variance.isFinite else { return floorDBFS }
    return max(floorDBFS, 10 * log10(variance))
  }
}
