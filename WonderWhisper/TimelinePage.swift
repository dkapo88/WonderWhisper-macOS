import AppKit
import SwiftUI

/// The Timeline home: dictations, commands and meetings grouped by day, newest first. A row
/// opens in place to show its output and transcript with Copy and Reprocess; the rest is in
/// its menu. Replaces History. Layout from Paper "A · darker · Timeline home".
struct TimelinePage: View {
  @ObservedObject var vm: DictationViewModel
  @ObservedObject var history: HistoryStore
  @ObservedObject var meetings: MeetingCoordinator
  let filter: TimelineFilter
  let search: String
  /// Opens Compare Models with this recording's transcript; the title is where Back returns.
  var onCompare: (HistoryEntry, _ backTitle: String) -> Void
  /// Opens a meeting's page; the title is where Back returns.
  var onOpenMeeting: (MeetingSession, _ backTitle: String) -> Void

  /// Which entry is open: the newest until the person opens or closes one.
  @State private var expansion: Expansion = .newest
  @State private var promptEntry: HistoryEntry?
  @State private var entryPendingDeletion: HistoryEntry?

  enum Expansion: Equatable {
    case newest
    case none
    case entry(UUID)
  }

  private var items: [TimelineItem] {
    TimelineItem.items(
      entries: history.displayEntries,
      meetings: filter.includesMeetings ? meetings.sessions + meetings.importedSessions : [],
      filter: filter,
      search: search
    )
  }

  var body: some View {
    let groups = TimelineDayGroup.groups(for: items)
    let newestEntryID = groups.lazy.flatMap(\.items).first {
      if case .entry = $0 { return true }
      return false
    }?.id
    VStack(spacing: 0) {
      if filter == .meetings, let status = meetingStatus {
        MeetingStatusLine(status: status, error: meetings.lastError)
          .frame(maxWidth: Layout.column, alignment: .leading)
          .padding(.horizontal, DesignTokens.Spacing.large)
          .frame(maxWidth: .infinity)
      }
      if groups.isEmpty && canLoadMore {
        // Older pages may hold matches for this filter or search: keep loading.
        ProgressView()
          .controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .task(id: history.isLoadingMore) { loadMoreIfIdle() }
      } else if groups.isEmpty {
        emptyState
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
              dayHeader(group, isFirst: index == 0)
              ForEach(group.items) { item in
                row(
                  item,
                  isExpanded: isExpanded(item.id, newest: newestEntryID),
                  backTitle: filter == .meetings ? SimpleSidebarItem.meetings.title : group.title
                )
              }
            }
            if canLoadMore {
              ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(DesignTokens.Spacing.medium)
                .task(id: history.isLoadingMore) { loadMoreIfIdle() }
            }
          }
          .frame(maxWidth: Layout.column)
          .padding(.horizontal, DesignTokens.Spacing.large)
          .padding(.bottom, DesignTokens.Spacing.xLarge)
          .frame(maxWidth: .infinity)
        }
      }
    }
    .sheet(item: $promptEntry) { entry in
      PromptDebugView(entry: entry)
    }
    .alert(
      "Delete this entry?",
      isPresented: Binding(
        get: { entryPendingDeletion != nil },
        set: { if !$0 { entryPendingDeletion = nil } }
      ),
      presenting: entryPendingDeletion
    ) { entry in
      Button("Delete", role: .destructive) {
        history.delete(entry: entry)
        entryPendingDeletion = nil
      }
      Button("Cancel", role: .cancel) { entryPendingDeletion = nil }
    } message: { _ in
      Text("This removes its text, transcript, and locally stored audio.")
    }
  }

  /// Meetings aren't paged, and a page at the history limit loads nothing, so stop there
  /// rather than spin.
  private var canLoadMore: Bool {
    filter != .meetings && history.hasMoreEntries
      && history.entries.count < history.maxEntries
  }

  private func loadMoreIfIdle() {
    if canLoadMore && !history.isLoadingMore { history.loadNextPage() }
  }

  private func isExpanded(_ id: UUID, newest: UUID?) -> Bool {
    switch expansion {
    case .newest: return id == newest
    case .none: return false
    case .entry(let expanded): return id == expanded
    }
  }

  @ViewBuilder private var emptyState: some View {
    if !search.isEmpty {
      EmptyStateView("No results", systemImage: "magnifyingglass", message: "Nothing matches \u{201C}\(search)\u{201D}.")
    } else {
      switch filter {
      case .all:
        EmptyStateView(
          "Nothing yet",
          systemImage: "list.bullet.rectangle",
          message: "Your dictations, commands and meetings appear here."
        )
      case .dictations:
        EmptyStateView("No dictations yet", systemImage: "mic", message: "Your dictations appear here.")
      case .commands:
        EmptyStateView(
          "No commands yet",
          systemImage: "wand.and.stars",
          message: "Commands you run from now on appear here."
        )
      case .meetings:
        EmptyStateView(
          meetings.isLoadingSessions ? "Loading meetings\u{2026}" : "No meetings yet",
          systemImage: "person.2",
          message: "Start one with Start Meeting."
        )
      }
    }
  }

  // MARK: - Day header

  /// The first day has a large title and, on the right, the voice engine and the dictation
  /// template picker. Later days have a smaller title with the summary beside it.
  @ViewBuilder
  private func dayHeader(_ group: TimelineDayGroup, isFirst: Bool) -> some View {
    if isFirst {
      HStack(alignment: .lastTextBaseline, spacing: DesignTokens.Spacing.small) {
        VStack(alignment: .leading, spacing: 2) {
          Text(group.title)
            .font(.system(size: 28, weight: .bold))
            .tracking(-0.56)
          Text(group.summary())
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .layoutPriority(1)
        Spacer(minLength: DesignTokens.Spacing.small)
        // What the next dictation uses; not about meetings.
        if filter != .meetings {
          readyLine
        }
      }
      .padding(.leading, Layout.timeColumn)
      .padding(.top, 28)
      .padding(.bottom, 18)
    } else {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(group.title)
          .font(.system(size: 20, weight: .bold))
          .tracking(-0.2)
        Text(group.summary())
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      .padding(.leading, Layout.timeColumn)
      .padding(.top, 30)
      .padding(.bottom, 14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .top) { hairline }
    }
  }

  /// "Parakeet (On-device) · Clean prose ⌄": what the next dictation uses, with the template
  /// picker. Templates are edited on the Dictation page.
  /// In a narrow window the engine name gives way to the picker rather than truncating.
  private var readyLine: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        Text(vm.simpleVoiceEngine.displayName)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .fixedSize()
        templateMenu
      }
      templateMenu
    }
  }

  private var templateMenu: some View {
    Menu {
      Picker("Dictation prompt", selection: templateBinding) {
        Text("None").tag(UUID?.none)
        ForEach(vm.dictationPromptTemplates) { template in
          Text(template.name).tag(Optional(template.id))
        }
      }
      .pickerStyle(.inline)
      Divider()
      Button("Edit Prompts\u{2026}") {
        vm.simpleSidebarSelection = .dictation
      }
    } label: {
      Text(currentTemplateName)
    }
    .menuStyle(.button)
    .controlSize(.small)
    .fixedSize()
    .help("Dictation prompt template")
  }

  private var templateBinding: Binding<UUID?> {
    Binding(
      get: { vm.selectedDictationPromptTemplateID },
      set: { newValue in
        if let id = newValue {
          vm.applyDictationPromptTemplate(id: id)
        } else {
          vm.selectedDictationPromptTemplateID = nil
        }
      }
    )
  }

  private var currentTemplateName: String {
    vm.dictationPromptTemplates.first { $0.id == vm.selectedDictationPromptTemplateID }?.name
      ?? "No template"
  }

  // MARK: - Rows

  /// Status lines that only say nothing is happening; the Meetings page hides them.
  static let idleMeetingStatuses: Set<String> = ["Ready", "Watching for meetings"]

  /// What the meetings coordinator is doing, when there is something to say: recording,
  /// loading, an error or a status other than idle.
  private var meetingStatus: MeetingStatusLine.Status? {
    if meetings.isLoadingSessions { return .init(text: "Loading meetings\u{2026}", isRecording: false) }
    let isRecording = meetings.activeSessionID != nil
    guard isRecording
      || meetings.lastError != nil
      || !Self.idleMeetingStatuses.contains(meetings.statusMessage)
    else { return nil }
    return .init(text: meetings.statusMessage, isRecording: isRecording)
  }

  @ViewBuilder
  private func row(_ item: TimelineItem, isExpanded: Bool, backTitle: String) -> some View {
    switch item {
    case .entry(let entry):
      TimelineEntryRow(
        entry: entry,
        origin: history.importedOrigins[entry.id],
        isImported: history.isImported(entry),
        isExpanded: isExpanded,
        isBusy: vm.isDictationBusy,
        onToggle: { toggle(entry.id, isExpanded: isExpanded) },
        onReprocess: { Task { await vm.reprocessHistoryEntry(entry) } },
        onCompare: { onCompare(entry, backTitle) },
        onViewPrompt: { promptEntry = entry },
        onShowAudio: { history.revealInFinder(entry: entry) },
        onDelete: { entryPendingDeletion = entry }
      )
    case .meeting(let session):
      TimelineMeetingRow(
        session: session,
        origin: meetings.importedOrigins[session.id],
        isRecording: session.id == meetings.activeSessionID,
        onOpen: { onOpenMeeting(session, backTitle) }
      )
    }
  }

  private func toggle(_ id: UUID, isExpanded: Bool) {
    withAnimation(.easeInOut(duration: 0.15)) {
      expansion = isExpanded ? .none : .entry(id)
    }
  }

  private var hairline: some View {
    Rectangle()
      .fill(DesignTokens.Palette.separator)
      .frame(height: 0.5)
  }

  enum Layout {
    /// The reading column, time column included.
    static let column: CGFloat = 680
    static let timeColumn: CGFloat = 64
  }
}

// MARK: - Entry row

/// A dictation or command: the time, the text and one line of metadata. Hovering shows Copy,
/// Reprocess and a menu; opening it shows Output and Transcript on a card.
private struct TimelineEntryRow: View {
  let entry: HistoryEntry
  /// The Mac an imported entry came from; nil for this Mac's own.
  let origin: String?
  let isImported: Bool
  let isExpanded: Bool
  let isBusy: Bool
  let onToggle: () -> Void
  let onReprocess: () -> Void
  let onCompare: () -> Void
  let onViewPrompt: () -> Void
  let onShowAudio: () -> Void
  let onDelete: () -> Void

  @State private var isHovered = false
  @State private var showsTranscript = false

  private var hasOutput: Bool {
    !entry.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Button(action: onToggle) {
        Text(entry.date.formatted(date: .omitted, time: .shortened))
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .frame(width: TimelinePage.Layout.timeColumn, alignment: .leading)
          .padding(.top, isExpanded ? 16 : 3)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isExpanded ? "Collapse" : "Expand")
      .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
      if isExpanded {
        card
      } else {
        collapsed
      }
    }
    .padding(.vertical, isExpanded ? 14 : 12)
    .overlay(alignment: .top) {
      Rectangle().fill(DesignTokens.Palette.separator).frame(height: 0.5)
    }
    .contentShape(Rectangle())
    .onHover { isHovered = $0 }
    .contextMenu { menuItems(includeQuickActions: true) }
  }

  private var collapsed: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button(action: onToggle) {
        Text(entry.previewText)
          .font(.system(size: 15))
          .lineSpacing(4)
          .lineLimit(3)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Shows the output and transcript")
      HStack(spacing: DesignTokens.Spacing.small) {
        meta(includesModel: false)
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        quickActions
          .opacity(isHovered ? 1 : 0)
          .accessibilityHidden(!isHovered)
      }
    }
  }

  private var card: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
      HStack(spacing: 10) {
        if hasOutput && entry.output != entry.transcript {
          Picker("Text", selection: $showsTranscript) {
            Text("Output").tag(false)
            Text("Transcript").tag(true)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .controlSize(.small)
          .fixedSize()
        }
        Spacer(minLength: DesignTokens.Spacing.xSmall)
        Button("Copy") { copy(shownText) }
          .buttonStyle(.primary)
          .controlSize(.small)
          .disabled(shownText.isEmpty)
        if !isImported {
          Button("Reprocess", action: onReprocess)
            .buttonStyle(.outline)
            .controlSize(.small)
            .disabled(isBusy)
            .help("Run this recording through the current model and prompt again")
        }
        entryMenu(includeQuickActions: false)
          .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
      }
      Text(shownText.isEmpty ? "Nothing was captured." : shownText)
        .font(.system(size: 17))
        .lineSpacing(5)
        .foregroundStyle(shownText.isEmpty ? .secondary : .primary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
      meta(includesModel: true)
    }
    .padding(.vertical, 14)
    .padding(.horizontal, DesignTokens.Spacing.medium)
    .background(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        .fill(DesignTokens.Palette.cardFill)
    )
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        .strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5)
    )
  }

  private var shownText: String {
    showsTranscript || !hasOutput ? entry.transcript : entry.output
  }

  /// The app icon (or the command symbol), then app, model and time taken.
  private func meta(includesModel: Bool) -> some View {
    var parts: [String] = []
    if entry.kind == .command { parts.append("Command") }
    parts.append(entry.appName ?? "Unknown app")
    if includesModel, let model = entry.transcriptionModel, !model.isEmpty { parts.append(model) }
    if let seconds = entry.totalSeconds { parts.append(String(format: "%.1f s", seconds)) }
    if let origin { parts.append(origin) }
    return HStack(spacing: 6) {
      if entry.kind == .command {
        Image(systemName: "wand.and.stars")
          .font(.system(size: 11))
          .foregroundStyle(DesignTokens.Palette.command)
          .accessibilityHidden(true)
      } else {
        AppIconView(bundleID: entry.bundleID, size: 14)
      }
      Text(parts.joined(separator: " · "))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }

  private var quickActions: some View {
    HStack(spacing: 14) {
      Button { copy(entry.displayText) } label: { Image(systemName: "doc.on.doc") }
        .help("Copy text")
        .accessibilityLabel("Copy text")
      if !isImported {
        Button(action: onReprocess) { Image(systemName: "arrow.clockwise") }
          .disabled(isBusy)
          .help("Reprocess")
          .accessibilityLabel("Reprocess")
      }
      entryMenu(includeQuickActions: true)
    }
    .buttonStyle(.borderless)
    .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
    .font(.system(size: 12))
  }

  private func entryMenu(includeQuickActions: Bool) -> some View {
    Menu {
      menuItems(includeQuickActions: includeQuickActions)
    } label: {
      Image(systemName: "ellipsis.circle")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("More actions")
    .accessibilityLabel("More actions")
  }

  @ViewBuilder
  private func menuItems(includeQuickActions: Bool) -> some View {
    if isExpanded {
      Button("Collapse", systemImage: "chevron.up", action: onToggle)
      Divider()
    }
    if includeQuickActions {
      Button("Copy Text", systemImage: "doc.on.doc") { copy(entry.displayText) }
      if !isImported {
        Button("Reprocess", systemImage: "arrow.clockwise", action: onReprocess)
          .disabled(isBusy)
      }
      Divider()
    }
    // Like Reprocess, only this Mac's own entries are sent to a model.
    if !isImported {
      Button("Compare Models\u{2026}", systemImage: "square.split.2x1", action: onCompare)
        .disabled(entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    if entry.llmSystemMessage != nil || entry.llmUserMessage != nil {
      Button("View Prompt\u{2026}", systemImage: "terminal", action: onViewPrompt)
    }
    if entry.audioFilename != nil {
      Button("Show Audio in Finder", systemImage: "waveform", action: onShowAudio)
    }
    Divider()
    Button("Delete\u{2026}", systemImage: "trash", role: .destructive, action: onDelete)
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}

// MARK: - Meeting row

/// A meeting on a card: title, length, app and the first line of its notes. Opens the meeting.
struct TimelineMeetingRow: View {
  let session: MeetingSession
  /// The Mac an imported meeting came from; nil for this Mac's own.
  let origin: String?
  let isRecording: Bool
  let onOpen: () -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Text(session.startedAt.formatted(date: .omitted, time: .shortened))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(width: TimelinePage.Layout.timeColumn, alignment: .leading)
        .padding(.top, 15)
      Button(action: onOpen) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: DesignTokens.Spacing.xSmall) {
            Image(systemName: "person.2")
              .font(.system(size: 13))
            Text(session.title)
              .font(.system(size: 15, weight: .semibold))
              .lineLimit(1)
            Spacer(minLength: DesignTokens.Spacing.xSmall)
            if isRecording {
              Circle()
                .fill(DesignTokens.Palette.recording)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            } else if isFinishing {
              ProgressView()
                .controlSize(.mini)
                .accessibilityHidden(true)
            }
            Text(metadata)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          if let summary {
            Text(summary)
              .font(.system(size: 13))
              .lineSpacing(3)
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .multilineTextAlignment(.leading)
          }
        }
        .padding(.vertical, DesignTokens.Spacing.small)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
            .fill(DesignTokens.Palette.cardFill)
        )
        .overlay(
          RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
            .strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5)
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Opens the meeting")
    }
    .padding(.vertical, 12)
    .overlay(alignment: .top) {
      Rectangle().fill(DesignTokens.Palette.separator).frame(height: 0.5)
    }
  }

  /// Stopped, with its transcript or notes still being finished.
  private var isFinishing: Bool { !isRecording && session.status == .processing }

  /// "42m · Zoom", "Recording" while it runs, or "Finishing…" until it is saved.
  private var metadata: String {
    if isRecording { return "Recording" }
    if isFinishing { return "Finishing\u{2026}" }
    var parts = [MeetingDurationText.text(for: session.duration)]
    if let app = session.detectedApp, !app.isEmpty { parts.append(app) }
    let speakers = session.speakerNames.count
    if speakers > 1 { parts.append("\(speakers) speakers") }
    if let origin { parts.append(origin) }
    return parts.joined(separator: " · ")
  }

  /// The first line of the notes that is not a heading, without Markdown marks.
  private var summary: String? {
    guard let notes = session.notesMarkdown else { return nil }
    let line = notes
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty && !$0.hasPrefix("#") }
    guard let line else { return nil }
    let stripped = line
      .replacingOccurrences(of: "**", with: "")
      .trimmingCharacters(in: CharacterSet(charactersIn: "-*• ").union(.whitespaces))
    return stripped.isEmpty ? nil : stripped
  }
}

// MARK: - Meeting status

/// What meetings are doing above the Meetings page: a red dot while one records, the status
/// text, and the last error.
struct MeetingStatusLine: View {
  struct Status: Equatable {
    let text: String
    let isRecording: Bool
  }

  let status: Status
  let error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
      HStack(spacing: 6) {
        Circle()
          .fill(status.isRecording ? DesignTokens.Palette.recording : Color.secondary)
          .frame(width: 7, height: 7)
          .accessibilityHidden(true)
        Text(status.text)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      .accessibilityElement(children: .combine)
      if let error {
        StatusBadge(.warning, error)
          .font(.footnote)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.top, DesignTokens.Spacing.medium)
  }
}
