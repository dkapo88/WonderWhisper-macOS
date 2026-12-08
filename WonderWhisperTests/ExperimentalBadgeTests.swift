import Testing
@testable import WonderWhisper

struct ExperimentalBadgeTests {
  @Test func onlyBeeperAndHermesShortcutFlowsAreExperimental() {
    let experimental = ShortcutFlow.allCases.filter(\.isExperimental)
    #expect(Set(experimental) == [.beeper, .hermes])
  }

  @Test func onlyBeeperAndHermesIntegrationsAreExperimental() {
    let experimental = SettingsTab.Integration.allCases.filter(\.isExperimental)
    #expect(Set(experimental) == [.beeper, .hermes])
  }

  @Test func experimentalExplanationMatchesTheAgreedWording() {
    #expect(ExperimentalBadge.explanation == "Experimental: not actively maintained and may break.")
  }
}
