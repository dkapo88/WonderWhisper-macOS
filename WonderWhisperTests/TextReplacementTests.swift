import Foundation
import Testing
@testable import WonderWhisper

/// Whole-word replacement rules, including text where Characters and UTF-16 units differ.
struct TextReplacementTests {
  @Test func emojiBeforeEveryMatchDoesNotShiftLaterReplacements() {
    let corrected = TextReplacement.apply(
      to: "👍🏽 teh plan, 👨‍👩‍👧 teh team, 🇳🇿 teh end",
      withRules: "teh -> the"
    )

    #expect(corrected == "👍🏽 the plan, 👨‍👩‍👧 the team, 🇳🇿 the end")
  }

  @Test func combiningCharactersAndLongerReplacementsKeepTheirPlace() {
    let corrected = TextReplacement.apply(
      to: "Cafe\u{301} gpt then gpt and e\u{301}clair gpt",
      withRules: "gpt -> GPT-5 model"
    )

    #expect(corrected == "Cafe\u{301} GPT-5 model then GPT-5 model and e\u{301}clair GPT-5 model")
  }

  @Test func replacementTextIsInsertedLiterally() {
    let corrected = TextReplacement.apply(
      to: "price is dollars and path is root",
      withRules: "dollars -> $1.00\nroot -> C:\\\\Users\\$0"
    )

    #expect(corrected == "price is $1.00 and path is C:\\\\Users\\$0")
  }

  @Test func matchesAreCaseInsensitiveWholeWordsOnly() {
    let corrected = TextReplacement.apply(
      to: "Color, COLOR and colorful",
      withRules: "color -> colour"
    )

    #expect(corrected == "colour, colour and colorful")
  }

  @Test func changedRulesTextIsRecompiledAndRulesApplyInOrder() {
    let text = "alpha beta"
    #expect(TextReplacement.apply(to: text, withRules: "alpha -> one") == "one beta")
    #expect(TextReplacement.apply(to: text, withRules: "beta -> two") == "alpha two")
    #expect(TextReplacement.apply(to: text, withRules: "alpha -> beta\nbeta -> gamma") == "gamma gamma")
    #expect(TextReplacement.apply(to: text, withRules: "") == text)
  }
}
