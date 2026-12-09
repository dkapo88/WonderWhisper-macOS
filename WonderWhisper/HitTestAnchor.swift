import AppKit
import SwiftUI

/// An invisible view behind a control that carries an identifier, so tests can find where a
/// SwiftUI control sits and hit-test and click that point. SwiftUI draws Settings buttons without
/// an AppKit view of their own. It never takes clicks itself, and Release builds leave it out.
struct HitTestAnchor: NSViewRepresentable {
  let identifier: String

  func makeNSView(context: Context) -> NSView {
    let view = AnchorView()
    view.setAccessibilityIdentifier(identifier)
    view.setAccessibilityElement(false)
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    nsView.setAccessibilityIdentifier(identifier)
  }

  final class AnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}

extension View {
  /// Marks this control for off-screen click tests (Debug builds only).
  func hitTestAnchor(_ identifier: String) -> some View {
    #if DEBUG
    background(HitTestAnchor(identifier: identifier))
    #else
    self
    #endif
  }
}
