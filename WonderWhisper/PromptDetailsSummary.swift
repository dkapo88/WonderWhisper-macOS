import Foundation

/// What Prompt Details shows for one history entry: the facts in its header, the metrics strip
/// and which sections have content. Pure, so the view stays layout only and tests can check the
/// wording without drawing anything.
struct PromptDetailsSummary: Equatable {
  /// One fact in the header (app, time, models).
  struct Fact: Equatable, Identifiable {
    let title: String
    let systemImage: String
    var id: String { "\(systemImage)|\(title)" }
  }

  /// One cell of the metrics strip.
  struct Metric: Equatable, Identifiable {
    let title: String
    let value: String
    var id: String { title }
  }

  let facts: [Fact]
  let metrics: [Metric]
  let systemPrompt: String?
  let userPrompt: String?
  let transcript: String?
  let output: String?
  /// Whether a model turned the transcript into different text.
  let outputDiffers: Bool
  let selectedText: String?
  let screenContext: String?
  let activeTextField: String?
  /// Name and value rows for the Context section (app, bundle, capture method, image).
  let contextRows: [Metric]

  /// Whether the entry was sent to a model with a prompt.
  var hasPrompt: Bool { systemPrompt != nil || userPrompt != nil }

  var hasContext: Bool {
    !contextRows.isEmpty || selectedText != nil || screenContext != nil || activeTextField != nil
  }

  init(entry: HistoryEntry) {
    var facts: [Fact] = []
    if let app = Self.nonEmpty(entry.appName) {
      facts.append(Fact(title: app, systemImage: "macwindow"))
    }
    let time = entry.date.formatted(.dateTime.day().month().year().hour().minute())
    facts.append(Fact(title: time, systemImage: "clock"))
    if let model = Self.nonEmpty(entry.transcriptionModel) {
      facts.append(Fact(title: model, systemImage: "waveform"))
    }
    if let model = Self.nonEmpty(entry.llmModel) {
      facts.append(Fact(title: model, systemImage: "sparkles"))
    }
    self.facts = facts

    systemPrompt = Self.nonEmpty(entry.llmSystemMessage)
    userPrompt = Self.nonEmpty(entry.llmUserMessage)
    transcript = Self.nonEmpty(entry.transcript)
    output = Self.nonEmpty(entry.output)
    outputDiffers = output != nil && output != transcript
    selectedText = Self.nonEmpty(entry.selectedText)
    screenContext = Self.nonEmpty(entry.screenContext)
    activeTextField = Self.nonEmpty(entry.activeTextField)

    var metrics: [Metric] = []
    if let seconds = entry.transcriptionSeconds {
      metrics.append(Metric(title: "Transcription", value: Self.duration(seconds)))
    }
    if let seconds = entry.llmSeconds {
      metrics.append(Metric(title: "Processing", value: Self.duration(seconds)))
    }
    if let seconds = entry.totalSeconds {
      metrics.append(Metric(title: "Total", value: Self.duration(seconds)))
    }
    if transcript != nil || output != nil {
      let words = Self.change(
        Self.wordCount(entry.transcript), Self.wordCount(entry.output), differs: outputDiffers
      )
      let characters = Self.change(
        entry.transcript.count, entry.output.count, differs: outputDiffers
      )
      metrics.append(Metric(title: "Words", value: words))
      metrics.append(Metric(title: "Characters", value: characters))
    }
    self.metrics = metrics

    var rows: [Metric] = []
    if let app = Self.nonEmpty(entry.appName) {
      rows.append(Metric(title: "App", value: app))
    }
    if let bundle = Self.nonEmpty(entry.bundleID) {
      rows.append(Metric(title: "Bundle ID", value: bundle))
    }
    if let method = Self.nonEmpty(entry.screenContextMethod) {
      rows.append(Metric(title: "Screen capture", value: Self.captureMethod(method)))
    }
    if let width = entry.screenImageWidth, let height = entry.screenImageHeight {
      let type = Self.nonEmpty(entry.screenImageMimeType).map { " \($0)" } ?? ""
      rows.append(Metric(title: "Screen image", value: "\(width) × \(height)\(type)"))
    } else if let filename = Self.nonEmpty(entry.screenImageFilename) {
      rows.append(Metric(title: "Screen image", value: filename))
    }
    contextRows = rows
  }

  /// "0.84 s" under ten seconds, "12.3 s" under a minute, then "1 min 5 s".
  static func duration(_ seconds: Double) -> String {
    let seconds = max(0, seconds)
    if seconds < 10 { return String(format: "%.2f s", seconds) }
    if seconds < 60 { return String(format: "%.1f s", seconds) }
    let whole = Int(seconds.rounded())
    return "\(whole / 60) min \(whole % 60) s"
  }

  static func wordCount(_ text: String) -> Int {
    text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
  }

  /// The human name for how screen context was read ("AX", "Image-Window", "Image-Display").
  static func captureMethod(_ raw: String) -> String {
    switch raw {
    case "AX": return "Accessibility text"
    case "Image-Window": return "Window image"
    case "Image-Display": return "Display image"
    default: return raw
    }
  }

  private static func change(_ before: Int, _ after: Int, differs: Bool) -> String {
    let format: (Int) -> String = { $0.formatted(.number) }
    guard differs, before != after else { return format(differs ? after : before) }
    return "\(format(before)) → \(format(after))"
  }

  private static func nonEmpty(_ text: String?) -> String? {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return text
  }
}
