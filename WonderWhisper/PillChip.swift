import SwiftUI

/// A small capsule showing one key fact (the dictation key, the microphone, a date or a
/// person). Pass an action to make it a button; leave it out for a read-only chip.
struct PillChip: View {
  let title: String
  var systemImage: String?
  var action: (() -> Void)?

  init(_ title: String, systemImage: String? = nil, action: (() -> Void)? = nil) {
    self.title = title
    self.systemImage = systemImage
    self.action = action
  }

  var body: some View {
    if let action {
      Button(action: action) { chip }
        .buttonStyle(.plain)
    } else {
      chip
        .accessibilityElement(children: .combine)
    }
  }

  private var chip: some View {
    HStack(spacing: DesignTokens.Spacing.xxSmall) {
      if let systemImage {
        Image(systemName: systemImage)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      Text(title)
        .lineLimit(1)
    }
    .font(DesignTokens.Typography.secondary)
    .padding(.horizontal, DesignTokens.Spacing.small)
    .padding(.vertical, DesignTokens.Spacing.xxSmall)
    .background(DesignTokens.Palette.cardFill, in: Capsule())
    .overlay(Capsule().strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5))
    .contentShape(Capsule())
  }
}

#Preview {
  HStack {
    PillChip("Fn", systemImage: "keyboard")
    PillChip("MacBook Pro Microphone", systemImage: "mic") {}
    PillChip("English")
  }
  .padding()
}
