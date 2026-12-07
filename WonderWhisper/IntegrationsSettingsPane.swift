import SwiftUI

/// Settings → Integrations: Codex, Beeper, the Hermes connection and the MCP server, one at a
/// time.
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

      // Codex, Beeper and Hermes are experimental, so the explanation is shown once above them.
      if router.selectedIntegration.isExperimental {
        Text(ExperimentalBadge.explanation)
          .settingsFootnote()
          .multilineTextAlignment(.center)
          .padding(.top, DesignTokens.Spacing.xSmall)
          .padding(.horizontal, DesignTokens.Spacing.medium)
      }

      switch router.selectedIntegration {
      case .codex:
        CodexSettingsForm(vm: vm)
      case .beeper:
        BeeperSettingsForm(vm: vm)
      case .hermes:
        HermesSettingsForm(vm: vm)
      case .mcp:
        MCPServerSettingsForm(controller: .shared)
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }
}
