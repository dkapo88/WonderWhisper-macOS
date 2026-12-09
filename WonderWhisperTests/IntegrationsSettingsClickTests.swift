import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Settings › Integrations' Beeper / MCP server tab bar, clicked off screen. Each tab is found in
/// the real pane by its `hitTestAnchor`; a hit test at the anchor's centre must reach the SwiftUI
/// hosting view there (no AppKit view covers it); then a synthetic mouse-down and mouse-up at that
/// point are sent to the hosting window (never the system event stream). The window is
/// borderless, transparent, far off every display and never key, and the app never activates.
/// The MCP server is a made-up one on a scratch store; Tailscale is made up.
///
/// Exercised: clicking MCP server (the MCP form replaces Beeper), clicking Beeper (Beeper comes
/// back), and clicking the tab already selected (nothing changes). Not exercised: any control
/// inside the Beeper or MCP forms (`MCPPublicAccessSettingsClickTests` covers the MCP ones).
@MainActor
@Suite(.serialized)
struct IntegrationsSettingsClickTests {
  private static let mcpTab = IntegrationsTabBar.controlID(for: .mcp)
  private static let beeperTab = IntegrationsTabBar.controlID(for: .beeper)
  /// An anchor only the MCP server form draws, so its presence says which pane is shown.
  private static let mcpFormMarker = MCPServerSettingsForm.ControlID.turnOnPublic

  @Test func clickingEachTabSwitchesTheIntegrationShown() async throws {
    let (harness, cleanUp) = try await makeHarness(selection: .beeper)
    defer { cleanUp() }
    let stage = IntegrationsStage(harness.view)
    defer { stage.close() }
    await stage.settle()
    #expect(stage.anchorCentre(id: Self.mcpFormMarker) == nil, "Beeper is shown first")

    let mcp = try #require(stage.control(id: Self.mcpTab))
    #expect(mcp.hitLands, "The hit test reached \(mcp.hitClass)")
    await stage.click(mcp.centre)
    #expect(harness.box.selection == .mcp)
    #expect(stage.anchorCentre(id: Self.mcpFormMarker) != nil, "The MCP server form is shown")

    let beeper = try #require(stage.control(id: Self.beeperTab))
    #expect(beeper.hitLands, "The hit test reached \(beeper.hitClass)")
    await stage.click(beeper.centre)
    #expect(harness.box.selection == .beeper)
    #expect(stage.anchorCentre(id: Self.mcpFormMarker) == nil, "The MCP server form is gone")

    #expect(!stage.window.isKeyWindow)
  }

  @Test func clickingTheSelectedTabKeepsItSelected() async throws {
    let (harness, cleanUp) = try await makeHarness(selection: .mcp)
    defer { cleanUp() }
    let stage = IntegrationsStage(harness.view)
    defer { stage.close() }
    await stage.settle()

    let mcp = try #require(stage.control(id: Self.mcpTab))
    #expect(mcp.hitLands, "The hit test reached \(mcp.hitClass)")
    await stage.click(mcp.centre)
    #expect(harness.box.selection == .mcp)
    #expect(stage.anchorCentre(id: Self.mcpFormMarker) != nil)
    #expect(!stage.window.isKeyWindow)
  }

  // MARK: - Harness

  private struct Harness {
    let box: SelectionBox
    let view: AnyView
  }

  /// The real pane over the test host's view model (Beeper's form only reads it) and a made-up
  /// MCP server with its own defaults suite, in-memory token and scratch meetings folder.
  private func makeHarness(selection: SettingsTab.Integration) async throws
    -> (Harness, () -> Void) {
    let vm = try await liveViewModel()
    let suite = "WonderWhisperTests.IntegrationsUI.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(MCPRawHTTP.freePort(), forKey: MCPServerController.DefaultsKey.port)
    let store = try MCPTestMeetingStore()
    let fake = FakeTailscale()
    let controller = MCPServerController(defaults: defaults,
                                         tokenStore: MCPInMemoryTokenStore(),
                                         meetingsDirectory: { store.meetingsDirectory },
                                         funnel: fake.funnel)
    let box = SelectionBox(selection)
    let view = AnyView(PaneHost(box: box, vm: vm, controller: controller))
    return (Harness(box: box, view: view), {
      controller.shutdown()
      _ = store
      _ = fake
      UserDefaults().removePersistentDomain(forName: suite)
    })
  }

  private func liveViewModel() async throws -> DictationViewModel {
    for _ in 0..<50 {
      if let vm = SettingsRouter.shared.viewModel { return vm }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return try #require(SettingsRouter.shared.viewModel)
  }
}

/// Holds the selected integration, as `SettingsRouter` does for the real window.
@MainActor
private final class SelectionBox: ObservableObject {
  @Published var selection: SettingsTab.Integration

  init(_ selection: SettingsTab.Integration) {
    self.selection = selection
  }
}

private struct PaneHost: View {
  @ObservedObject var box: SelectionBox
  let vm: DictationViewModel
  let controller: MCPServerController

  var body: some View {
    IntegrationsSettingsPane(vm: vm, selection: $box.selection, mcpController: controller)
  }
}

// MARK: - Stage

/// Where a control is and what a click there reaches.
@MainActor
private struct FoundTab {
  /// The anchor's centre in window coordinates.
  let centre: CGPoint
  /// Whether AppKit's hit test there reaches the SwiftUI hosting view, not some AppKit view
  /// drawn over the tab.
  let hitLands: Bool
  /// The class the hit test returned, for failure messages.
  let hitClass: String
}

/// A borderless, transparent window far off every display that is never made key: the Settings
/// window's page width, and tall enough that the grouped form lays out every row (it builds rows
/// lazily, so a row below the fold has no anchor). Ordered in (off screen) so SwiftUI lays out
/// and handles events, like the stage in `MCPPublicAccessSettingsClickTests`.
@MainActor
private final class IntegrationsStage {
  static let size = CGSize(
    width: DesignTokens.Width.settingsWindow - DesignTokens.Width.settingsSidebar,
    height: 3_200
  )

  let window: NSWindow
  let host: NSView

  init(_ view: AnyView) {
    window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: Self.size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(origin: .zero, size: Self.size)
    window.contentView = host
    self.host = host
    window.orderFrontRegardless()
  }

  func close() {
    window.orderOut(nil)
    window.close()
  }

  func settle(seconds: Double = 0.4) async {
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    host.layoutSubtreeIfNeeded()
  }

  /// The anchor's centre in window coordinates, or nil when it isn't shown.
  func anchorCentre(id: String) -> CGPoint? {
    guard let anchor = anchors().first(where: { $0.accessibilityIdentifier() == id }) else {
      return nil
    }
    return anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
  }

  func control(id: String) -> FoundTab? {
    guard let centre = anchorCentre(id: id) else {
      Issue.record("No control \(id) in the pane")
      return nil
    }
    let frameView = window.contentView?.superview ?? host
    let hit = frameView.hitTest(frameView.convert(centre, from: nil))
    // The tabs are drawn by SwiftUI and have no view of their own: the click must reach the
    // hosting view (or a container of it), not an AppKit control placed over the tab.
    let lands = hit.map { hit in
      (hit === host || hit.isDescendant(of: host)) && !(hit is NSControl)
        && !(hit is NSTextView) && !(hit is HitTestAnchor.AnchorView)
    } ?? false
    return FoundTab(centre: centre, hitLands: lands,
                    hitClass: hit.map { String(describing: type(of: $0)) } ?? "nil")
  }

  /// A mouse-down and mouse-up at a window point, sent to this window only.
  func click(_ point: CGPoint) async {
    await SyntheticClickGate.run {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
        ) else { continue }
        window.sendEvent(event)
        await settle(seconds: 0.15)
      }
      await settle()
    }
  }

  private func anchors() -> [HitTestAnchor.AnchorView] {
    var found: [HitTestAnchor.AnchorView] = []
    func walk(_ view: NSView) {
      if let match = view as? HitTestAnchor.AnchorView, !view.isHiddenOrHasHiddenAncestor {
        found.append(match)
      }
      view.subviews.forEach(walk)
    }
    walk(host)
    return found
  }
}
