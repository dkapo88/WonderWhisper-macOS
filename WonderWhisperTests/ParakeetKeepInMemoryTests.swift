import Foundation
import Testing
@testable import WonderWhisper

/// "Keep model in memory" choices: picker order, stored seconds and the unchanged default.
struct ParakeetKeepInMemoryTests {
  private func scratchDefaults() -> (UserDefaults, String) {
    let suite = "ww-keep-in-memory-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
  }

  @Test func choicesRunFromFastestToLeanest() {
    #expect(ParakeetKeepInMemory.allCases == [.always, .oneHour, .thirtyMinutes, .tenMinutes, .twoMinutes])
    #expect(ParakeetKeepInMemory.allCases.map(\.title)
      == ["Always", "1 hour", "30 minutes", "10 minutes", "2 minutes"])
  }

  @Test func storedSecondsAndIdleTimes() {
    #expect(ParakeetKeepInMemory.always.idleSeconds == nil)
    #expect(ParakeetKeepInMemory.oneHour.idleSeconds == 3600)
    #expect(ParakeetKeepInMemory.thirtyMinutes.idleSeconds == 1800)
    // Existing raw values keep their meaning.
    #expect(ParakeetKeepInMemory(rawValue: 0) == .always)
    #expect(ParakeetKeepInMemory(rawValue: 600) == .tenMinutes)
    #expect(ParakeetKeepInMemory(rawValue: 120) == .twoMinutes)
  }

  @Test func newValuesPersistAndUnsetStaysTenMinutes() {
    let (defaults, suite) = scratchDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(ParakeetKeepInMemory.current(defaults: defaults) == .tenMinutes)
    defaults.set(3600, forKey: ParakeetKeepInMemory.defaultsKey)
    #expect(ParakeetKeepInMemory.current(defaults: defaults) == .oneHour)
    defaults.set(1800, forKey: ParakeetKeepInMemory.defaultsKey)
    #expect(ParakeetKeepInMemory.current(defaults: defaults) == .thirtyMinutes)
    defaults.set(42, forKey: ParakeetKeepInMemory.defaultsKey)
    #expect(ParakeetKeepInMemory.current(defaults: defaults) == .tenMinutes)
  }
}
