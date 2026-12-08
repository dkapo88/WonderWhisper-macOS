import Foundation
import Testing
@testable import WonderWhisper

/// Pins the behaviour of the repeated `DictationViewModel` plumbing: the API key savers, the
/// Simple prompt mutators and the Beeper transcript post-processing early exits. Keychain access
/// is the in-memory test store; defaults are the scratch suite.
@Suite(.serialized)
@MainActor
struct DictationViewModelBoilerplateTests {
  enum KeySaver: CaseIterable, CustomStringConvertible {
    case groq, openRouter, vercelGateway, soniox, xai, cohere

    var description: String { label }

    var alias: String {
      switch self {
      case .groq: return AppConfig.groqAPIKeyAlias
      case .openRouter: return AppConfig.openrouterAPIKeyAlias
      case .vercelGateway: return AppConfig.vercelGatewayAPIKeyAlias
      case .soniox: return AppConfig.sonioxAPIKeyAlias
      case .xai: return AppConfig.xaiAPIKeyAlias
      case .cohere: return AppConfig.cohereAPIKeyAlias
      }
    }

    var label: String {
      switch self {
      case .groq: return "Groq"
      case .openRouter: return "OpenRouter"
      case .vercelGateway: return "Vercel AI Gateway"
      case .soniox: return "Soniox"
      case .xai: return "xAI"
      case .cohere: return "Cohere"
      }
    }

    var sampleKey: String {
      self == .groq ? "gsk_madeUpKey0123456789abcdef" : "made-up-key-\(label.count)"
    }

    var postsCredentialNotification: Bool { self == .openRouter || self == .vercelGateway }

    @MainActor
    func save(_ value: String, on vm: DictationViewModel) {
      switch self {
      case .groq: vm.saveGroqApiKey(value)
      case .openRouter: vm.saveOpenRouterKey(value)
      case .vercelGateway: vm.saveVercelGatewayKey(value)
      case .soniox: vm.saveSonioxApiKey(value)
      case .xai: vm.saveXaiApiKey(value)
      case .cohere: vm.saveCohereApiKey(value)
      }
    }
  }

  private final class NotificationCounter {
    var count = 0
  }

  private func observeCredentialChanges(_ counter: NotificationCounter) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(
      forName: .llmCredentialsDidChange, object: nil, queue: nil
    ) { _ in counter.count += 1 }
  }

  // MARK: - API key savers

  @Test(arguments: KeySaver.allCases)
  func savingAKeyStoresItAndSaysSo(saver: KeySaver) {
    let keychain = KeychainService()
    keychain.deleteSecret(forKey: saver.alias)
    defer { keychain.deleteSecret(forKey: saver.alias) }
    let counter = NotificationCounter()
    let observer = observeCredentialChanges(counter)
    defer { NotificationCenter.default.removeObserver(observer) }
    let vm = DictationViewModel()

    saver.save("  \(saver.sampleKey)\n", on: vm)

    #expect(keychain.getSecret(forKey: saver.alias) == saver.sampleKey)
    #expect(vm.settingsNotice == "\(saver.label) API key saved.")
    #expect(counter.count == (saver.postsCredentialNotification ? 1 : 0))
  }

  @Test(arguments: KeySaver.allCases)
  func savingAnEmptyKeyKeepsTheOldOneAndReportsTheError(saver: KeySaver) {
    let keychain = KeychainService()
    try? keychain.setSecret("made-up-previous-key", forKey: saver.alias)
    defer { keychain.deleteSecret(forKey: saver.alias) }
    let counter = NotificationCounter()
    let observer = observeCredentialChanges(counter)
    defer { NotificationCenter.default.removeObserver(observer) }
    let vm = DictationViewModel()

    saver.save("   ", on: vm)

    #expect(keychain.getSecret(forKey: saver.alias) == "made-up-previous-key")
    if saver == .groq {
      #expect(vm.settingsNotice == KeychainServiceError.invalidGroqKey.localizedDescription)
    } else {
      #expect(
        vm.settingsNotice
          == "Could not save \(saver.label) API key: "
          + KeychainServiceError.emptySecret.localizedDescription
      )
    }
    #expect(counter.count == 0)
  }

  @Test func groqKeyWithoutTheExpectedShapeIsRefused() {
    let keychain = KeychainService()
    keychain.deleteSecret(forKey: AppConfig.groqAPIKeyAlias)
    defer { keychain.deleteSecret(forKey: AppConfig.groqAPIKeyAlias) }
    let vm = DictationViewModel()

    vm.saveGroqApiKey("not-a-groq-key")

    #expect(keychain.getSecret(forKey: AppConfig.groqAPIKeyAlias) == nil)
    #expect(vm.settingsNotice == KeychainServiceError.invalidGroqKey.localizedDescription)
  }

  // MARK: - Simple prompt mutators

  private static let settingsKeys = [
    SimpleDefaultsKey.dictationSettings,
    SimpleDefaultsKey.commandSettings,
  ]

  private func read(_ vm: DictationViewModel, _ kind: SimplePromptKind) -> SimplePromptSettings {
    kind == .dictation ? vm.simpleDictation : vm.simpleCommand
  }

  private func persisted(_ kind: SimplePromptKind) -> SimplePromptSettings? {
    let key = kind == .dictation
      ? SimpleDefaultsKey.dictationSettings : SimpleDefaultsKey.commandSettings
    return AppConfig.defaults.data(forKey: key)
      .flatMap { try? JSONDecoder().decode(SimplePromptSettings.self, from: $0) }
  }

  /// The settings are written from a main-actor hop after the property changes.
  private func waitForPersisted(_ kind: SimplePromptKind, _ expected: SimplePromptSettings) async {
    for _ in 0..<150 {
      if persisted(kind) == expected { return }
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test(arguments: [SimplePromptKind.dictation, .command])
  func flagAndShortcutSettersChangeOnlyTheirKindAndPersist(kind: SimplePromptKind) async {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    let other: SimplePromptKind = kind == .dictation ? .command : .dictation
    let otherBefore = read(vm, other)
    let start = read(vm, kind)

    vm.setSimpleScreenContext(!start.enableScreenContext, for: kind)
    var expected = start
    expected.enableScreenContext.toggle()
    #expect(read(vm, kind) == expected)

    vm.setSimpleClipboard(!start.enableClipboardContext, for: kind)
    expected.enableClipboardContext.toggle()
    #expect(read(vm, kind) == expected)

    vm.setSimpleSelectedText(!start.enableSelectedText, for: kind)
    expected.enableSelectedText.toggle()
    #expect(read(vm, kind) == expected)

    vm.setSimpleActiveTextField(!start.enableActiveTextField, for: kind)
    expected.enableActiveTextField.toggle()
    #expect(read(vm, kind) == expected)

    vm.setSimpleSelection(.backslash, for: kind)
    expected.selection = .backslash
    #expect(read(vm, kind) == expected)

    #expect(read(vm, other) == otherBefore)
    await waitForPersisted(kind, expected)
    #expect(persisted(kind) == expected)
  }

  @Test(arguments: [SimplePromptKind.dictation, .command])
  func settingTheCurrentValueWritesNothing(kind: SimplePromptKind) async throws {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    let start = read(vm, kind)

    vm.setSimpleScreenContext(start.enableScreenContext, for: kind)
    vm.setSimpleClipboard(start.enableClipboardContext, for: kind)
    vm.setSimpleSelectedText(start.enableSelectedText, for: kind)
    vm.setSimpleActiveTextField(start.enableActiveTextField, for: kind)
    vm.setSimpleSelection(start.selection, for: kind)
    vm.updateSimpleHeader(kind: kind, text: start.header)
    vm.updateSimpleFooter(kind: kind, text: start.footer)
    vm.updateSimpleRules(kind: kind, text: start.rules)
    try await Task.sleep(for: .milliseconds(150))

    #expect(read(vm, kind) == start)
    #expect(persisted(kind) == nil)
  }

  @Test(arguments: [SimplePromptKind.dictation, .command])
  func textUpdatesAndRestoresRoundTripThroughDefaults(kind: SimplePromptKind) async {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    var expected = read(vm, kind)

    vm.updateSimpleHeader(kind: kind, text: "Made-up header")
    vm.updateSimpleFooter(kind: kind, text: "Made-up footer")
    vm.updateSimpleRules(kind: kind, text: "- Made-up rule")
    expected.header = "Made-up header"
    expected.footer = "Made-up footer"
    expected.rules = "- Made-up rule"
    #expect(read(vm, kind) == expected)
    await waitForPersisted(kind, expected)
    #expect(persisted(kind) == expected)

    vm.restoreSimpleHeader(for: kind)
    expected.header = SimpleModeDefaults.systemHeader(for: kind)
    #expect(read(vm, kind) == expected)
    vm.restoreSimpleFooter(for: kind)
    expected.footer = SimpleModeDefaults.systemFooter(for: kind)
    #expect(read(vm, kind) == expected)
    vm.restoreSimpleRules(for: kind)
    expected.rules = SimpleModeDefaults.defaultRules(for: kind)
    #expect(read(vm, kind) == expected)
    await waitForPersisted(kind, expected)
    #expect(persisted(kind) == expected)
  }

  @Test func emptiedTextStaysEmptyAndRestoreBringsTheDefaultBack() {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()

    vm.updateSimpleHeader(kind: .command, text: "")
    #expect(vm.simpleCommand.header == "")
    vm.restoreSimpleHeader(for: .command)
    #expect(vm.simpleCommand.header == SimpleModeDefaults.systemHeader(for: .command))
    #expect(vm.simpleDictation.header == SimpleModeDefaults.systemHeader(for: .dictation))
  }

  @Test func applyingATemplateSetsOnlyTheDictationRulesAndFooter() {
    defer { Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.settingsKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    let template = SimplePromptTemplate(
      name: "Made-up template", rules: "- Template rule", footer: "Template footer", source: .custom
    )
    vm.customDictationPromptTemplates = [template]
    let commandBefore = vm.simpleCommand
    var expected = vm.simpleDictation
    expected.rules = template.rules
    expected.footer = template.footer

    vm.applyDictationPromptTemplate(id: template.id)

    #expect(vm.selectedDictationPromptTemplateID == template.id)
    #expect(vm.simpleDictation == expected)
    #expect(vm.simpleCommand == commandBefore)

    vm.applyDictationPromptTemplate(id: UUID())
    #expect(vm.simpleDictation == expected, "an unknown template id changes nothing")
  }

  // MARK: - Beeper post-processing

  private static let beeperKeys = [
    SimpleDefaultsKey.beeperPostProcessingEnabled, SimpleDefaultsKey.llmEnabled,
  ]

  private func turn(selected: String? = nil) -> DictationController.TranscriptionOnlyResult {
    DictationController.TranscriptionOnlyResult(
      fileURL: nil, appName: nil, bundleID: nil, transcript: "", screenContext: nil,
      screenContextMethod: nil, selectedText: selected, activeTextField: nil,
      transcriptionModel: "made-up-model", transcriptionSeconds: 0, totalSeconds: 0
    )
  }

  @Test func postProcessingOffReturnsTheTrimmedTranscript() async {
    defer { Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    vm.beeperPostProcessingEnabled = false

    let result = await vm.postProcessBeeperTranscriptIfNeeded("  hello there \n", turn: turn())

    #expect(result == "hello there")
    #expect(vm.settingsNotice == nil)
  }

  @Test func postProcessingWithTheCleanupModelOffReturnsTheTrimmedTranscript() async {
    defer { Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) } }
    Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    let vm = DictationViewModel()
    vm.beeperPostProcessingEnabled = true
    vm.simpleLLMEnabled = false

    let result = await vm.postProcessBeeperTranscriptIfNeeded(" hi \n", turn: turn())

    #expect(result == "hi")
    #expect(vm.settingsNotice == nil)
  }

  @Test func aFailedCleanupSendsTheRawTranscriptAndSaysSo() async {
    defer {
      Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
      KeychainService().deleteSecret(forKey: AppConfig.openrouterAPIKeyAlias)
    }
    Self.beeperKeys.forEach { AppConfig.defaults.removeObject(forKey: $0) }
    // No key stored, so the request fails before it leaves the process.
    KeychainService().deleteSecret(forKey: AppConfig.openrouterAPIKeyAlias)
    let vm = DictationViewModel()
    vm.beeperPostProcessingEnabled = true
    #expect(vm.simpleLLMEnabled)

    let result = await vm.postProcessBeeperTranscriptIfNeeded(
      "  keep this raw \n", turn: turn(selected: "made-up selection")
    )

    #expect(result == "keep this raw")
    #expect(vm.settingsNotice == "Beeper post-processing failed; sent raw transcript.")
  }
}
