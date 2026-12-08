import Testing
@testable import WonderWhisper

struct ExperimentalBadgeTests {
  @Test func onlyTheBeeperShortcutFlowIsExperimental() {
    let experimental = ShortcutFlow.allCases.filter(\.isExperimental)
    #expect(experimental == [.beeper])
  }

  @Test func onlyTheBeeperIntegrationIsExperimental() {
    let experimental = SettingsTab.Integration.allCases.filter(\.isExperimental)
    #expect(experimental == [.beeper])
  }

  @Test func experimentalExplanationMatchesTheAgreedWording() {
    #expect(ExperimentalBadge.explanation == "Experimental: not actively maintained and may break.")
  }
}
