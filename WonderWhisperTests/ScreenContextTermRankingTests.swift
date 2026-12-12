import Foundation
import Testing
@testable import WonderWhisper

/// Term extraction from screen text: ranking is unchanged by the linear location bookkeeping,
/// and dense screens stay fast.
struct ScreenContextTermRankingTests {
  @Test func termsSeenFirstRankFirstWhenScoresTie() {
    func order(_ text: String) -> [String] {
      ScreenContextTermExtractor.extract(from: text, limit: 10)
        .filter { $0 == "ZQX-11" || $0 == "QQZ-22" }
    }

    #expect(order("see ZQX-11 then QQZ-22 later") == ["ZQX-11", "QQZ-22"])
    #expect(order("see QQZ-22 then ZQX-11 later") == ["QQZ-22", "ZQX-11"])
  }

  @Test func emojiAndAccentsBeforeTermsKeepFirstSeenOrder() {
    func order(_ text: String) -> [String] {
      ScreenContextTermExtractor.extract(from: text, limit: 10)
        .filter { $0 == "ZQX-11" || $0 == "QQZ-22" }
    }

    // Grapheme clusters of many UTF-16 units sit before, between and after the terms.
    #expect(order("👨‍👩‍👧🇳🇿 see ZQX-11 é 👍🏽 then QQZ-22 later") == ["ZQX-11", "QQZ-22"])
    #expect(order("👨‍👩‍👧🇳🇿 see QQZ-22 é 👍🏽 then ZQX-11 later") == ["QQZ-22", "ZQX-11"])
    let decorated = ScreenContextTermExtractor.extract(
      from: "👨‍👩‍👧 Ticket ABC-123 🇳🇿 for Orbitron é and Velmora",
      limit: 10
    )
    #expect(decorated.contains("ABC-123"))
    #expect(decorated.contains("Orbitron"))
  }

  @Test func versionAndRomanNumeralTokensAreFilteredAsBefore() {
    let terms = ScreenContextTermExtractor.extract(
      from: "Release v2.1 of Saturnix with XII notes and MLX42 build",
      limit: 20
    )

    #expect(terms.contains("Saturnix"))
    #expect(terms.contains("MLX42"))
    #expect(!terms.contains("XII"))
  }

  @Test func aDenseScreenIsExtractedInLinearTime() {
    let line = "Project Atlas ships APP-4821 with Orion-Beta via SDK2 for Northwind Traders. "
    let text = String(repeating: line, count: 600) // ~48 KB, ~7,000 tokens
    let start = Date()
    let terms = ScreenContextTermExtractor.extract(from: text, limit: 40)
    let elapsed = Date().timeIntervalSince(start)

    #expect(terms.contains("APP-4821"))
    #expect(elapsed < 5, "extraction took \(elapsed) s")
  }
}
