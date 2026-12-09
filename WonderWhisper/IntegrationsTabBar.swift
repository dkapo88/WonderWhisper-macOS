import SwiftUI

/// The Beeper / MCP server switch at the top of Settings › Integrations. Drawn in SwiftUI
/// rather than as a segmented `Picker`, whose AppKit control paints the selected segment in the
/// accent colour. A quiet track on the page surface holds one equal-width tab per integration;
/// the selected tab is a lighter tone of the track with semibold text, never the accent.
struct IntegrationsTabBar: View {
  @Binding var selection: SettingsTab.Integration

  /// Width of each tab, wide enough for "MCP server" in semibold.
  static let tabWidth: CGFloat = 108
  static let tabHeight: CGFloat = 24
  /// Gap between the track's edge and the selected tab.
  private static let inset: CGFloat = 2

  /// Accessibility identifier of an integration's tab, for VoiceOver and tests.
  static func controlID(for integration: SettingsTab.Integration) -> String {
    "integrations.tab.\(integration.rawValue)"
  }

  var body: some View {
    HStack(spacing: Self.inset) {
      ForEach(SettingsTab.Integration.allCases) { integration in
        tab(integration)
      }
    }
    .padding(Self.inset)
    .background(DesignTokens.Palette.cardFill, in: trackShape)
    .overlay(trackShape.strokeBorder(DesignTokens.Palette.separator, lineWidth: 1))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Integration")
  }

  private var trackShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
  }

  private func tab(_ integration: SettingsTab.Integration) -> some View {
    let isSelected = integration == selection
    let shape = RoundedRectangle(
      cornerRadius: DesignTokens.Radius.control - Self.inset,
      style: .continuous
    )
    return Button {
      selection = integration
    } label: {
      Text(integration.title)
        .font(DesignTokens.Typography.secondary.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(isSelected ? .primary : .secondary)
        .lineLimit(1)
        .frame(width: Self.tabWidth, height: Self.tabHeight)
        .background {
          if isSelected {
            shape.fill(DesignTokens.Palette.selection)
          }
        }
        .contentShape(shape)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityIdentifier(Self.controlID(for: integration))
    .hitTestAnchor(Self.controlID(for: integration))
  }
}

#Preview {
  IntegrationsTabBar(selection: .constant(.beeper))
    .padding()
    .background(DesignTokens.Palette.windowBackground)
}
