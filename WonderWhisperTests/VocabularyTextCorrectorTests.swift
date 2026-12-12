import Foundation
import Testing
@testable import WonderWhisper

/// Near-miss vocabulary correction and the bounded edit distance behind it.
struct VocabularyTextCorrectorTests {
  @Test func boundedDistanceIsExactWithinTheLimitAndCappedPastIt() {
    func distance(_ lhs: String, _ rhs: String, _ limit: Int) -> Int {
      BoundedEditDistance.distance(Array(lhs), Array(rhs), maxDistance: limit)
    }
    #expect(distance("kitten", "kitten", 2) == 0)
    #expect(distance("kitten", "sitten", 2) == 1)
    #expect(distance("kitten", "sitting", 3) == 3)
    #expect(distance("kitten", "sitting", 2) == 3)
    #expect(distance("abcdefgh", "zyxwvuts", 2) == 3)
    #expect(distance("short", "muchlongerword", 2) == 3)
    #expect(distance("", "abc", 5) == 3)
    #expect(distance("café", "cafe", 1) == 1)
  }

  @Test func repliesAreUnchangedAcrossVocabularyChanges() {
    let text = "Talk to Ezipay and McKenzie about Hapanna."
    #expect(VocabularyTextCorrector.apply(to: text, vocabulary: "Ezypay")
      == "Talk to Ezypay and McKenzie about Hapanna.")
    #expect(VocabularyTextCorrector.apply(to: text, vocabulary: "Makenzie, Hapana")
      == "Talk to Ezipay and Makenzie about Hapana.")
    #expect(VocabularyTextCorrector.apply(to: text, vocabulary: "") == text)
  }

  @Test func correctionsAroundEmojiLandInPlace() {
    let corrected = VocabularyTextCorrector.apply(
      to: "👨‍👩‍👧 Ezipay 🇳🇿 then Makenzy ✅",
      vocabulary: "Ezypay, Makenzie"
    )

    #expect(corrected == "👨‍👩‍👧 Ezypay 🇳🇿 then Makenzie ✅")
  }

  @Test func multiWordShortAndCommonWordsAreLeftAlone() {
    let text = "This report should go to Acme Corp and Bob."
    #expect(VocabularyTextCorrector.apply(to: text, vocabulary: "Acme Corps, Bab, Repart") == text)
  }
}
