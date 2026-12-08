import Foundation
import Testing
@testable import WonderWhisper

/// Tearing down the prompt hotkey tap must leave no registered port behind. A plain Mach port
/// stands in for the event tap: creating a real tap needs Accessibility, which tests never ask for.
struct EventTapPortReleaseTests {
  private static func makePort() throws -> (CFMachPort, CFRunLoopSource) {
    let callback: CFMachPortCallBack = { _, _, _, _ in }
    let port = try #require(CFMachPortCreate(kCFAllocatorDefault, callback, nil, nil))
    let source = try #require(CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0))
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    return (port, source)
  }

  @Test func releaseRemovesTheSourceAndInvalidatesThePort() throws {
    let (port, source) = try Self.makePort()
    #expect(CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))

    PromptHotkeyManager.releaseTapPort(port, source: source)

    #expect(!CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))
    #expect(!CFMachPortIsValid(port))
    #expect(!CFRunLoopSourceIsValid(source))
  }

  @Test func releaseWithNothingInstalledIsANoOp() {
    PromptHotkeyManager.releaseTapPort(nil, source: nil)
  }

  /// Every tap the app creates is invalidated on teardown and on a failed install.
  @Test func everyEventTapSiteInvalidatesItsPort() throws {
    let sources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("WonderWhisper", isDirectory: true)
    for file in ["PromptHotkeyManager.swift", "DictationViewModel.swift",
                 "HermesResponseWindowController.swift"] {
      let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
      let creates = text.components(separatedBy: "CGEvent.tapCreate(").count - 1
      let runLoopSources = text.components(separatedBy: "CFMachPortCreateRunLoopSource(").count - 1
      let invalidates = text.components(separatedBy: "CFMachPortInvalidate(").count - 1
      #expect(creates == runLoopSources, "\(file)")
      // One for the failed run-loop-source path and one for teardown, per tap.
      #expect(invalidates >= 2 * creates, "\(file)")
    }
  }
}
