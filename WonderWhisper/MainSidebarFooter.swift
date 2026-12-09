import SwiftUI

/// The bottom of the main window sidebar: Settings, with the update control at the row's
/// trailing end so a waiting update shows without adding a row.
struct MainSidebarFooter: View {
  @ObservedObject var updates: UpdateAvailability
  var openSettings: @MainActor () -> Void = { SettingsRouter.shared.openSettingsWindow() }

  enum ControlID {
    static let settings = "sidebar.settings"
  }

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xxSmall) {
      Button(action: openSettings) {
        Label("Settings", systemImage: "gearshape")
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .foregroundStyle(.secondary)
      .hitTestAnchor(ControlID.settings)
      .help("Open Settings (⌘,)")

      UpdateSidebarControl(updates: updates)
    }
    // Lines the gear up with the sidebar row icons above it.
    .padding(.leading, DesignTokens.Spacing.medium + DesignTokens.Spacing.xxSmall)
    .padding(.trailing, DesignTokens.Spacing.xSmall)
    .padding(.vertical, DesignTokens.Spacing.small)
    .background(DesignTokens.Palette.sidebarBackground)
  }
}
