import SwiftUI

/// The Beeper / MCP server switch at the top of Settings › Integrations: a `NeutralTabBar` with
/// one tab per integration, wide enough for "MCP server" in semibold.
struct IntegrationsTabBar: View {
  @Binding var selection: SettingsTab.Integration

  /// Accessibility identifier of an integration's tab, for VoiceOver and tests.
  static func controlID(for integration: SettingsTab.Integration) -> String {
    "integrations.tab.\(integration.rawValue)"
  }

  var body: some View {
    NeutralTabBar(
      tabs: SettingsTab.Integration.allCases,
      selection: $selection,
      label: "Integration",
      title: { $0.title },
      controlID: { Self.controlID(for: $0) }
    )
  }
}

#Preview {
  IntegrationsTabBar(selection: .constant(.beeper))
    .padding()
    .background(DesignTokens.Palette.windowBackground)
}
