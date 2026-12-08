import Foundation
import Testing
@testable import WonderWhisper

struct DeterministicDictationFormatterTests {
  private func format(_ text: String, after preceding: String? = nil, keep: [String] = []) -> String {
    DeterministicDictationFormatter.format(text, precedingText: preceding, keepCapitalized: keep)
  }

  // MARK: - Commands

  @Test func everySpokenCommandBecomesItsMark() {
    #expect(format("hello comma world period new line next line question mark")
      == "Hello, world.\nNext line?")
    #expect(format("first new paragraph second exclamation mark third exclamation point")
      == "First\n\nSecond! Third!")
    #expect(format("note colon one semicolon two full stop") == "Note: one; two.")
  }

  @Test func recogniserPunctuationAroundCommandsIsReplacedNotDoubled() {
    #expect(format("Hello, comma, world. Period. New line. Next line, question mark?")
      == "Hello, world.\nNext line?")
    #expect(format("Item one, new line, item two.") == "Item one\nItem two.")
  }

  @Test func scratchThatDropsOnlyTheSentenceBeforeIt() {
    #expect(format("book the room for Tuesday scratch that book it for Wednesday")
      == "Book it for Wednesday")
    #expect(format("I will call. Meet on Tuesday, scratch that, Wednesday.")
      == "I will call. Wednesday.")
    #expect(format("I will call. Meet on Tuesday. Scratch that. Wednesday.")
      == "I will call. Wednesday.")
    #expect(format("first line new line second line scratch that third")
      == "First line\nThird")
    #expect(format("scratch that hello") == "Hello")
    #expect(format("hello scratch that") == "")
    #expect(format("hello new line scratch that goodbye") == "Goodbye")
    #expect(format("book Tuesday scratch that new paragraph book Wednesday")
      == "\n\nBook Wednesday")
    #expect(format("I will call. Send 12.50 dollars scratch that send 15 dollars")
      == "I will call. Send 15 dollars")
    #expect(format("I will call. He said \"go.\" scratch that send it tomorrow")
      == "I will call. Send it tomorrow")
    #expect(format("He said \"go.\" Send on Tuesday scratch that send on Wednesday")
      == "He said \"go.\" Send on Wednesday")
    #expect(format("I will call. Are you serious?! scratch that send it tomorrow")
      == "I will call. Send it tomorrow")
    #expect(format("I will call. Well... scratch that send it") == "I will call. Send it")
    #expect(format("done. book Tuesday new line scratch that") == "Done.")
  }

  @Test func literalUsesStayAsWords() {
    #expect(format("during the trial period we shipped a new line of laptops")
      == "During the trial period we shipped a new line of laptops")
    for literal in [
      "The grace period ends Friday", "Type the words new line here", "Over a period of time",
      "Add a comma here", "Export comma-separated values", "Imaging of the sigmoid colon",
      "Scratch that itch", "Comma is a mark", "He wrote \"period\" twice",
      "Put a question mark over it", "Don't scratch that", "Type the words scratch that exactly",
      "Please don’t scratch that surface",
      "He wrote \"use new line here\" yesterday", "She said “then scratch that idea” twice"
    ] {
      #expect(format(literal) == literal, "\(literal)")
    }
  }

  @Test func plainTranscriptOnlyGainsAnOpeningCapital() {
    #expect(format("we shipped it, finally.") == "We shipped it, finally.")
    #expect(format("iPhone sales") == "iPhone sales")
    #expect(format("  ") == "  ")
  }

  @Test func insertionKeepsAFinalSpokenLineBreakAndOtherwiseAddsOneSpace() {
    let finish = DeterministicDictationFormatter.finishForInsertion
    #expect(finish(format("first line new line")) == "First line\n")
    #expect(finish(format("hello")) == "Hello ")
    #expect(finish(" " + format("check")) == " Check ")
    #expect(finish("") == "")
    // Rich-text paste would trim these, so they go as plain text.
    #expect(InsertionService.needsPlainText(" check "))
    #expect(InsertionService.needsPlainText("First line\n"))
    #expect(!InsertionService.needsPlainText("Hello, world. "))
  }

  @Test func inputOverTheLengthCapPassesThroughUntouched() {
    let long = String(repeating: "word period ", count: 6_000)
    #expect(long.utf8.count > DeterministicDictationFormatter.maxInputBytes)
    #expect(format(long) == long)
  }

  // MARK: - Continuation

  @Test func midSentenceContinuationStartsLowerCase() {
    #expect(format("Check the logs", after: "we need to ") == "check the logs")
    #expect(format("Check the logs", after: "first, ") == "check the logs")
    #expect(format("Next step", after: "Done. ") == "Next step")
    #expect(format("Next step", after: "Steps:\n") == "Next step")
    #expect(format("Next step", after: "") == "Next step")
    #expect(format("Next step", after: nil) == "Next step")
  }

  @Test func continuationKeepsNamesTheUserCapitalised() {
    for word in ["API", "I", "I'm", "Monday", "iPhone", "McDonald"] {
      #expect(format("\(word) works", after: "and ") == "\(word) works", "\(word)")
    }
    #expect(format("Sarah said yes", after: "then ", keep: ["Sarah Connor"]) == "Sarah said yes")
  }

  @Test func continuationAddsASpaceOnlyAfterAWordOrMark() {
    #expect(format("Check it", after: "we need to") == " check it")
    #expect(format("Next", after: "Done.") == " Next")
    #expect(format("Next", after: "(") == "Next")
    #expect(format("new line next", after: "word") == "\nNext")
  }

  // MARK: - Budget

  /// About 0.4 ms in an optimised build and 0.8 ms unoptimised on an idle Mac. The unoptimised
  /// test host under parallel load can take a few ms, so the bound here only catches a slide
  /// into per-token allocation or quadratic work.
  @Test func fiveHundredWordsFormatWellWithinBudget() {
    let sentence = "the trial period ends on Friday comma so we need to ship period new line "
    let words = sentence.split(separator: " ").count
    let text = String(repeating: sentence, count: 500 / words + 1)
    #expect(text.split(separator: " ").count >= 500)
    let clock = ContinuousClock()
    var fastest = Duration.seconds(1)
    for _ in 0..<20 {
      let elapsed = clock.measure { _ = format(text, after: "and ") }
      fastest = min(fastest, elapsed)
    }
    #expect(fastest < .milliseconds(10), "\(fastest)")
  }

  // MARK: - Dictation pipeline

  private static let spoken =
    "book the room for Tuesday scratch that book it for Wednesday new line "
    + "the trial period ends on the 15th full stop"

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

  @Test func cleanupOffWithTheSettingFormatsTheDictation() async throws {
    #expect(try await runDictation(llmEnabled: false, formatting: true)
      == ["Book it for Wednesday\nThe trial period ends on the 15th. "])
  }

  @Test func settingOffOrCleanupOnLeavesTheWordsAsSpoken() async throws {
    #expect(try await runDictation(llmEnabled: false, formatting: false) == [Self.spoken + " "])
    // Cleanup on (here it fails without a key): the formatter never runs.
    #expect(try await runDictation(llmEnabled: true, formatting: true) == [Self.spoken + " "])
  }
}
