import Foundation
import Carbon.HIToolbox
import Testing
@testable import WonderWhisper

struct PasteDeliveryTests {

  @Test func pasteMenuItemMatchesTitleOrCommandCharacter() {
    #expect(InsertionService.isPasteMenuItem(title: "Paste", cmdChar: "V"))
    #expect(InsertionService.isPasteMenuItem(title: "Paste and Match Style", cmdChar: nil))
    #expect(InsertionService.isPasteMenuItem(title: "Coller", cmdChar: "v"))
    #expect(!InsertionService.isPasteMenuItem(title: "Copy", cmdChar: "C"))
    #expect(!InsertionService.isPasteMenuItem(title: nil, cmdChar: nil))
  }

  @Test func pasteKeyCodePrefersAnsiVWhenItTypesV() {
    let qwerty: (CGKeyCode) -> String? = { $0 == CGKeyCode(kVK_ANSI_V) ? "v" : "x" }
    #expect(InsertionService.pasteKeyCode(commandCharacter: qwerty) == CGKeyCode(kVK_ANSI_V))
  }

  @Test func pasteKeyCodeFindsTheKeyThatTypesVOnAnotherLayout() {
    let dvorakLike: (CGKeyCode) -> String? = { $0 == CGKeyCode(kVK_ANSI_Period) ? "V" : "k" }
    #expect(InsertionService.pasteKeyCode(commandCharacter: dvorakLike) == CGKeyCode(kVK_ANSI_Period))
  }

  @Test func pasteKeyCodeFallsBackToAnsiVWithoutAMatch() {
    #expect(InsertionService.pasteKeyCode(commandCharacter: { _ in "м" }) == CGKeyCode(kVK_ANSI_V))
    #expect(InsertionService.pasteKeyCode(commandCharacter: { _ in nil }) == CGKeyCode(kVK_ANSI_V))
    #expect(InsertionService.pasteKeyCode(layoutData: Data()) == CGKeyCode(kVK_ANSI_V))
    #expect(InsertionService.pasteKeyCode(layoutData: Data([1, 2, 3])) == CGKeyCode(kVK_ANSI_V))
  }

  @MainActor
  @Test func pasteKeyCodeResolvesInstalledSystemLayouts() throws {
    let cases: [(String, CGKeyCode)] = [
      ("com.apple.keylayout.US", CGKeyCode(kVK_ANSI_V)),
      ("com.apple.keylayout.Dvorak", CGKeyCode(kVK_ANSI_Period)),
      ("com.apple.keylayout.DVORAK-QWERTYCMD", CGKeyCode(kVK_ANSI_V)),
      ("com.apple.keylayout.Russian", CGKeyCode(kVK_ANSI_V))
    ]
    for (identifier, expected) in cases {
      let source = try #require(Self.installedInputSource(identifier), "\(identifier) not installed")
      #expect(InsertionService.pasteKeyCode(inputSource: source) == expected, "\(identifier)")
    }
  }

  private static func installedInputSource(_ identifier: String) -> TISInputSource? {
    let filter = [kTISPropertyInputSourceID as String: identifier] as CFDictionary
    let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
    return list?.first
  }
}
