import SwiftUI

/// The main window header (Paper "Header A"): the page title on the content surface with no
/// band or divider, then search and a More menu as icons and Start Meeting as the one filled
/// action. It sits in the title bar area, level with the traffic lights.
struct MainHeader: View {
  let page: SimpleSidebarItem
  @ObservedObject var meetings: MeetingCoordinator
  @Binding var search: String
  @Binding var isSearching: Bool
  /// A meeting or Compare opened from the Timeline covers it: search hides (so ⌘F does
  /// nothing) and its query is kept for Back.
  var coversTimeline = false
  var onSelect: (SimpleSidebarItem) -> Void

  @Environment(\.startMeeting) private var startMeeting
  @FocusState private var searchFocused: Bool
  /// Why Start Meeting did not start one (a missing key, say), shown on any page.
  @State private var startError: String?

  var body: some View {
    HStack(spacing: 6) {
      Text(page.pageTitle)
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(1)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: DesignTokens.Spacing.small)
      if page.timelineFilter != nil && !coversTimeline {
        searchControl
      }
      moreMenu
      meetingButton
        .padding(.leading, DesignTokens.Spacing.xxSmall)
    }
    .padding(.leading, 28)
    .padding(.trailing, 20)
    .frame(height: Layout.height)
    .onChange(of: page) { _, newPage in
      if newPage.timelineFilter == nil && !coversTimeline { closeSearch() }
    }
    .alert(
      "Couldn\u{2019}t start the meeting",
      isPresented: Binding(get: { startError != nil }, set: { if !$0 { startError = nil } }),
      presenting: startError
    ) { _ in
      Button("Meeting Settings\u{2026}") { SettingsRouter.shared.show(.meetings) }
      Button("OK", role: .cancel) {}
    } message: { error in
      Text(error)
    }
  }

  // MARK: - Search

  @ViewBuilder private var searchControl: some View {
    if isSearching {
      TextField("Search", text: $search, prompt: Text("Search"))
        .textFieldStyle(.roundedBorder)
        .frame(width: 200)
        .focused($searchFocused)
        .onExitCommand(perform: closeSearch)
        .onAppear { searchFocused = true }
        .accessibilityLabel("Search the timeline")
        .overlay(alignment: .trailing) {
          Button(action: closeSearch) {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
              .frame(width: 18, height: 18)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          // Escape closes search wherever focus is, not only in the field.
          .keyboardShortcut(.cancelAction)
          .padding(.trailing, 3)
          .help("Close search (Esc)")
          .accessibilityLabel("Close search")
        }
    } else {
      iconButton("magnifyingglass", label: "Search") {
        isSearching = true
      }
      .keyboardShortcut("f", modifiers: .command)
      .help("Search (⌘F)")
    }
  }

  private func closeSearch() {
    search = ""
    isSearching = false
  }

  // MARK: - More

  /// Pages that are not in the sidebar, meeting detection and Settings.
  private var moreMenu: some View {
    Menu {
      Button("Compare Models", systemImage: "square.split.2x1") { onSelect(.comparison) }
      Divider()
      Toggle("Detect Meetings Automatically", isOn: $meetings.automaticDetectionEnabled)
      Button("Meeting Settings\u{2026}") { SettingsRouter.shared.show(.meetings) }
      Divider()
      Button("Settings\u{2026}") { SettingsRouter.shared.openSettingsWindow() }
    } label: {
      Image(systemName: "ellipsis")
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
        .frame(width: Layout.iconSize, height: Layout.iconSize)
        .contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More")
    .accessibilityLabel("More")
  }

  private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
        .frame(width: Layout.iconSize, height: Layout.iconSize)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  // MARK: - Meeting

  /// Start Meeting, or Stop Meeting while one records: a filled capsule with a red mark.
  private var meetingButton: some View {
    let isRecording = meetings.activeSessionID != nil
    return Button {
      Task {
        if isRecording {
          await meetings.stopMeeting()
        } else {
          await startMeeting(meetings)
          if meetings.activeSessionID == nil, let error = meetings.lastError {
            startError = error
          }
        }
      }
    } label: {
      HStack(spacing: 7) {
        if isRecording {
          RoundedRectangle(cornerRadius: 1.5)
            .fill(DesignTokens.Palette.recording)
            .frame(width: 8, height: 8)
        } else {
          Circle()
            .fill(DesignTokens.Palette.recording)
            .frame(width: 8, height: 8)
        }
        Text(isRecording ? "Stop Meeting" : "Start Meeting")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(DesignTokens.Palette.onPrimary)
      }
      .padding(.leading, 11)
      .padding(.trailing, 13)
      .frame(height: Layout.iconSize)
      .background(DesignTokens.Palette.primary, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(
      isRecording
        ? meetings.isStopping
        : meetings.isLoadingSessions || meetings.isStarting || meetings.isStopping
    )
    .help(isRecording ? "Stop recording this meeting" : "Record your microphone and all Mac audio")
  }

  enum Layout {
    /// Paper: the header is 52 tall, the height of a unified title bar.
    static let height: CGFloat = 52
    static let iconSize: CGFloat = 28
  }
}

extension EnvironmentValues {
  /// What Start Meeting runs. Tests replace it so a click records nothing.
  @Entry var startMeeting: @MainActor (MeetingCoordinator) async -> Void = {
    await $0.startManualMeeting()
  }
}
