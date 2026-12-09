import Foundation
import Testing
@testable import WonderWhisper

/// The focused field and the selection are bounded before they reach the cleanup prompt: a long
/// field is cut to a window around the cursor, a long selection to the clipboard's limit.
struct PromptBuilderContextCapTests {
  private static let limit = PromptBuilder.activeTextFieldCharacterLimit
  private static let earlier = PromptBuilder.activeTextFieldEarlierOmitted
  private static let later = PromptBuilder.activeTextFieldLaterOmitted

  /// "0000|0001|…": every stretch of the text can be told apart. 4,000 numbers is 19,999
  /// characters, and number `n` starts at character `5 n`.
  private static func numbered(_ count: Int = 4_000) -> String {
    (0..<count).map { String(format: "%04d", $0) }.joined(separator: "|")
  }

  /// The excerpt without the notes that mark a cut side.
  private static func body(of excerpt: String) -> String {
    var text = excerpt
    if text.hasPrefix(earlier + "\n") { text.removeFirst(earlier.count + 1) }
    if text.hasSuffix("\n" + later) { text.removeLast(later.count + 1) }
    return text
  }

  @Test func aFieldThatFitsIsSentWholeWhereverTheCursorIs() {
    let text = "  Draft reply to Tamsin  "
    let cursors: [Int?] = [nil, 0, 5, 9_999, -3]
    for cursor in cursors {
      #expect(PromptBuilder.cappedActiveTextField(text, cursor: cursor) == "Draft reply to Tamsin")
    }
    let atLimit = String(repeating: "a", count: Self.limit)
    #expect(PromptBuilder.cappedActiveTextField(atLimit, cursor: 10) == atLimit)
  }

  @Test func aLongFieldKeepsTheTextAroundTheCursorNotItsHead() throws {
    let text = Self.numbered()
    // The cursor sits right after "2000|", in the middle of the document.
    let cursor = try #require(text.range(of: "|2000|")).upperBound.utf16Offset(in: text)
    let excerpt = PromptBuilder.cappedActiveTextField(text, cursor: cursor)

    #expect(excerpt.hasPrefix(Self.earlier + "\n"))
    #expect(excerpt.hasSuffix("\n" + Self.later))
    let body = Self.body(of: excerpt)
    #expect(body.count == Self.limit)
    // Both sides of the cursor are there; the start and the end of the document are not.
    #expect(body.contains("|1999|2000|2001|"))
    #expect(!body.contains("0000|0001"))
    #expect(!body.contains("3999"))
    // Most of the window is what was written before the cursor.
    let after = try #require(body.range(of: "|2000|")).upperBound
    #expect(body[after...].count == PromptBuilder.activeTextFieldTrailingCharacters)
    #expect(body[..<after].count == Self.limit - PromptBuilder.activeTextFieldTrailingCharacters)
  }

  @Test func anUnknownCursorIsTreatedAsTheEndOfTheText() {
    let text = Self.numbered()
    let cursors: [Int?] = [nil, text.utf16.count, text.utf16.count + 50, -1]
    for cursor in cursors {
      let excerpt = PromptBuilder.cappedActiveTextField(text, cursor: cursor)
      #expect(excerpt.hasPrefix(Self.earlier + "\n"))
      #expect(!excerpt.contains(Self.later))
      #expect(excerpt.hasSuffix("|3998|3999"))
      #expect(Self.body(of: excerpt).count == Self.limit)
    }
  }

  @Test func aCursorAtTheStartKeepsTheHead() {
    let excerpt = PromptBuilder.cappedActiveTextField(Self.numbered(), cursor: 0)
    #expect(excerpt.hasPrefix("0000|0001|"))
    #expect(!excerpt.contains(Self.earlier))
    #expect(excerpt.hasSuffix("\n" + Self.later))
    #expect(Self.body(of: excerpt).count == Self.limit)
  }

  @Test func aShortSideGivesItsShareToTheOther() {
    // 100 characters before the cursor: the other 5,900 come from after it.
    let excerpt = PromptBuilder.cappedActiveTextField(Self.numbered(), cursor: 100)
    #expect(excerpt.hasPrefix("0000|0001|"))
    #expect(!excerpt.contains(Self.earlier))
    #expect(Self.body(of: excerpt).count == Self.limit)

    // 1,000 characters after the cursor: the other 5,000 come from before it.
    let text = Self.numbered()
    let nearEnd = PromptBuilder.cappedActiveTextField(text, cursor: text.utf16.count - 1_000)
    #expect(nearEnd.hasSuffix("|3998|3999"))
    #expect(!nearEnd.contains(Self.later))
    #expect(Self.body(of: nearEnd).count == Self.limit)
  }

  @Test func aCursorInsideACharacterNeverSplitsIt() {
    let family = "👨‍👩‍👧"
    let text = String(repeating: "a", count: 7_000) + family + String(repeating: "b", count: 7_000)
    // One UTF-16 unit into the emoji: the cut moves to the start of the whole character.
    let excerpt = PromptBuilder.cappedActiveTextField(text, cursor: 7_001)
    let body = Self.body(of: excerpt)
    #expect(body.contains("a" + family + "b"))
    #expect(body.count == Self.limit)
    #expect(body.unicodeScalars.allSatisfy { $0 != "\u{FFFD}" })
  }

  @Test func aLongSelectionIsCutToTheClipboardLimit() {
    #expect(PromptBuilder.selectedTextCharacterLimit == 12_000)
    #expect(PromptBuilder.cappedSelectedText("  a short selection \n") == "a short selection")
    let exact = String(repeating: "s", count: 12_000)
    #expect(PromptBuilder.cappedSelectedText(exact) == exact)

    let long = String(repeating: "s", count: 15_000) + "TAIL"
    let capped = PromptBuilder.cappedSelectedText(long)
    #expect(capped.hasPrefix(exact + "\n["))
    #expect(capped.hasSuffix("[Selected text truncated to 12000 characters.]"))
    #expect(!capped.contains("TAIL"))
  }

  @Test func theUserMessageCarriesTheCappedContextInTheSameOrder() throws {
    let field = Self.numbered()
    let cursor = try #require(field.range(of: "|2000|")).upperBound.utf16Offset(in: field)
    let message = PromptBuilder.buildUserMessage(
      transcription: "add a line about the launch",
      selectedText: String(repeating: "s", count: 15_000),
      activeTextField: field,
      activeTextFieldCursor: cursor,
      appName: "Notes",
      screenContents: nil,
      customVocabulary: nil
    )
    #expect(message.contains("<ACTIVE_TEXT_FIELD>\n" + Self.earlier + "\n"))
    #expect(message.contains(Self.later + "\n</ACTIVE_TEXT_FIELD>"))
    #expect(message.contains("|1999|2000|2001|"))
    #expect(message.contains("[Selected text truncated to 12000 characters.]\n</SELECTED_TEXT>"))
    // 20,000 + 15,000 characters of context went in; well under that comes out.
    #expect(message.count < 19_000)
    // The transcript still comes first, the reference material after it.
    let input = try #require(message.range(of: "<INPUT>"))
    let transcript = try #require(message.range(of: "add a line about the launch"))
    let context = try #require(message.range(of: "<ACTIVE_TEXT_FIELD>"))
    #expect(input.lowerBound < transcript.lowerBound)
    #expect(transcript.lowerBound < context.lowerBound)
  }
}
