import Foundation
@testable import WonderWhisper

/// Made-up history entries for Prompt Details tests and renders. No real dictation, app content
/// or person appears here.
enum PromptDetailsFixture {
  static let systemPrompt = """
    You tidy dictated text. Fix punctuation and casing, remove filler words and keep the \
    speaker's wording. Reply with the cleaned text only.
    """
  static let userPrompt = """
    <transcript>
    um so the sample report is ready for review uh can you check the totals before friday
    </transcript>
    """
  static let transcript =
    "um so the sample report is ready for review uh can you check the totals before friday"
  static let output =
    "The sample report is ready for review. Can you check the totals before Friday?"
  static let selectedText = "Quarterly totals (sample)"
  static let screenContext = """
    Window: Sample Notes
    Heading: Weekly review
    Body: Placeholder text for a made-up document.
    """

  /// 8 December 2026, 10:24 UTC.
  static let date = Date(timeIntervalSince1970: 1_796_725_440)

  /// A dictation a model processed, with context and every timing.
  static func processed() -> HistoryEntry {
    HistoryEntry(
      id: UUID(uuidString: "6F1C2A3B-4D5E-4F60-8172-93A4B5C6D7E8") ?? UUID(),
      date: date, appName: "TextEdit", bundleID: "com.apple.TextEdit",
      transcript: transcript, output: output, audioFilename: nil,
      screenContext: screenContext, screenContextMethod: "AX", screenImageFilename: nil,
      screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil,
      selectedText: selectedText, activeTextField: nil,
      llmSystemMessage: systemPrompt, llmUserMessage: userPrompt,
      transcriptionModel: "parakeet-unified", llmModel: "sample/model-small",
      transcriptionSeconds: 0.42, llmSeconds: 1.18, totalSeconds: 1.74,
      promptID: SimplePromptKind.dictation.promptID
    )
  }

  /// A dictation inserted as transcribed: no prompt, no context, transcription timing only.
  static func unprocessed() -> HistoryEntry {
    HistoryEntry(
      id: UUID(uuidString: "0A1B2C3D-4E5F-4061-8273-94A5B6C7D8E9") ?? UUID(),
      date: date, appName: nil, bundleID: nil,
      transcript: output, output: output, audioFilename: nil,
      screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
      screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil,
      selectedText: nil, activeTextField: nil,
      llmSystemMessage: nil, llmUserMessage: nil,
      transcriptionModel: "parakeet-unified", llmModel: nil,
      transcriptionSeconds: 0.38, llmSeconds: nil, totalSeconds: nil,
      promptID: SimplePromptKind.dictation.promptID
    )
  }
}
