import SwiftUI

/// A small "i" that shows longer help in a popover. The home for explanations that would
/// otherwise sit on the page as a footer: the row keeps one short line, the detail stays one
/// click away.
struct InfoButton: View {
  /// What the help is about, for VoiceOver ("About iCloud sync").
  let topic: String
  let message: String
  @State private var isPresented = false

  init(_ topic: String, message: String) {
    self.topic = topic
    self.message = message
  }

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      Image(systemName: "info.circle")
        .foregroundStyle(.secondary)
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("About \(topic)")
    .accessibilityHint(message)
    .popover(isPresented: $isPresented, arrowEdge: .bottom) {
      Text(message)
        .font(DesignTokens.Typography.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: DesignTokens.Width.infoPopover, alignment: .leading)
        .padding(DesignTokens.Spacing.medium)
    }
  }
}

#Preview {
  InfoButton("iCloud sync", message: "API keys stay in each Mac's Keychain and are never synced.")
    .padding()
}
