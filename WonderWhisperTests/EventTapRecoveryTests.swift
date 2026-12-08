import CoreGraphics
import Foundation
import Testing
@testable import WonderWhisper

/// A tap the system switched off must be switched back on, or hotkeys and Escape silently die.
/// Creating a real tap needs Accessibility, which tests never ask for, so the shared decision is
/// tested directly and every tap site is checked to route through it.
struct EventTapRecoveryTests {
  @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
  func systemDisableNoticesReenableTheTap(_ type: CGEventType) {
    var reenabled = 0
    #expect(EventTapRecovery.reenableIfDisabled(type) { reenabled += 1 })
    #expect(reenabled == 1)
  }

  @Test(arguments: [CGEventType.keyDown, .keyUp, .flagsChanged, .null])
  func ordinaryEventsLeaveTheTapAlone(_ type: CGEventType) {
    var reenabled = 0
    #expect(!EventTapRecovery.reenableIfDisabled(type) { reenabled += 1 })
    #expect(reenabled == 0)
  }

  @Test func everyEventTapCallbackRecoversFromASystemDisable() throws {
    let sources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("WonderWhisper", isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(atPath: sources.path)
      .filter { $0.hasSuffix(".swift") }
    var tapSites = 0
    for file in files {
      let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
      let creates = text.components(separatedBy: "CGEvent.tapCreate(").count - 1
      let recoveries = text.components(separatedBy: "EventTapRecovery.reenableIfDisabled(").count - 1
      #expect(recoveries == creates, "\(file)")
      if creates > 0 {
        let reenables = text.components(separatedBy: "enable: true").count - 1
        #expect(reenables >= creates, "\(file) never switches its tap back on")
      }
      tapSites += creates
    }
    #expect(tapSites == 3)
  }
}
