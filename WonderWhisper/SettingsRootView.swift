import SwiftUI

/// Root of the Settings window (Cmd+,): a sidebar of pages beside the selected page, each a
/// grouped form. The window title follows the selected page.
struct SettingsRootView: View {
  @ObservedObject var vm: DictationViewModel
  @ObservedObject var router: SettingsRouter = .shared
  @Environment(\.openSettings) private var openSettings
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    NavigationSplitView {
      // The column width alone is ignored inside the fixed-size window (it stays at 144 pt and
      // cuts "Transcription" short); a minimum width on the content is honoured.
      SettingsSidebar(selection: $router.selectedTab)
        .frame(minWidth: DesignTokens.Width.settingsSidebar)
        .navigationSplitViewColumnWidth(DesignTokens.Width.settingsSidebar)
        .toolbar(removing: .sidebarToggle)
    } detail: {
      pane(for: router.selectedTab)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.Palette.windowBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          noticeBar
        }
        .navigationTitle(router.selectedTab.title)
    }
    .frame(
      width: DesignTokens.Width.settingsWindow,
      height: DesignTokens.Width.settingsWindowHeight
    )
    .onAppear {
      router.openSettingsAction = openSettings
      router.openWindowAction = openWindow
    }
  }

  @ViewBuilder
  private func pane(for tab: SettingsTab) -> some View {
    switch tab {
    case .general:
      GeneralSettingsPane(vm: vm)
    case .transcription:
      TranscriptionSettingsPane(vm: vm)
    case .models:
      ModelsSettingsPane(vm: vm)
    case .audio:
      AudioSettingsPane(vm: vm)
    case .meetings:
      MeetingSettingsPane(
        coordinator: vm.meetingCoordinator,
        favoriteModels: vm.favoriteOpenRouterModels
      )
    case .shortcuts:
      ShortcutsSettingsPane(vm: vm)
    case .integrations:
      IntegrationsSettingsPane(vm: vm, selection: $router.selectedIntegration)
    case .permissions:
      PermissionsView()
    }
  }

  /// The last save/validation message from the view model (key saved, invalid key, etc.).
  @ViewBuilder
  private var noticeBar: some View {
    if let notice = vm.settingsNotice {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        StatusBadge(SettingsNotice.kind(for: notice), notice)
          .textSelection(.enabled)
          .lineLimit(2)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        Button {
          vm.settingsNotice = nil
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .help("Dismiss")
        .accessibilityLabel("Dismiss message")
      }
      .padding(.horizontal, DesignTokens.Spacing.medium)
      .padding(.vertical, DesignTokens.Spacing.xSmall)
      .background(.bar)
      .overlay(alignment: .top) { Divider() }
    }
  }
}

/// The Settings window's page list: one `SidebarItem` per page, in `SettingsTab.sidebarGroups`.
struct SettingsSidebar: View {
  @Binding var selection: SettingsTab

  var body: some View {
    List(selection: optionalSelection) {
      ForEach(Array(SettingsTab.sidebarGroups.enumerated()), id: \.offset) { _, group in
        Section {
          ForEach(group) { tab in
            SidebarItem(tab.title, systemImage: tab.systemImage, isSelected: tab == selection)
              .tag(tab)
          }
        }
      }
    }
    .listStyle(.sidebar)
    .sidebarSurface()
    .accessibilityLabel("Settings pages")
  }

  /// `List` selection is optional; clicking empty space must not clear the page.
  private var optionalSelection: Binding<SettingsTab?> {
    Binding(
      get: { selection },
      set: { newValue in
        if let newValue { selection = newValue }
      }
    )
  }
}
