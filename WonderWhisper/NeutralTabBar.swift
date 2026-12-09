import SwiftUI

/// Equal-width tabs on a quiet track, for switching between sub-pages of one surface (Settings ›
/// Integrations, Prompt Details). Drawn in SwiftUI rather than as a segmented `Picker`, whose
/// AppKit control paints the selected segment in the accent colour. The selected tab is a
/// lighter tone of the track with semibold text, never the accent.
struct NeutralTabBar<Tab: Hashable>: View {
  let tabs: [Tab]
  @Binding var selection: Tab
  /// What VoiceOver calls the group of tabs ("Integration", "Section").
  let label: String
  var tabWidth: CGFloat = 108
  let title: (Tab) -> String
  /// Accessibility identifier of a tab, for VoiceOver and the off-screen click tests.
  let controlID: (Tab) -> String

  static var tabHeight: CGFloat { 24 }
  /// Gap between the track's edge and the selected tab.
  private static var inset: CGFloat { 2 }

  var body: some View {
    HStack(spacing: Self.inset) {
      ForEach(tabs, id: \.self) { tab in
        tabButton(tab)
      }
    }
    .padding(Self.inset)
    .background(DesignTokens.Palette.cardFill, in: trackShape)
    .overlay(trackShape.strokeBorder(DesignTokens.Palette.separator, lineWidth: 1))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(label)
  }

  private var trackShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
  }

  private func tabButton(_ tab: Tab) -> some View {
    let isSelected = tab == selection
    let shape = RoundedRectangle(
      cornerRadius: DesignTokens.Radius.control - Self.inset,
      style: .continuous
    )
    return Button {
      selection = tab
    } label: {
      Text(title(tab))
        .font(DesignTokens.Typography.secondary.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(isSelected ? .primary : .secondary)
        .lineLimit(1)
        .frame(width: tabWidth, height: Self.tabHeight)
        .background {
          if isSelected {
            shape.fill(DesignTokens.Palette.selection)
          }
        }
        .contentShape(shape)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityIdentifier(controlID(tab))
    .hitTestAnchor(controlID(tab))
  }
}
