import AppKit
import SwiftUI

/// A small outline Copy button that reads "Copied" with a tick for a moment after a click.
/// The copy itself is passed in, so tests can watch it without touching the real pasteboard.
struct CopyButton: View {
  let text: String
  /// Accessibility identifier, for VoiceOver and the off-screen click tests.
  let controlID: String
  /// What VoiceOver reads ("Copy system prompt").
  var accessibilityLabel = "Copy"
  var copy: (String) -> Void = CopyButton.copyToPasteboard

  /// How long "Copied" stays before the button reads "Copy" again.
  static let feedbackSeconds: Double = 1.5

  @State private var showsCopied = false
  @State private var resetTask: Task<Void, Never>?

  var body: some View {
    Button {
      copy(text)
      showsCopied = true
      resetTask?.cancel()
      resetTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(Self.feedbackSeconds * 1_000_000_000))
        guard !Task.isCancelled else { return }
        showsCopied = false
      }
    } label: {
      Label(
        showsCopied ? "Copied" : "Copy",
        systemImage: showsCopied ? "checkmark" : "doc.on.doc"
      )
      .labelStyle(.titleAndIcon)
      .frame(minWidth: 64)
    }
    .buttonStyle(.outline)
    .controlSize(.small)
    .accessibilityLabel(showsCopied ? "Copied" : accessibilityLabel)
    .accessibilityIdentifier(controlID)
    .hitTestAnchor(controlID)
    .overlay {
      if showsCopied {
        Color.clear.hitTestAnchor(Self.copiedMarker(for: controlID))
      }
    }
    .onDisappear { resetTask?.cancel() }
  }

  /// An anchor drawn only while the button reads "Copied", so tests can see the feedback.
  static func copiedMarker(for controlID: String) -> String { "\(controlID).copied" }

  /// Puts plain text on the general pasteboard.
  static func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

#Preview {
  CopyButton(text: "Hello", controlID: "preview.copy")
    .padding()
}
