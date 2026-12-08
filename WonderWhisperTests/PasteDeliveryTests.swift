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

  // Menu fixture: element ids, children per id, facts per item id.
  private struct Menu {
    var children: [String: [String]] = [:]
    var facts: [String: InsertionService.MenuItemFacts] = [:]
    var failedFacts: Set<String> = []
    var failedChildren: Set<String> = []

    static func item(_ title: String, _ char: String?, mods: Int? = 0, enabled: Bool = true)
      -> InsertionService.MenuItemFacts {
      .init(isMenuItem: true, title: title, cmdChar: char, cmdModifiers: mods, enabled: enabled)
    }

    /// Apple menu, File menu, Edit menu with the given items (ids are their keys).
    init(file: [(String, InsertionService.MenuItemFacts)] = [], edit: [(String, InsertionService.MenuItemFacts)]) {
      children = ["bar": ["apple", "file", "edit"], "apple": ["appleMenu"], "appleMenu": [],
                  "file": ["fileMenu"], "fileMenu": file.map(\.0),
                  "edit": ["editMenu"], "editMenu": edit.map(\.0)]
      for (id, fact) in file + edit { facts[id] = fact }
    }

    func find(budget: TimeInterval = 0.06, now: @escaping () -> TimeInterval = { 0 }) -> String? {
      InsertionService.topLevelPasteMenuItem(
        in: "bar", budget: budget, now: now,
        children: { id, _ in failedChildren.contains(id) ? nil : children[id] ?? [] },
        facts: { id, _ in failedFacts.contains(id) ? nil : facts[id] })
    }
  }

  @Test func shallowScanPicksTheOnePlainEnabledPaste() {
    let menu = Menu(edit: [("copy", Menu.item("Copy", "C")), ("paste", Menu.item("Paste", "V")),
                           ("style", Menu.item("Paste and Match Style", "V", mods: 3))])
    #expect(menu.find() == "paste")
  }

  @Test func shallowPasteAndMatchStyleWithNestedPlainPasteLeavesItToTheFullWalk() {
    // Plain Paste lives only in a submenu, so main's walk finds it; the scan must not pick Style.
    var menu = Menu(edit: [("clip", Menu.item("Clipboard", nil, mods: nil)),
                           ("style", Menu.item("Paste and Match Style", "V", mods: 3))])
    menu.children["clip"] = ["clipMenu"]
    menu.children["clipMenu"] = ["nested"]
    menu.facts["nested"] = Menu.item("Paste", "V")
    #expect(menu.find() == nil)
  }

  @Test func pasteLikeItemAheadOfPlainPasteLeavesItToTheFullWalk() {
    let menu = Menu(edit: [("style", Menu.item("Paste and Match Style", "V", mods: 3)),
                           ("paste", Menu.item("Paste", "V"))])
    #expect(menu.find() == nil)
  }

  @Test func disabledShallowPasteIsNeverPicked() {
    let menu = Menu(edit: [("paste", Menu.item("Paste", "V", enabled: false))])
    #expect(menu.find() == nil)
  }

  @Test func twoPlainPastesAreAmbiguous() {
    let menu = Menu(file: [("filePaste", Menu.item("Paste Item", "V"))],
                    edit: [("paste", Menu.item("Paste", "V"))])
    #expect(menu.find() == nil)
  }

  @Test func aFailedReadAnywhereDiscardsTheFastPath() {
    var menu = Menu(edit: [("copy", Menu.item("Copy", "C")), ("paste", Menu.item("Paste", "V"))])
    #expect(menu.find() == "paste")
    menu.failedFacts = ["copy"]
    #expect(menu.find() == nil)
    menu.failedFacts = []
    menu.failedChildren = ["fileMenu"]
    #expect(menu.find() == nil)
  }

  @Test func exceedingTheBudgetDiscardsTheFastPath() {
    let menu = Menu(edit: [("copy", Menu.item("Copy", "C")), ("paste", Menu.item("Paste", "V"))])
    var clock: TimeInterval = 0
    // Each read advances the clock 20 ms; the scan needs more than three reads.
    let slow = { () -> TimeInterval in defer { clock += 0.02 }; return clock }
    #expect(menu.find(budget: 0.06, now: slow) == nil)
    clock = 0
    #expect(menu.find(budget: 1, now: slow) == "paste")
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
