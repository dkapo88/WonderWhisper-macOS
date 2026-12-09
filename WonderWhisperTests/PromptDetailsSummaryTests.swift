import Foundation
import Testing
@testable import WonderWhisper

/// What Prompt Details shows for an entry: header facts, the metrics strip and which sections
/// have content. Made-up entries only.
struct PromptDetailsSummaryTests {
  @Test func processedEntryShowsEveryMetricAndFact() {
    let summary = PromptDetailsSummary(entry: PromptDetailsFixture.processed())

    #expect(summary.metrics.map(\.title)
      == ["Transcription", "Processing", "Total", "Words", "Characters"])
    #expect(summary.metrics[0].value == "0.42 s")
    #expect(summary.metrics[1].value == "1.18 s")
    #expect(summary.metrics[2].value == "1.74 s")
    #expect(summary.metrics[3].value == "17 → 14")
    #expect(summary.facts.map(\.systemImage) == ["macwindow", "clock", "waveform", "sparkles"])
    #expect(summary.facts.first?.title == "TextEdit")
    #expect(summary.facts.last?.title == "sample/model-small")
    #expect(summary.hasPrompt)
    #expect(summary.outputDiffers)
    #expect(summary.hasContext)
    #expect(summary.contextRows.map(\.title) == ["App", "Bundle ID", "Screen capture"])
    #expect(summary.contextRows.last?.value == "Accessibility text")
  }

  @Test func unprocessedEntryShowsOnlyTheMetricsItHas() {
    let summary = PromptDetailsSummary(entry: PromptDetailsFixture.unprocessed())

    #expect(summary.metrics.map(\.title) == ["Transcription", "Words", "Characters"])
    #expect(summary.metrics[1].value == "14", "unchanged text shows one count, not a change")
    #expect(!summary.hasPrompt)
    #expect(!summary.outputDiffers)
    #expect(!summary.hasContext)
    #expect(summary.facts.map(\.systemImage) == ["clock", "waveform"])
  }

  @Test func blankPromptsAndContextCountAsMissing() {
    var entry = PromptDetailsFixture.unprocessed()
    entry.llmSystemMessage = "  \n"
    entry.llmUserMessage = ""
    entry.selectedText = " "
    entry.appName = ""
    let summary = PromptDetailsSummary(entry: entry)

    #expect(!summary.hasPrompt)
    #expect(!summary.hasContext)
    #expect(summary.systemPrompt == nil)
  }

  @Test func screenImageFactsReadAsSizeAndType() {
    var entry = PromptDetailsFixture.unprocessed()
    entry.screenContextMethod = "Image-Window"
    entry.screenImageWidth = 1440
    entry.screenImageHeight = 900
    entry.screenImageMimeType = "image/jpeg"
    let rows = PromptDetailsSummary(entry: entry).contextRows

    #expect(rows.map(\.title) == ["Screen capture", "Screen image"])
    #expect(rows.map(\.value) == ["Window image", "1440 × 900 image/jpeg"])
  }

  @Test(arguments: [
    (0.0, "0.00 s"), (0.4249, "0.42 s"), (9.994, "9.99 s"), (12.34, "12.3 s"),
    (59.9, "59.9 s"), (65, "1 min 5 s"), (-1, "0.00 s"),
  ])
  func durationsReadNaturally(seconds: Double, expected: String) {
    #expect(PromptDetailsSummary.duration(seconds) == expected)
  }

  /// The view never renames stored fields: an entry written before the rename still decodes,
  /// and Prompt Details reads its prompts.
  @Test func storedEntryKeysStillDecode() throws {
    let entry = PromptDetailsFixture.processed()
    let data = try JSONEncoder().encode(entry)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    for key in ["llmSystemMessage", "llmUserMessage", "llmModel", "transcriptionSeconds",
                "llmSeconds", "totalSeconds", "screenContextMethod"] {
      #expect(object[key] != nil, "\(key) is still written under its stored name")
    }
    let decoded = try JSONDecoder().decode(HistoryEntry.self, from: data)
    #expect(PromptDetailsSummary(entry: decoded) == PromptDetailsSummary(entry: entry))
  }
}
