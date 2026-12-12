import AppKit
import Testing
@testable import WonderWhisper

/// `HermesMarkdownView` renders each text once instead of on every SwiftUI re-render.
@MainActor
struct HermesMarkdownRenderCacheTests {
  /// Unique per test, so other tests' renderings never answer for these.
  private let tag = UUID().uuidString

  @Test func markdownIsRenderedOnceAndMatchesADirectRendering() {
    let markdown = "| A | B |\n| --- | --- |\n| \(tag) | two |"
    let first = HermesMarkdownRenderCache.markdown(markdown)
    let second = HermesMarkdownRenderCache.markdown(markdown)
    #expect(first === second)
    // Table cells hold a fresh NSTextTable per rendering (equal by identity only), so the
    // text and its extent are compared.
    let direct = HermesMarkdownContent.nsAttributedString(from: markdown)
    #expect(first.string == direct.string)
    #expect(first.length == direct.length)
  }

  @Test func htmlIsParsedOnceAndMatchesADirectParse() throws {
    let html = "<p><b>Bold</b> \(tag)</p><ul><li>one</li></ul>"
    let first = try #require(HermesMarkdownRenderCache.html(html))
    let second = try #require(HermesMarkdownRenderCache.html(html))
    #expect(first === second)
    let direct = try #require(HermesMarkdownContent.htmlAttributedString(from: html))
    #expect(first.string == direct.string)
  }

  @Test func swiftUITextRenderingMatchesADirectRendering() {
    let markdown = "**Bold** and `code` \(tag)"
    let direct = HermesMarkdownContent.attributedString(from: markdown)
    #expect(HermesMarkdownRenderCache.text(markdown) == direct)
    #expect(HermesMarkdownRenderCache.text(markdown) == HermesMarkdownRenderCache.text(markdown))
  }
}
