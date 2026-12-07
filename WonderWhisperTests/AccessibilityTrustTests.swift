import Testing
@testable import WonderWhisper

struct AccessibilityTrustTests {
  @Test func releaseBuildsAlwaysMayPrompt() {
    #expect(AccessibilityTrust.mayPrompt(
      isDebugBuild: false, isQABuild: true, arguments: [AccessibilityTrust.noPromptArgument]
    ))
  }

  @Test func shippingDebugBuildWithoutArgumentMayPrompt() {
    #expect(AccessibilityTrust.mayPrompt(isDebugBuild: true, isQABuild: false, arguments: ["app"]))
  }

  @Test func qaBundleBuildNeverPrompts() {
    #expect(!AccessibilityTrust.mayPrompt(isDebugBuild: true, isQABuild: true, arguments: ["app"]))
  }

  @Test func noPromptArgumentSuppressesPromptInDebug() {
    #expect(!AccessibilityTrust.mayPrompt(
      isDebugBuild: true, isQABuild: false, arguments: ["app", "--qa-no-accessibility-prompt"]
    ))
  }

  @Test func unitTestHostNeverPrompts() {
    #expect(AppConfig.isTestRun)
    #expect(!AccessibilityTrust.mayPrompt)
  }
}
