import Foundation
import Testing
@testable import WonderWhisper

/// Launch work in `DictationViewModel`: no per-property defaults storm during `init`, each core
/// preference writes only its own key, the Parakeet defaults observer ignores unrelated writes,
/// and history/meeting sync is built at launch only when it is on.
@Suite(.serialized)
@MainActor
struct DictationViewModelLaunchTests {
  @Test func initFinishesWithSideEffectsEnabled() {
    let vm = DictationViewModel()
    #expect(!vm.isInitializing)
  }

  @Test func initLeavesTheCorePreferencesStoredAsSettled() {
    let vm = DictationViewModel()
    let defaults = AppConfig.defaults
    #expect(defaults.string(forKey: "transcription.model") == vm.transcriptionModel)
    #expect(defaults.object(forKey: "llm.enabled") as? Bool == vm.llmEnabled)
    #expect(defaults.string(forKey: "llm.model") == vm.llmModel)
    #expect(
      defaults.string(forKey: "screenContext.captureMode") == vm.screenContextCaptureMode.rawValue
    )
  }

  @Test func changingOnePreferenceWritesOnlyItsOwnKey() {
    let vm = DictationViewModel()
    let defaults = AppConfig.defaults
    let siblingKey = "llm.openrouter.routing"
    let original = defaults.object(forKey: siblingKey)
    defer { defaults.set(original, forKey: siblingKey) }
    // A value the view model does not hold: the old write-everything path overwrote it.
    defaults.set("sibling-sentinel", forKey: siblingKey)

    vm.vocabCustom = "Luis\nKubernetes"

    #expect(defaults.string(forKey: "vocab.custom") == "Luis\nKubernetes")
    #expect(defaults.string(forKey: siblingKey) == "sibling-sentinel")
  }

  @Test func parakeetObserverIgnoresUnrelatedDefaultsWrites() async throws {
    let vm = DictationViewModel()
    // Let any observer delivery from init's own writes drain first.
    try await Task.sleep(nanoseconds: 50_000_000)
    _ = vm.parakeetDefaultsDidChange()

    AppConfig.defaults.set(UUID().uuidString, forKey: "tests.unrelated.key")
    defer { AppConfig.defaults.removeObject(forKey: "tests.unrelated.key") }
    #expect(!vm.parakeetDefaultsDidChange())
  }

  @Test func parakeetObserverActsOnAModelChange() async throws {
    let vm = DictationViewModel()
    try await Task.sleep(nanoseconds: 50_000_000)
    _ = vm.parakeetDefaultsDidChange()
    let key = ParakeetModelKind.defaultsKey
    let original = AppConfig.defaults.object(forKey: key)
    defer { AppConfig.defaults.set(original, forKey: key) }
    let current = ParakeetModelKind.selected
    let other = try #require(ParakeetModelKind.allCases.first { $0 != current })

    // Removing the observer isolates the direct check from its main-queue delivery.
    vm.stopParakeetDefaultsObservation()
    AppConfig.defaults.set(other.rawValue, forKey: key)
    #expect(vm.parakeetDefaultsDidChange())
    #expect(!vm.parakeetDefaultsDidChange())
  }

  @Test func recordSyncIsNotBuiltAtLaunchWhenOff() throws {
    let suite = "DictationViewModelLaunchTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: RecordSyncService.enabledKey)
    let vm = DictationViewModel()

    vm.startRecordSyncIfEnabled(defaults: defaults)

    #expect(!vm.hasBuiltRecordSync)
  }

  @Test func recordSyncIsBuiltAndStartedAtLaunchWhenOn() throws {
    let suite = "DictationViewModelLaunchTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: RecordSyncService.enabledKey)
    let vm = DictationViewModel()

    vm.startRecordSyncIfEnabled(defaults: defaults)

    #expect(vm.hasBuiltRecordSync)
  }

  @Test func turningRecordSyncOnLiveBuildsAndEnablesIt() async throws {
    let key = RecordSyncService.enabledKey
    let original = AppConfig.defaults.object(forKey: key)
    defer { AppConfig.defaults.set(original, forKey: key) }
    AppConfig.defaults.set(false, forKey: key)
    let vm = DictationViewModel()
    vm.startRecordSyncIfEnabled()
    #expect(!vm.hasBuiltRecordSync)

    // Settings › General reads `recordSync`, which builds it; its switch then enables it.
    let service = vm.recordSync
    #expect(vm.hasBuiltRecordSync)
    #expect(!service.isEnabled)
    await service.setEnabled(true)
    #expect(service.isEnabled)
    #expect(AppConfig.defaults.bool(forKey: key))
    #expect(vm.recordSync === service)
    await service.setEnabled(false)
  }
}
