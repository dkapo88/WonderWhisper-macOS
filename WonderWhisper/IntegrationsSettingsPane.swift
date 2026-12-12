import SwiftUI

/// Settings → Integrations: Beeper and the MCP server, one at a time, switched by the tab bar at
/// the top. The whole pane sits on the page surface like every other Settings page, so the tab
/// bar reads as part of the page rather than a band above it.
struct IntegrationsSettingsPane: View {
  var vm: DictationViewModel
  @Binding var selection: SettingsTab.Integration
  /// The MCP server shown on its tab; tests pass a made-up one.
  var mcpController: MCPServerController = .shared

  var body: some View {
    VStack(spacing: 0) {
      IntegrationsTabBar(selection: $selection)
        .padding(.top, DesignTokens.Spacing.small)

      switch selection {
      case .beeper:
        BeeperSettingsForm(beeper: vm.beeper, vm: vm)
      case .mcp:
        MCPServerSettingsForm(controller: mcpController)
      }
    }
    .background(DesignTokens.Palette.windowBackground)
  }
}
