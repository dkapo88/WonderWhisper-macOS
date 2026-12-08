//
//  ContentView.swift
//  WonderWhisper
//
//  Created by Dane Kapoor on 4/9/25.
//

import AppKit
import SwiftUI

struct ContentView: View {
  @ObservedObject var vm: DictationViewModel
  @Environment(\.openSettings) private var openSettings
  @Environment(\.openWindow) private var openWindow
  @State private var missingPermissions: [String] = []

  var body: some View {
    NavigationSplitView {
      // The same column width as the Settings sidebar, so both windows read as one app.
      MainSidebarList(selection: selectionBinding)
        .navigationSplitViewColumnWidth(
          min: DesignTokens.Width.settingsSidebar,
          ideal: DesignTokens.Width.settingsSidebar,
          max: 260
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
          settingsButton
        }
    } detail: {
      VStack(spacing: 0) {
        if !missingPermissions.isEmpty {
          PermissionsBanner(missing: missingPermissions) {
            SettingsRouter.shared.show(.permissions)
          }
        }
        detail
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .background(DesignTokens.Palette.windowBackground)
      .navigationTitle(vm.simpleSidebarSelection.title)
    }
    .frame(minWidth: 780, minHeight: 500)
    .onAppear {
      SettingsRouter.shared.openSettingsAction = openSettings
      SettingsRouter.shared.openWindowAction = openWindow
      refreshPermissions()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in
      refreshPermissions()
    }
  }

  private var selectionBinding: Binding<SimpleSidebarItem?> {
    Binding(
      get: { vm.simpleSidebarSelection },
      set: { newValue in
        guard let newValue else { return }
        vm.simpleSidebarSelection = newValue
      }
    )
  }

  private var settingsButton: some View {
    Button {
      SettingsRouter.shared.openSettingsWindow()
    } label: {
      Label("Settings", systemImage: "gearshape")
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.secondary)
    // Lines the gear up with the sidebar row icons above it.
    .padding(.horizontal, DesignTokens.Spacing.medium + DesignTokens.Spacing.xxSmall)
    .padding(.vertical, DesignTokens.Spacing.small)
    .help("Open Settings (⌘,)")
  }

  @ViewBuilder
  private var detail: some View {
    switch vm.simpleSidebarSelection {
    case .dictation:
      SimplePromptEditorView(vm: vm, kind: .dictation)
    case .command:
      SimplePromptEditorView(vm: vm, kind: .command)
    case .hermes:
      HermesAgentView(vm: vm)
    case .meetings:
      MeetingView(coordinator: vm.meetingCoordinator)
    case .vocabulary:
      VocabularyView(vm: vm)
    case .history:
      SimpleHistoryView(vm: vm)
    case .comparison:
      ModelComparisonView(vm: vm)
    }
  }

  private func refreshPermissions() {
    missingPermissions = PermissionsView.missingPermissionTitles()
  }
}

/// The sidebar of work surfaces, styled like the Settings sidebar: untitled groups (Library,
/// Modes, Agents, Tools) set apart by space, one `SidebarItem` per page.
struct MainSidebarList: View {
  @Binding var selection: SimpleSidebarItem?

  var body: some View {
    List(selection: $selection) {
      ForEach(SimpleSidebarItem.Group.allCases) { group in
        Section {
          ForEach(group.items) { item in
            SidebarItem(item.title, systemImage: item.systemImage, isSelected: item == selection)
              .tag(item)
          }
        }
      }
    }
    .listStyle(.sidebar)
    .sidebarSurface()
    .accessibilityLabel("Pages")
  }
}

#Preview {
  ContentView(vm: DictationViewModel())
}
