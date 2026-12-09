import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// The main window sidebar's footer (Settings and the update control), clicked off screen. Each
/// control is found by its `hitTestAnchor`; a hit test at the anchor's centre must reach the
/// SwiftUI hosting view there (no AppKit view covers it); then a synthetic mouse-down and
/// mouse-up at that point are sent to the hosting window (never the system event stream). The
/// window is borderless, transparent, far off every display and never key, and the app never
/// activates. The updater is made up: no network, no Sparkle window.
///
/// Exercised: the idle check icon (click starts a quiet check, then "up to date"), the Update
/// capsule once an update is waiting (click asks for Sparkle's update window), and Settings
/// beside it in both states. Not exercised: Sparkle's real window, download and relaunch.
@MainActor
@Suite(.serialized)
struct UpdateSidebarClickTests {
  private typealias ID = UpdateSidebarControl.ControlID
  /// The sidebar's narrowest and default widths (`ContentView`).
  private static let widths: [CGFloat] = [180, 208]

  @Test(arguments: widths)
  func idleCheckIconTakesTheClickAndRunsAQuietCheck(width: CGFloat) async throws {
    let driver = UpdateTestDriver()
    let updates = UpdateAvailability(driver: driver)
    var settingsOpens = 0
    let stage = Stage(MainSidebarFooter(updates: updates, openSettings: { settingsOpens += 1 }),
                      width: width)
    defer { stage.close() }
    await stage.settle()

    #expect(stage.control(id: ID.install) == nil)
    let check = try #require(stage.control(id: ID.check))
    #expect(check.hitLands, "The hit test reached \(check.hitClass)")
    #expect(!check.hitsAppKitControl, "the check icon is drawn by SwiftUI")
    #expect(check.frame.maxX <= width)
    try #require(!check.hitsAppKitControl)
    await stage.click(check.centre)
    #expect(driver.backgroundChecks == 1)
    #expect(driver.shownUpdates == 0)
    #expect(updates.status == .checking)
    #expect(settingsOpens == 0, "the update icon's click does not reach Settings")

    // The quiet check finds nothing newer: a brief tick in the same spot.
    updates.handle(.notFound)
    await stage.settle()
    #expect(updates.status == .upToDate)
    #expect(stage.control(id: ID.check) != nil)
    #expect(stage.window.attachedSheet == nil)

    let settings = try #require(stage.control(id: MainSidebarFooter.ControlID.settings))
    #expect(settings.hitLands, "The hit test reached \(settings.hitClass)")
    await stage.press(settings)
    #expect(settingsOpens == 1)
    #expect(driver.backgroundChecks == 1)
  }

  @Test(arguments: widths)
  func updateCapsuleTakesTheClickAndOpensTheUpdate(width: CGFloat) async throws {
    let driver = UpdateTestDriver()
    let updates = UpdateAvailability(driver: driver)
    var settingsOpens = 0
    let stage = Stage(MainSidebarFooter(updates: updates, openSettings: { settingsOpens += 1 }),
                      width: width)
    defer { stage.close() }
    await stage.settle()
    let idleSettings = try #require(stage.control(id: MainSidebarFooter.ControlID.settings))

    // A scheduled check found an update: only the sidebar changes.
    updates.handle(.found(version: "2026-12-10.1"))
    await stage.settle()
    #expect(driver.shownUpdates == 0)
    #expect(stage.control(id: ID.check) == nil)
    let install = try #require(stage.control(id: ID.install))
    #expect(install.hitLands, "The hit test reached \(install.hitClass)")
    #expect(!install.hitsAppKitControl, "the capsule is drawn by SwiftUI")
    #expect(install.frame.maxX <= width, "the capsule fits the sidebar")

    // The row keeps its place and height, and Settings keeps most of the row.
    let settings = try #require(stage.control(id: MainSidebarFooter.ControlID.settings))
    let frames = "Settings \(idleSettings.frame) → \(settings.frame), Update \(install.frame)"
    #expect(abs(settings.frame.midY - idleSettings.frame.midY) < 0.5, "\(frames)")
    #expect(abs(settings.frame.height - idleSettings.frame.height) < 0.5, "\(frames)")
    #expect(settings.frame.width > install.frame.width, "\(frames)")

    try #require(!install.hitsAppKitControl)
    await stage.click(install.centre)
    #expect(driver.shownUpdates == 1)
    #expect(driver.backgroundChecks == 0)
    #expect(settingsOpens == 0)

    #expect(settings.hitLands, "The hit test reached \(settings.hitClass)")
    await stage.press(settings)
    #expect(settingsOpens == 1)
    #expect(driver.shownUpdates == 1)

    // Sparkle's session ends (installed, skipped or dismissed): back to the check icon.
    updates.handle(.sessionEnded)
    await stage.settle()
    #expect(stage.control(id: ID.install) == nil)
    #expect(stage.control(id: ID.check) != nil)
  }
}

// MARK: - Stage

/// Where a control is and what a click there reaches.
@MainActor
private struct FoundControl {
  /// The anchor's frame in window coordinates.
  let frame: CGRect
  var centre: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
  /// Whether AppKit's hit test at the centre reaches the hosting view's tree.
  let hitLands: Bool
  /// Whether the hit test returned an AppKit control (which gets `performClick`, not events).
  let hitsAppKitControl: Bool
  /// The class the hit test returned, for failure messages.
  let hitClass: String
}

/// A borderless, transparent window far off every display that is never made key. Like
/// `MainHeaderClickTests`, it is ordered in (off screen) so SwiftUI lays out and handles events.
@MainActor
private final class Stage {
  static let height: CGFloat = 80

  let window: NSWindow
  let host: NSView

  init(_ view: some View, width: CGFloat) {
    let size = CGSize(width: width, height: Self.height)
    window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    let host = NSHostingView(rootView: AnyView(
      view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    ))
    host.frame = NSRect(origin: .zero, size: size)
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

  /// The control marked with this anchor, or nil when it isn't shown.
  func control(id: String) -> FoundControl? {
    guard let anchor = views(HitTestAnchor.AnchorView.self)
      .first(where: { $0.accessibilityIdentifier() == id }) else { return nil }
    let frame = anchor.convert(anchor.bounds, to: nil)
    let centre = CGPoint(x: frame.midX, y: frame.midY)
    let hit = hitView(at: centre)
    let lands = hit.map { hit in
      (hit === host || hit.isDescendant(of: host)) && !(hit is HitTestAnchor.AnchorView)
    } ?? false
    return FoundControl(frame: frame, hitLands: lands, hitsAppKitControl: hit is NSControl,
                        hitClass: hit.map { String(describing: type(of: $0)) } ?? "nil")
  }

  /// Clicks a found control. Settings is a `.borderless` button, which SwiftUI draws as an
  /// AppKit button: a synthetic mouse-down there would start AppKit's tracking loop, which waits
  /// for a real mouse-up. So an AppKit button under the point is pressed with `performClick`, and
  /// SwiftUI-drawn controls (the update control) get the synthetic events.
  func press(_ control: FoundControl) async {
    var view = hitView(at: control.centre)
    while let current = view, !(current is NSControl), current !== host { view = current.superview }
    if let button = view as? NSButton {
      button.performClick(nil)
      await settle()
    } else if view is NSControl {
      Issue.record("An AppKit \(control.hitClass) is under the control; not clicked")
    } else {
      await click(control.centre)
    }
  }

  private func hitView(at point: CGPoint) -> NSView? {
    let frameView = window.contentView?.superview ?? host
    return frameView.hitTest(frameView.convert(point, from: nil))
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

  private func views<T: NSView>(_ type: T.Type) -> [T] {
    var found: [T] = []
    func walk(_ view: NSView) {
      if let match = view as? T, !view.isHiddenOrHasHiddenAncestor { found.append(match) }
      view.subviews.forEach(walk)
    }
    walk(host)
    return found
  }
}
