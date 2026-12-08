import AppKit
import Testing
@testable import WonderWhisper

/// Test runs and harness launches must never reach the user's screen or take focus; a normal
/// launch must stay exactly as it was.
@MainActor
struct HeadlessLaunchTests {
  @Test func headlessOnlyForTestHostOrHarnessFlag() {
    let app = ["/Applications/WonderWhisper.app/Contents/MacOS/WonderWhisper"]
    #expect(!AppConfig.isHeadless(isTestRun: false, arguments: app, environment: [:]))
    #expect(!AppConfig.isHeadless(isTestRun: false, arguments: app, environment: ["WW_HEADLESS": "0"]))
    #expect(AppConfig.isHeadless(isTestRun: true, arguments: app, environment: [:]))
    #expect(AppConfig.isHeadless(isTestRun: false, arguments: app + ["--headless"], environment: [:]))
    #expect(AppConfig.isHeadless(isTestRun: false, arguments: app, environment: ["WW_HEADLESS": "1"]))
  }

  @Test func testHostRunsHeadlessAndCannotActivate() {
    #expect(AppConfig.runsHeadless)
    #expect(NSApp.activationPolicy() == .prohibited)
    #expect(!NSApp.isActive)
    #expect(NSApp.windows.allSatisfy { !$0.isVisible })
  }
}
