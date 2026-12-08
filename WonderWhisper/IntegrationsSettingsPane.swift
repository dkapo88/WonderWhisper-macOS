import SwiftUI

/// Settings → Integrations: Beeper and the MCP server, one at a time.
struct IntegrationsSettingsPane: View {
  @ObservedObject var vm: DictationViewModel
  @ObservedObject var router: SettingsRouter

  var body: some View {
    VStack(spacing: 0) {
      Picker("Integration", selection: $router.selectedIntegration) {
        ForEach(SettingsTab.Integration.allCases) { integration in
          Text(integration.title).tag(integration)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .padding(.top, DesignTokens.Spacing.medium)
      .accessibilityLabel("Integration")

      // Beeper is experimental, so the explanation is shown once above it.
      if router.selectedIntegration.isExperimental {
        Text(ExperimentalBadge.explanation)
          .settingsFootnote()
          .multilineTextAlignment(.center)
          .padding(.top, DesignTokens.Spacing.xSmall)
          .padding(.horizontal, DesignTokens.Spacing.medium)
      }

      switch router.selectedIntegration {
      case .beeper:
        BeeperSettingsForm(vm: vm)
      case .mcp:
        MCPServerSettingsForm(controller: .shared)
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }
}
