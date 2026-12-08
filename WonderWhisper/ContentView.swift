//
//  ContentView.swift
//  WonderWhisper
//
//  Created by Dane Kapoor on 4/9/25.
//

import AppKit
import SwiftUI

/// The main window: a slim black sidebar (Timeline filters, then the pages that set up each
/// mode) and a page with one header (title, search, a More menu and Start Meeting). The window
/// has no title bar band; the traffic lights sit over the sidebar. Paper "A · darker".
struct ContentView: View {
  @ObservedObject var vm: DictationViewModel
  @Environment(\.openSettings) private var openSettings
  @Environment(\.openWindow) private var openWindow
  @State private var missingPermissions: [String] = []
  @State private var search = ""
  @State private var isSearching = false
  /// The recording Compare Models opens with, from a Timeline entry's menu.
  @State private var comparisonSource: ModelComparisonSource?
  /// Where Compare Models' Back returns when it was opened from an entry.
  @State private var comparisonOrigin: (page: SimpleSidebarItem, title: String)?
  /// The meeting open in place of a Timeline page, and where its Back returns.
  @State private var openMeeting: (id: UUID, backTitle: String)?

  var body: some View {
    NavigationSplitView {
      MainSidebar(vm: vm, history: vm.history, meetings: vm.meetingCoordinator, selection: selectionBinding)
        .navigationSplitViewColumnWidth(min: 180, ideal: Layout.sidebar, max: 260)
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
      // A page's scroll view grows up into the title bar area, so the header is a bar above
      // it (or it takes the header's clicks) and the page scrolls under it.
      .modifier(HeaderBar {
        MainHeader(
          page: vm.simpleSidebarSelection,
          meetings: vm.meetingCoordinator,
          search: $search,
          isSearching: $isSearching,
          coversTimeline: coversTimeline,
          onSelect: { vm.simpleSidebarSelection = $0 }
        )
      })
      .background(DesignTokens.Palette.windowBackground)
      .ignoresSafeArea(.container, edges: .top)
      .navigationTitle(vm.simpleSidebarSelection.pageTitle)
    }
    .toolbar(removing: .sidebarToggle)
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    .frame(minWidth: 780, minHeight: 500)
    .onChange(of: vm.simpleSidebarSelection) { _, page in
      openMeeting = nil
      if page != .comparison { comparisonOrigin = nil }
    }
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
    .background(DesignTokens.Palette.sidebarBackground)
    .help("Open Settings (⌘,)")
  }

  /// The Timeline page a meeting or Compare was opened from. It stays mounted, hidden, under
  /// that page so Back returns to the same scroll position, open card and search.
  private var timelineUnderneath: SimpleSidebarItem? {
    let page = vm.simpleSidebarSelection
    return page.timelineFilter != nil ? page : page == .comparison ? comparisonOrigin?.page : nil
  }

  private var coversTimeline: Bool {
    timelineUnderneath != nil && (openMeeting != nil || vm.simpleSidebarSelection == .comparison)
  }

  private var detail: some View {
    ZStack {
      if let timelinePage = timelineUnderneath, let filter = timelinePage.timelineFilter {
        TimelinePage(
          vm: vm,
          history: vm.history,
          meetings: vm.meetingCoordinator,
          filter: filter,
          search: isSearching ? search : "",
          onCompare: { entry, backTitle in
            comparisonSource = ModelComparisonSource(entry: entry)
            comparisonOrigin = (timelinePage, backTitle)
            vm.simpleSidebarSelection = .comparison
          },
          onOpenMeeting: { session, backTitle in
            openMeeting = (session.id, backTitle)
          }
        )
        .opacity(coversTimeline ? 0 : 1)
        .allowsHitTesting(!coversTimeline)
        .accessibilityHidden(coversTimeline)
      }
      pageContent
    }
  }

  /// The selected page, or the meeting open over a Timeline page.
  @ViewBuilder
  private var pageContent: some View {
    let page = vm.simpleSidebarSelection
    if page.timelineFilter != nil, let meeting = openMeeting {
      MeetingDetailPage(
        coordinator: vm.meetingCoordinator,
        sessionID: meeting.id,
        backTitle: meeting.backTitle,
        onBack: { openMeeting = nil }
      )
      .id(meeting.id)
      .background(DesignTokens.Palette.windowBackground)
    } else if page.timelineFilter == nil {
      switch page {
      case .dictation:
        SimplePromptEditorView(vm: vm, kind: .dictation)
      case .command:
        SimplePromptEditorView(vm: vm, kind: .command)
      case .vocabulary:
        VocabularyView(vm: vm)
      case .comparison:
        ModelComparisonView(
          vm: vm,
          source: $comparisonSource,
          backTitle: comparisonOrigin?.title,
          onBack: {
            if let origin = comparisonOrigin { vm.simpleSidebarSelection = origin.page }
          }
        )
        .background(DesignTokens.Palette.windowBackground)
      case .history, .dictations, .commands, .meetings:
        EmptyView()
      }
    }
  }

  private func refreshPermissions() {
    missingPermissions = PermissionsView.missingPermissionTitles()
  }

  enum Layout {
    /// Paper: the sidebar column is 208 wide.
    static let sidebar: CGFloat = 208
  }
}

/// Puts the header above the page as a top bar: the page scrolls under it, blurred by the
/// system scroll edge effect on macOS 26 and later, and hidden by the page surface before.
private struct HeaderBar<Header: View>: ViewModifier {
  @ViewBuilder var header: Header

  func body(content: Content) -> some View {
    if #available(macOS 26, *) {
      content
        .safeAreaBar(edge: .top, spacing: 0) { header }
        // A blur under the header, with no line: Paper's header has no divider.
        .scrollEdgeEffectStyle(.soft, for: .top)
    } else {
      content.safeAreaInset(edge: .top, spacing: 0) {
        header.background(DesignTokens.Palette.windowBackground)
      }
    }
  }
}

/// The sidebar with live counts beside the Timeline filters.
private struct MainSidebar: View {
  @ObservedObject var vm: DictationViewModel
  @ObservedObject var history: HistoryStore
  @ObservedObject var meetings: MeetingCoordinator
  @Binding var selection: SimpleSidebarItem?

  var body: some View {
    MainSidebarList(selection: $selection, counts: counts)
  }

  private var counts: [SimpleSidebarItem: Int] {
    let entries = history.displayEntries.filter { !$0.isBlank }
    let commands = entries.filter { $0.kind == .command }.count
    let meetingCount = meetings.sessions.count + meetings.importedSessions.count
    return [
      .history: entries.count + meetingCount,
      .dictations: entries.count - commands,
      .commands: commands,
      .meetings: meetingCount
    ]
  }
}

/// The sidebar list: the Timeline filters with counts, then "Set up" and its pages, each a
/// `SidebarItem` on the black sidebar surface.
struct MainSidebarList: View {
  @Binding var selection: SimpleSidebarItem?
  var counts: [SimpleSidebarItem: Int] = [:]

  var body: some View {
    List(selection: $selection) {
      ForEach(SimpleSidebarItem.Group.allCases) { group in
        Section {
          ForEach(group.items) { item in
            SidebarItem(
              item.title,
              systemImage: item.systemImage,
              isSelected: item == selection,
              count: counts[item]
            )
            .tag(item)
          }
        } header: {
          if let title = group.title {
            Text(title)
              .font(.caption.weight(.semibold))
              .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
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
