import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Prompt Details, clicked off screen. Each control is found by its `hitTestAnchor`; a hit test
/// at the anchor's centre must reach the SwiftUI hosting view there (no AppKit control or text
/// view covers it); then a synthetic mouse-down and mouse-up at that point are sent to the
/// hosting window (never the system event stream). The window is borderless, transparent, far off
/// every display and never key, and the app never activates. Entries are made up
/// (`PromptDetailsFixture`); copies go to a recorder, never the real pasteboard.
///
/// Exercised: the Copy buttons on the system prompt, user message, transcript, output, selected
/// text, screen context and JSON blocks (each copies its own text and reads "Copied" until the
/// feedback ends), all four tabs (each swaps the section shown), the close button, and an entry
/// with no prompt (opens on Output; Prompt shows the empty state with no Copy buttons). Not
/// exercised: the Escape shortcut, text selection inside a block, scrolling, and the Timeline
/// menu item that opens the sheet (a real menu needs a key window).
@MainActor
@Suite(.serialized)
struct PromptDetailsClickTests {
  private typealias ID = PromptDetailsView.ControlID

  @Test func copyButtonsCopyTheirBlockAndShowCopied() async throws {
    let recorder = Recorder()
    let stage = Stage(PromptDetailsView(
      entry: PromptDetailsFixture.processed(),
      copy: { recorder.copies.append($0) },
      onClose: { recorder.closes += 1 }
    ))
    defer { stage.close() }
    await stage.settle()
    #expect(stage.has(ID.content(.prompt)), "Prompt opens first when the entry has one")

    let system = try #require(stage.control(id: ID.copy(.systemPrompt)))
    #expect(system.hitLands, "The hit test reached \(system.hitClass)")
    await stage.click(system.centre)
    #expect(recorder.copies == [PromptDetailsFixture.systemPrompt])
    #expect(stage.has(CopyButton.copiedMarker(for: ID.copy(.systemPrompt))))
    #expect(!stage.has(CopyButton.copiedMarker(for: ID.copy(.userPrompt))))

    let user = try #require(stage.control(id: ID.copy(.userPrompt)))
    #expect(user.hitLands, "The hit test reached \(user.hitClass)")
    await stage.click(user.centre)
    #expect(recorder.copies == [PromptDetailsFixture.systemPrompt, PromptDetailsFixture.userPrompt])
    #expect(stage.has(CopyButton.copiedMarker(for: ID.copy(.userPrompt))))

    // The feedback ends on its own and the buttons read Copy again.
    await stage.settle(seconds: CopyButton.feedbackSeconds + 0.6)
    #expect(!stage.has(CopyButton.copiedMarker(for: ID.copy(.systemPrompt))))
    #expect(!stage.has(CopyButton.copiedMarker(for: ID.copy(.userPrompt))))
    #expect(recorder.closes == 0)
    #expect(!stage.window.isKeyWindow)
  }

  @Test func tabsSwitchTheSectionAndItsCopyButtonsWork() async throws {
    let recorder = Recorder()
    let stage = Stage(PromptDetailsView(
      entry: PromptDetailsFixture.processed(),
      copy: { recorder.copies.append($0) },
      onClose: { recorder.closes += 1 }
    ))
    defer { stage.close() }
    await stage.settle()

    try await stage.switchTo(.output)
    #expect(stage.control(id: ID.copy(.systemPrompt)) == nil, "Prompt's blocks are gone")
    try await stage.clickCopy(.transcript)
    try await stage.clickCopy(.output)
    #expect(recorder.copies == [PromptDetailsFixture.transcript, PromptDetailsFixture.output])

    try await stage.switchTo(.context)
    try await stage.clickCopy(.selectedText)
    try await stage.clickCopy(.screenContext)
    #expect(recorder.copies.suffix(2)
      == [PromptDetailsFixture.selectedText, PromptDetailsFixture.screenContext])

    try await stage.switchTo(.json)
    try await stage.clickCopy(.json)
    let json = try #require(recorder.copies.last)
    #expect(json.contains("\"llmSystemMessage\""), "the record keeps its stored key names")
    #expect(json.contains("\"sample/model-small\""))

    try await stage.switchTo(.prompt)
    #expect(stage.control(id: ID.copy(.systemPrompt)) != nil)
    #expect(recorder.copies.count == 5)
    #expect(recorder.closes == 0)
    #expect(!stage.window.isKeyWindow)
  }

  @Test func closeButtonTakesTheClick() async throws {
    let recorder = Recorder()
    let stage = Stage(PromptDetailsView(
      entry: PromptDetailsFixture.processed(),
      copy: { recorder.copies.append($0) },
      onClose: { recorder.closes += 1 }
    ))
    defer { stage.close() }
    await stage.settle()

    let close = try #require(stage.control(id: ID.close))
    #expect(close.hitLands, "The hit test reached \(close.hitClass)")
    await stage.click(close.centre)
    #expect(recorder.closes == 1)
    #expect(recorder.copies.isEmpty)
    #expect(!stage.window.isKeyWindow)
  }

  @Test func entryWithoutPromptOpensOnOutputAndShowsTheEmptyPrompt() async throws {
    let recorder = Recorder()
    let stage = Stage(PromptDetailsView(
      entry: PromptDetailsFixture.unprocessed(),
      copy: { recorder.copies.append($0) },
      onClose: { recorder.closes += 1 }
    ))
    defer { stage.close() }
    await stage.settle()
    #expect(stage.has(ID.content(.output)), "an entry with no prompt opens on Output")

    try await stage.switchTo(.prompt)
    #expect(stage.control(id: ID.copy(.systemPrompt)) == nil)
    #expect(stage.control(id: ID.copy(.userPrompt)) == nil)

    try await stage.switchTo(.context)
    #expect(stage.control(id: ID.copy(.selectedText)) == nil)
    #expect(stage.control(id: ID.copy(.screenContext)) == nil)
    #expect(recorder.copies.isEmpty)
  }
}

@MainActor
private final class Recorder {
  var copies: [String] = []
  var closes = 0
}

// MARK: - Stage

/// Where a control is and what a click there reaches.
@MainActor
private struct FoundControl {
  /// The anchor's centre in window coordinates.
  let centre: CGPoint
  /// Whether AppKit's hit test there reaches the SwiftUI hosting view, not an AppKit control or
  /// text view drawn over it.
  let hitLands: Bool
  /// The class the hit test returned, for failure messages.
  let hitClass: String
}

/// A borderless, transparent window far off every display that is never made key, at the
/// sheet's size. Ordered in (off screen) so SwiftUI lays out and handles events, like the stage
/// in `IntegrationsSettingsClickTests`.
@MainActor
private final class Stage {
  let window: NSWindow
  let host: NSView

  init(_ view: PromptDetailsView) {
    let size = PromptDetailsView.size
    window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    let host = NSHostingView(rootView: view)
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

  /// Whether an anchor with this identifier is drawn.
  func has(_ id: String) -> Bool {
    anchors().contains { $0.accessibilityIdentifier() == id }
  }

  func control(id: String) -> FoundControl? {
    guard let anchor = anchors().first(where: { $0.accessibilityIdentifier() == id }) else {
      return nil
    }
    let centre = anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
    let frameView = window.contentView?.superview ?? host
    let hit = frameView.hitTest(frameView.convert(centre, from: nil))
    let lands = hit.map { hit in
      (hit === host || hit.isDescendant(of: host)) && !(hit is NSControl)
        && !(hit is NSTextView) && !(hit is HitTestAnchor.AnchorView)
    } ?? false
    return FoundControl(centre: centre, hitLands: lands,
                        hitClass: hit.map { String(describing: type(of: $0)) } ?? "nil")
  }

  /// Clicks a tab and checks that its section, and only it, is shown.
  func switchTo(_ section: PromptDetailsView.Section) async throws {
    let tab = try #require(control(id: PromptDetailsView.ControlID.tab(section)))
    #expect(tab.hitLands, "The \(section) tab's hit test reached \(tab.hitClass)")
    await click(tab.centre)
    for other in PromptDetailsView.Section.allCases {
      #expect(has(PromptDetailsView.ControlID.content(other)) == (other == section),
              "after clicking \(section), only it is shown (checked \(other))")
    }
  }

  /// Clicks a block's Copy button and checks it reads "Copied".
  func clickCopy(_ block: PromptDetailsView.Block) async throws {
    let id = PromptDetailsView.ControlID.copy(block)
    let button = try #require(control(id: id), "No Copy button for \(block)")
    #expect(button.hitLands, "The \(block) Copy hit test reached \(button.hitClass)")
    await click(button.centre)
    #expect(has(CopyButton.copiedMarker(for: id)), "\(block) reads Copied")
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
