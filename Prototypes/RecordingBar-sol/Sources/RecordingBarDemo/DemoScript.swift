import SolRecordingBar

enum DemoScript {
  static let duration = 24.0

  struct Cue {
    let time: Double
    let state: RecordingBarState
  }

  static let cues: [Cue] = [
    Cue(time: 0.48, state: .recording),
    Cue(time: 8.10, state: .paused),
    Cue(time: 9.50, state: .recording),
    Cue(time: 11.70, state: .processing),
    Cue(time: 13.25, state: .done),
    Cue(time: 14.42, state: .hidden),
    Cue(time: 15.14, state: .recording),
    Cue(time: 17.15, state: .processing),
    Cue(time: 18.12, state: .error),
    Cue(time: 19.20, state: .hidden),
    Cue(time: 19.43, state: .recording),
    Cue(time: 21.88, state: .cancelled),
    Cue(time: 23.0, state: .hidden)
  ]

  struct Chapter {
    let time: Double
    let title: String
    let caption: String
  }

  static let chapters: [Chapter] = [
    Chapter(time: 0, title: "Start", caption: "The bar opens below the menu bar."),
    Chapter(time: 0.84, title: "Listening", caption: "A still line marks an open microphone."),
    Chapter(time: 1.46, title: "Speaking", caption: "Each syllable leaves a short trace."),
    Chapter(time: 3.86, title: "Listening", caption: "The trace settles as the room goes quiet."),
    Chapter(time: 4.65, title: "Whisper", caption: "Quiet speech leaves a fine stroke."),
    Chapter(time: 6.57, title: "Emphasis", caption: "A louder phrase briefly lifts the ribbon."),
    Chapter(time: 8.10, title: "Paused", caption: "The elapsed time holds until recording resumes."),
    Chapter(time: 9.50, title: "Resumed", caption: "The next phrase starts with a fresh trace."),
    Chapter(time: 11.70, title: "Finishing", caption: "The line becomes a small activity indicator."),
    Chapter(time: 13.25, title: "Done", caption: "The result stays visible briefly."),
    Chapter(time: 14.42, title: "Dismiss", caption: "The bar retreats toward the menu bar."),
    Chapter(time: 15.14, title: "Restart", caption: "A new take resets elapsed time."),
    Chapter(time: 17.15, title: "Finishing", caption: "Processing keeps its place below the menu bar."),
    Chapter(time: 18.12, title: "Error", caption: "A symbol and label identify the failure."),
    Chapter(time: 19.20, title: "Dismiss", caption: "A new take can interrupt the retreat."),
    Chapter(time: 19.43, title: "Restart", caption: "The bar opens from its current position."),
    Chapter(time: 21.88, title: "Cancelled", caption: "A neutral acknowledgement confirms cancellation."),
    Chapter(time: 23.0, title: "Dismiss", caption: "The bar leaves the desktop clear.")
  ]

  // Stress and duration vary by syllable, including unvoiced gaps and a low whisper.
  private static let phrases: [Phrase] = [
    Phrase(start: 1.46, spacing: 0.197, levels: [0.19, 0.52, 0.33, 0, 0.42, 0.63, 0.29, 0, 0.41, 0.25, 0.18]),
    Phrase(start: 4.65, spacing: 0.222, levels: [0.055, 0.09, 0.046, 0, 0.08, 0.106, 0.052]),
    Phrase(start: 6.57, spacing: 0.204, levels: [0.74, 0.98, 0.64, 0.28, 0, 0.73, 0.4]),
    Phrase(start: 9.76, spacing: 0.194, levels: [0.21, 0.41, 0.55, 0.32, 0, 0.44, 0.24, 0.15]),
    Phrase(start: 15.47, spacing: 0.183, levels: [0.52, 0.39, 0.27, 0, 0.47, 0.35, 0.21]),
    Phrase(start: 19.89, spacing: 0.188, levels: [0.27, 0.62, 0.49, 0, 0.34, 0.57, 0.35, 0.18])
  ]

  static func level(at t: Double) -> Float {
    Float(phrases.reduce(0.006) { energy, phrase in max(energy, phrase.energy(at: t)) })
  }

  private struct Phrase {
    let start: Double
    let spacing: Double
    let levels: [Double]

    func energy(at t: Double) -> Double {
      guard t >= start else { return 0 }
      let index = Int((t - start) / spacing)
      guard index < levels.count else { return 0 }
      let local = t - start - Double(index) * spacing
      let length = spacing * (index.isMultiple(of: 3) ? 0.96 : 0.82)
      guard local < length else { return 0 }
      let attack = index.isMultiple(of: 2) ? 0.027 : 0.038
      let transient = min(1, local / attack)
      let decay = max(0, (length - local) / (length - attack))
      return levels[index] * transient * decay.squareRoot()
    }
  }
}
