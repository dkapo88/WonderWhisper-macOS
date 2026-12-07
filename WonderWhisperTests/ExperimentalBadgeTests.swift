import Testing
@testable import WonderWhisper

struct ExperimentalBadgeTests {
  @Test func onlyCodexBeeperAndHermesShortcutFlowsAreExperimental() {
    let experimental = ShortcutFlow.allCases.filter(\.isExperimental)
    #expect(Set(experimental) == [.codex, .beeper, .hermes])
  }

  @Test func onlyCodexBeeperAndHermesIntegrationsAreExperimental() {
    let experimental = SettingsTab.Integration.allCases.filter(\.isExperimental)
    #expect(Set(experimental) == [.codex, .beeper, .hermes])
  }

  @Test func experimentalExplanationMatchesTheAgreedWording() {
    #expect(ExperimentalBadge.explanation == "Experimental: not actively maintained and may break.")
  }
}
