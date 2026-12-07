import Foundation
import FluidAudio
import Testing
@testable import WonderWhisper

/// Nemotron Unified: an opt-in multilingual model on the Unified backend. Choosing it must not
/// change anyone's existing selection, and it must never download unless chosen.
struct NemotronUnifiedModelTests {
  private static func suite() throws -> UserDefaults {
    try #require(UserDefaults(suiteName: "NemotronUnifiedModelTests-\(UUID().uuidString)"))
  }

  @Test func storedSelectionRoundTrips() {
    #expect(ParakeetModelKind.nemotronUnified.rawValue == "nemotron-unified")
    #expect(ParakeetModelKind(storedValue: "nemotron-unified") == .nemotronUnified)
    #expect(ParakeetModelKind(storedValue: "Nemotron-Unified") == .nemotronUnified)
    #expect(ParakeetModelKind.nemotronUnified.transcriptionModelIdentifier
      == "parakeet-nemotron-unified")
  }

  @Test func existingSelectionsAndDefaultsAreUnchanged() throws {
    #expect(ParakeetModelKind.newInstallDefault == .barkClean)
    #expect(ParakeetModelKind(storedValue: nil) == .barkClean)
    #expect(ParakeetModelKind(storedValue: "unified") == .unified)
    #expect(ParakeetModelKind(storedValue: "ultra") == .ultra)
    #expect(ParakeetModelKind(storedValue: "bark-clean") == .barkClean)
    // Bark Clean's offline fallbacks stay English-capable models only.
    #expect(ParakeetModelKind.barkCleanFallbackOrder == [.unified, .ultra])

    let defaults = try Self.suite()
    defaults.set("unified", forKey: ParakeetModelKind.defaultsKey)
    #expect(ParakeetModelKind.resolved(
      stored: defaults.string(forKey: ParakeetModelKind.defaultsKey), defaults: defaults
    ) == .unified)
  }

  @Test func runsOnTheUnifiedBackendWithAutomaticLanguage() {
    #expect(ParakeetModelKind.nemotronUnified.usesUnifiedBackend)
    #expect(ParakeetModelKind.unified.usesUnifiedBackend)
    #expect(!ParakeetModelKind.ultra.usesUnifiedBackend)
    #expect(!ParakeetModelKind.barkClean.usesUnifiedBackend)
    #expect(ParakeetModelKind.nemotronUnified.tdtVersion == nil)
    #expect(ParakeetModelKind.nemotronUnified.unifiedFamily?.repo == .nemotronUnified)
    #expect(ParakeetModelKind.nemotronUnified.unifiedFamily?.promptId
      == NemotronUnifiedLanguage.auto.promptId)
    #expect(ParakeetModelKind.unified.unifiedFamily?.repo == .parakeetUnified)
    #expect(ParakeetModelKind.ultra.unifiedFamily == nil)
  }

  @Test func isMultilingualAndNotALiveMeetingDecoder() {
    #expect(!ParakeetModelKind.nemotronUnified.isEnglishOnly)
    #expect(!ParakeetModelKind.nemotronUnified.supportsLiveStreaming)
    #expect(ParakeetModelKind.nemotronUnified.qwenFallbackSupports(language: "de"))
    #expect(ParakeetModelKind.nemotronUnified.qwenFallbackSupports(language: "fr"))
    #expect(ParakeetModelKind.nemotronUnified.credit == nil)
  }

  @Test func countsAsDownloadedOnlyWithEveryRequiredFile() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("NemotronUnifiedModelTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let required = ParakeetModelKind.nemotronUnified.requiredFiles
    #expect(ParakeetManager.missingFiles(required, in: root) == required)
    for name in required.dropLast() {
      FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: Data())
    }
    #expect(ParakeetManager.missingFiles(required, in: root) == [try #require(required.last)])
  }
}
