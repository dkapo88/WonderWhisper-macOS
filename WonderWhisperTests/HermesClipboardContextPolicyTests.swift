import Foundation
import Testing
@testable import WonderWhisper

struct HermesClipboardContextPolicyTests {
  @Test func textCopiedWithinDefaultWindowAttachesWhenRecordingStarts() {
    let copiedAt = Date(timeIntervalSince1970: 1_000)
    let recordingStartedAt = copiedAt.addingTimeInterval(15)

    let text = HermesClipboardContextPolicy.contextText(
      "https://example.com",
      copiedAt: copiedAt,
      recordingStartedAt: recordingStartedAt
    )

    #expect(text == "https://example.com")
  }

  @Test func textCopiedWithinDefaultWindowStillAttachesWhenSendHappensAfterExpiry() {
    let copiedAt = Date(timeIntervalSince1970: 1_000)
    let recordingStartedAt = copiedAt.addingTimeInterval(15)
    let requestSentAt = recordingStartedAt.addingTimeInterval(20)

    let text = HermesClipboardContextPolicy.contextText(
      "Copied context",
      copiedAt: copiedAt,
      recordingStartedAt: recordingStartedAt,
      requestSentAt: requestSentAt
    )

    #expect(text == "Copied context")
  }

  @Test func textCopiedBeforeDefaultWindowDoesNotAttach() {
    let copiedAt = Date(timeIntervalSince1970: 1_000)
    let recordingStartedAt = copiedAt.addingTimeInterval(21)

    let text = HermesClipboardContextPolicy.contextText(
      "Old context",
      copiedAt: copiedAt,
      recordingStartedAt: recordingStartedAt
    )

    #expect(text == nil)
  }

  @Test func customRetentionWindowControlsClipboardEligibility() {
    let copiedAt = Date(timeIntervalSince1970: 1_000)
    let recordingStartedAt = copiedAt.addingTimeInterval(90)

    let included = HermesClipboardContextPolicy.contextText(
      "Still relevant",
      copiedAt: copiedAt,
      recordingStartedAt: recordingStartedAt,
      retentionWindow: 120
    )
    let excluded = HermesClipboardContextPolicy.contextText(
      "Too old",
      copiedAt: copiedAt,
      recordingStartedAt: recordingStartedAt,
      retentionWindow: 30
    )

    #expect(included == "Still relevant")
    #expect(excluded == nil)
  }

  @Test func retentionWindowClampsToSupportedRange() {
    #expect(HermesClipboardContextPolicy.clampedRetentionWindow(0) == 1)
    #expect(HermesClipboardContextPolicy.defaultRetentionWindow == 20)
    #expect(HermesClipboardContextPolicy.clampedRetentionWindow(60) == 60)
    #expect(HermesClipboardContextPolicy.clampedRetentionWindow(1_000) == 600)
  }

  // The exact text a Beeper message carries when clipboard context is on.

  @Test func beeperMessageWithoutClipboardTextIsTheTranscriptAlone() {
    for clipboard in [nil, " \n "] {
      let text = HermesClipboardContextPolicy.enrichedInputText(
        input: "See you at seven",
        clipboardText: clipboard
      )
      #expect(text == "See you at seven")
    }
  }

  @Test func beeperMessageAppendsCopiedTextUnderTheHeader() {
    let text = HermesClipboardContextPolicy.enrichedInputText(
      input: "Here is the link",
      clipboardText: "  https://example.com/court-3  "
    )
    #expect(text == "Here is the link\n\nLast copied text attached as clipboard context:\n"
      + "https://example.com/court-3")
  }

  @Test func copiedTextIsTruncatedAtTwelveThousandCharacters() {
    let long = String(repeating: "a", count: 12_001)
    let normalized = HermesClipboardContextPolicy.normalizedClipboardText(long)
    #expect(normalized == String(repeating: "a", count: 12_000)
      + "\n[Clipboard text truncated to 12000 characters.]")
    let exact = String(repeating: "b", count: 12_000)
    #expect(HermesClipboardContextPolicy.normalizedClipboardText(exact) == exact)
  }
}
