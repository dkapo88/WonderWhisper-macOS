import Foundation
import Testing
@testable import WonderWhisper

/// Issue #42: the Dictation and Command prompt editors (Header, Rules, Footer) must be able to
/// hold an empty value while the user edits. An empty part falls back to its default only when
/// the prompt is composed for use.
@Suite(.serialized)
struct SimplePromptEmptyEditTests {
  private static let settingsKeys = [
    SimpleDefaultsKey.dictationSettings,
    SimpleDefaultsKey.commandSettings
  ]

  private static func suite() -> (UserDefaults, String) {
    let name = "SimplePromptEmptyEditTests-\(UUID().uuidString)"
    return (UserDefaults(suiteName: name)!, name)
  }

  private static func key(for kind: SimplePromptKind) -> String {
    kind == .dictation ? SimpleDefaultsKey.dictationSettings : SimpleDefaultsKey.commandSettings
  }

  // MARK: - Editing binding

  @MainActor @Test(arguments: [SimplePromptKind.dictation, .command])
  func emptiedPromptPartsStayEmptyInTheViewModel(kind: SimplePromptKind) {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    let vm = DictationViewModel()
    let read = { kind == .dictation ? vm.simpleDictation : vm.simpleCommand }

    vm.updateSimpleRules(kind: kind, text: "")
    #expect(read().rules == "")
    vm.updateSimpleHeader(kind: kind, text: "")
    #expect(read().header == "")
    vm.updateSimpleFooter(kind: kind, text: "")
    #expect(read().footer == "")

    // Typing after emptying works normally.
    vm.updateSimpleRules(kind: kind, text: "- Made-up QA rule")
    #expect(read().rules == "- Made-up QA rule")
  }

  // MARK: - Persistence

  @MainActor @Test(arguments: [SimplePromptKind.dictation, .command])
  func savedEmptyPromptPartsLoadEmpty(kind: SimplePromptKind) throws {
    let (defaults, name) = Self.suite()
    defer { defaults.removePersistentDomain(forName: name) }
    var settings = SimpleModeDefaults.settings(for: kind)
    settings.rules = ""
    settings.header = ""
    settings.footer = ""
    defaults.set(try JSONEncoder().encode(settings), forKey: Self.key(for: kind))

    let loaded = DictationViewModel.loadSimpleSettings(for: kind, defaults: defaults)
    #expect(loaded.rules == "")
    #expect(loaded.header == "")
    #expect(loaded.footer == "")
  }

  @MainActor @Test func existingSavedPromptsAreUntouchedOnLoad() throws {
    let (defaults, name) = Self.suite()
    defer { defaults.removePersistentDomain(forName: name) }
    var settings = SimpleModeDefaults.settings(for: .dictation)
    settings.rules = "- Made-up custom rule"
    settings.header = "Made-up header"
    settings.footer = "Made-up footer"
    let data = try JSONEncoder().encode(settings)
    defaults.set(data, forKey: SimpleDefaultsKey.dictationSettings)

    let loaded = DictationViewModel.loadSimpleSettings(for: .dictation, defaults: defaults)
    #expect(loaded == settings)
    #expect(defaults.data(forKey: SimpleDefaultsKey.dictationSettings) == data)
  }

  // MARK: - Use time

  @Test(arguments: [SimplePromptKind.dictation, .command])
  func emptyPromptPartsUseTheirDefaultsWhenComposed(kind: SimplePromptKind) {
    var settings = SimpleModeDefaults.settings(for: kind)
    settings.rules = ""
    settings.header = "  \n"
    settings.footer = ""

    let effective = SimpleModeDefaults.effectiveSettings(settings, for: kind)
    #expect(effective.rules == SimpleModeDefaults.defaultRules(for: kind))
    #expect(effective.header == SimpleModeDefaults.systemHeader(for: kind))
    #expect(effective.footer == SimpleModeDefaults.systemFooter(for: kind))
    #expect(
      SimplePromptComposer.systemPrompt(settings: effective)
        == SimplePromptComposer.systemPrompt(settings: SimpleModeDefaults.settings(for: kind))
    )
  }

  @Test func customPromptPartsAreKeptWhenComposed() {
    var settings = SimpleModeDefaults.settings(for: .dictation)
    settings.rules = "- Made-up rule"
    settings.header = "Made-up header"
    settings.footer = ""

    let effective = SimpleModeDefaults.effectiveSettings(settings, for: .dictation)
    #expect(effective.rules == "- Made-up rule")
    #expect(effective.header == "Made-up header")
    #expect(effective.footer == SimpleModeDefaults.systemFooter(for: .dictation))
  }
}
