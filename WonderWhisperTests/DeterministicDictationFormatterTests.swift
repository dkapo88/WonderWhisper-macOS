import Foundation
import Testing
@testable import WonderWhisper

struct DeterministicDictationFormatterTests {
  /// What gets inserted with the setting on and cleanup off; nil means the normal path runs.
  private func insert(_ text: String) -> String? {
    DeterministicDictationFormatter.format(text).map(DeterministicDictationFormatter.finishForInsertion)
  }

  // MARK: - Commands as their own sentence

  @Test func lineBreakCommandsWorkAsTheirOwnSentence() {
    #expect(insert("I told her. New line. Next topic.") == "I told her.\nNext topic. ")
    #expect(insert("Hello. New paragraph. World") == "Hello.\n\nWorld ")
    #expect(insert("New paragraph. Hello.") == "\n\nHello. ")
    #expect(insert("Done. New line.") == "Done.\n")
    #expect(insert("Done. new line") == "Done.\n")
  }

  @Test func scratchThatRemovesOnlyTheSentenceBeforeIt() {
    #expect(insert("Book the room for Tuesday. Scratch that. Book it for Wednesday.")
      == "Book it for Wednesday. ")
    #expect(insert("I will call. Send 12.50 dollars. Scratch that. Send 15.")
      == "I will call. Send 15. ")
    #expect(insert("First sentence. She said “Go!” and left. Scratch that. Send it.")
      == "First sentence. Send it. ")
    #expect(insert("Are you serious?! Scratch that. Fine.") == "Fine. ")
    #expect(insert("First line\nSecond line. Scratch that. Third") == "First line\nThird ")
    #expect(insert("Hello there. Scratch that.") == "")
  }

  @Test func scratchThatWithNothingBeforeItOnlyDropsItself() {
    #expect(insert("Scratch that. Hello there.") == "Hello there. ")
    #expect(insert("Scratch that.") == "")
  }

  @Test func anUncertainSentenceStartIsNeverScratched() {
    #expect(insert("Meet Dr. Smith tomorrow. Scratch that. Call later.")
      == "Meet Dr. Smith tomorrow. Call later. ")
  }

  // MARK: - Everything else passes through

  @Test func everydayPhrasesPassThroughUnchanged() {
    for phrase in [
      "Use comma as the separator", "Please insert new paragraph here", "I got period cramps",
      "Please scratch that area gently", "Wait until full stop before getting out",
      "Is there still an open question mark over funding", "the comma is missing",
      "full stop sign", "period of time", "scratch that itch", "quote of the day",
      "he said dash it", "I want a new line of work", "Start new line here",
      "I might scratch that surface", "Meet Dr. Smith tomorrow scratch that call later",
      "First sentence. She said “Go!” and left scratch that send it",
      "This is only an example. The quote is ‘yes, use new line here’ today.",
      "Book Tuesday and scratch that Wednesday instead", "First line\nSecond line scratch that third",
      "send the invoice\n\nASAP", "I said open quote hello close quote period",
      "Hello comma comma world", "Berlin ist schön", "日本です", "Check the logs",
      "Hello. new line. world"
    ] {
      #expect(DeterministicDictationFormatter.format(phrase) == nil, "\(phrase)")
    }
  }

  @Test func sourceLineBreaksAndSpacingSurviveAroundCommands() {
    #expect(insert("Line one.\n\nLine two.  Extra spaces. New line. End")
      == "Line one.\n\nLine two.  Extra spaces.\nEnd ")
  }

  @Test func insertionKeepsAFinalSpokenLineBreakAndOtherwiseAddsOneSpace() {
    let finish = DeterministicDictationFormatter.finishForInsertion
    #expect(finish("First line\n") == "First line\n")
    #expect(finish("Hello  ") == "Hello ")
    #expect(finish("") == "")
    // Rich-text paste would trim a leading or final break, so such text goes as plain text.
    #expect(InsertionService.needsPlainText("\n\nHello. "))
    #expect(InsertionService.needsPlainText("First line\n"))
    #expect(!InsertionService.needsPlainText("Hello, world. "))
  }

  @Test func inputOverTheLengthCapPassesThroughUntouched() {
    let long = String(repeating: "Word. New line. ", count: 5_000)
    #expect(long.utf8.count > DeterministicDictationFormatter.maxInputBytes)
    #expect(DeterministicDictationFormatter.format(long) == nil)
  }

  // MARK: - Dictation pipeline

  private static let spoken =
    "Book the room for Tuesday. Scratch that. Book it for Wednesday. New line. "
    + "The trial period ends on the 15th."

  private func runDictation(llmEnabled: Bool, formatting: Bool) async throws -> [String] {
    let suite = "WonderWhisperTests.Formatter.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(formatting, forKey: DeterministicDictationFormatter.enabledKey)
    let recorder = DictationControllerSessionTests.FakeRecorder(
      samples: DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25)
    )
    let inserter = DictationControllerSessionTests.FakeInserter()
    let controller = DictationController(
      recorder: recorder,
      transcriber: SpokenCommandsRuleTests.ScriptedTranscriber(Self.spoken),
      transcriberSettings: TranscriptionSettings(
        endpoint: URL(string: "https://localhost")!, model: "parakeet-local"
      ),
      // Without a key every cleanup request fails before reaching the network.
      llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
      llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "test"),
      inserter: inserter,
      releaseTail: 0,
      formattingDefaults: defaults
    )
    await controller.updateLLMEnabled(llmEnabled)
    await controller.updateScreenContextEnabled(false)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(false)
    await controller.updateActiveTextFieldEnabled(false)
    await controller.toggle(userPrompt: "")
    await controller.finish(userPrompt: "")
    if let url = recorder.recordingURL { try? FileManager.default.removeItem(at: url) }
    return inserter.inserted
  }

  @Test func cleanupOffWithTheSettingAppliesTheCommands() async throws {
    #expect(try await runDictation(llmEnabled: false, formatting: true)
      == ["Book it for Wednesday.\nThe trial period ends on the 15th. "])
  }

  @Test func settingOffOrCleanupOnLeavesTheTextAsTranscribed() async throws {
    #expect(try await runDictation(llmEnabled: false, formatting: false) == [Self.spoken + " "])
    // Cleanup on (here it fails without a key): the formatter never runs.
    #expect(try await runDictation(llmEnabled: true, formatting: true) == [Self.spoken + " "])
  }
}
