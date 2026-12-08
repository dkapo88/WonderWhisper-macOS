import SwiftUI

/// Meetings: a list of recorded meetings and the selected meeting's transcript. Recording
/// controls live in the window toolbar; all configuration is in Settings → Meetings.
struct MeetingView: View {
  @ObservedObject var coordinator: MeetingCoordinator
  @State private var sessionPendingDeletion: MeetingSession?

  var body: some View {
    Group {
      if showsOnlyEmptyState {
        // One empty state for the page, not one for the list and another for the detail.
        EmptyStateView(
          "No meetings yet",
          systemImage: "person.2",
          message: "Start one from the toolbar."
        )
      } else {
        HSplitView {
          sidebar
            .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)

          detail
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    .toolbar { toolbarContent }
    .alert(
      "Delete meeting?",
      isPresented: Binding(
        get: { sessionPendingDeletion != nil },
        set: { if !$0 { sessionPendingDeletion = nil } }
      ),
      presenting: sessionPendingDeletion
    ) { session in
      Button("Delete", role: .destructive) {
        Task { await coordinator.delete(session) }
        sessionPendingDeletion = nil
      }
      Button("Cancel", role: .cancel) {
        sessionPendingDeletion = nil
      }
    } message: { session in
      Text("This removes \(session.title), its transcript, and its locally stored audio.")
    }
  }

  // MARK: - Toolbar

  @ToolbarContentBuilder
  private var toolbarContent: some ToolbarContent {
    ToolbarItemGroup(placement: .primaryAction) {
      Toggle(isOn: $coordinator.automaticDetectionEnabled) {
        Label(
          "Auto-detect",
          systemImage: coordinator.automaticDetectionEnabled
            ? "antenna.radiowaves.left.and.right"
            : "antenna.radiowaves.left.and.right.slash"
        )
        .labelStyle(.titleAndIcon)
      }
      .toggleStyle(.button)
      .help(
        coordinator.automaticDetectionEnabled
          ? "Automatic meeting detection is on"
          : "Automatic meeting detection is off"
      )
      .accessibilityLabel("Automatic meeting detection")

      Button {
        SettingsRouter.shared.show(.meetings)
      } label: {
        Label("Meeting Settings", systemImage: "gearshape")
      }
      .help("Meeting settings")

      recordButton
    }
  }

  @ViewBuilder private var recordButton: some View {
    if coordinator.activeSessionID == nil {
      Button {
        Task { await coordinator.startManualMeeting() }
      } label: {
        Label("Start Meeting", systemImage: "record.circle")
          .labelStyle(.titleAndIcon)
      }
      .disabled(coordinator.isLoadingSessions || coordinator.isStarting || coordinator.isStopping)
      .help("Record your microphone and all Mac audio")
    } else {
      Button(role: .destructive) {
        Task { await coordinator.stopMeeting() }
      } label: {
        Label("Stop Meeting", systemImage: "stop.circle.fill")
          .labelStyle(.titleAndIcon)
          .foregroundStyle(.red)
      }
      .disabled(coordinator.isStopping)
      .help("Stop recording this meeting")
    }
  }

  // MARK: - List

  /// Status lines that only say nothing is happening; the list hides them.
  static let idleStatusMessages: Set<String> = ["Ready", "Watching for meetings"]

  private var showsStatusRow: Bool {
    coordinator.isLoadingSessions
      || coordinator.activeSessionID != nil
      || coordinator.lastError != nil
      || !Self.idleStatusMessages.contains(coordinator.statusMessage)
  }

  /// No meetings and nothing to report (no recording, error or loading).
  private var showsOnlyEmptyState: Bool {
    coordinator.hasNoMeetings && !coordinator.isLoadingSessions && !showsStatusRow
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showsStatusRow {
        statusRow
          .padding(.horizontal, DesignTokens.Spacing.small)
          .padding(.vertical, DesignTokens.Spacing.xSmall)

        Divider()
      }

      if coordinator.hasNoMeetings && !coordinator.isLoadingSessions {
        EmptyStateView(
          "No meetings yet",
          systemImage: "person.2",
          message: "Start one from the toolbar."
        )
      } else {
        List(selection: $coordinator.selectedSessionID) {
          ForEach(
            MeetingDayGroup.groups(for: coordinator.sessions + coordinator.importedSessions)
          ) { group in
            Section(group.title) {
              ForEach(group.sessions) { session in
                MeetingRow(session: session, origin: coordinator.importedOrigins[session.id])
                  .tag(session.id)
                  .neutralRowBackground(isSelected: session.id == coordinator.selectedSessionID)
              }
            }
          }
        }
        .listStyle(.inset)
        .neutralListSelection()
      }
    }
  }

  private var statusRow: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
      HStack(spacing: 6) {
        Circle()
          .fill(coordinator.activeSessionID == nil ? Color.secondary : Color.red)
          .frame(width: 7, height: 7)
          .accessibilityHidden(true)
        Text(coordinator.isLoadingSessions ? "Loading meetings…" : coordinator.statusMessage)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      .accessibilityElement(children: .combine)

      if let error = coordinator.lastError {
        StatusBadge(.warning, error)
          .font(.footnote)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  // MARK: - Detail

  /// A meeting from another Mac: read-only here (no edits, resume, exports or webhooks).
  private var importedSelection: MeetingSession? {
    coordinator.importedSessions.first { $0.id == coordinator.selectedSessionID }
  }

  @ViewBuilder
  private var detail: some View {
    if let session = coordinator.selectedSession ?? importedSelection {
      let isImported = coordinator.importedOrigins[session.id] != nil
      MeetingDetailView(
        session: session,
        isActive: session.id == coordinator.activeSessionID,
        livePreviews: session.id == coordinator.activeSessionID
          ? coordinator.liveTranscriptPreviews
          : [:],
        onTitleChange: { coordinator.updateTitle($0, for: session.id) },
        onAttendeesChange: { coordinator.updateAttendees($0, for: session.id) },
        speakerActions: MeetingSpeakerActions(
          rename: { coordinator.renameSpeaker($0, to: $1, in: session.id) },
          merge: { coordinator.mergeSpeaker($0, into: $1, in: session.id) },
          separate: { coordinator.separateSpeakers(mergedInto: $0, in: session.id) },
          accept: { coordinator.acceptSpeakerSuggestion($0, in: session.id) },
          dismiss: { coordinator.dismissSpeakerSuggestion($0, in: session.id) },
          suggest: { Task { await coordinator.requestSpeakerNameSuggestions(for: session.id) } }
        ),
        isSuggestingSpeakerNames: coordinator.speakerSuggestionSessionIDs.contains(session.id),
        canResume: !isImported && coordinator.canResumeMeeting(session),
        onResume: { Task { await coordinator.resumeMeeting(session) } },
        canRetryDiscard: coordinator.canRetryDiscard(session),
        onRetryDiscard: { Task { await coordinator.retryDiscard(session.id) } },
        isStopping: coordinator.isStopping,
        contentActionsDisabled: !coordinator.canUseMeetingContent(session.id),
        isGeneratingNotes: coordinator.noteGenerationSessionIDs.contains(session.id),
        onRegenerateNotes: { Task { await coordinator.regenerateNotes(for: session) } },
        onExport: { Task { await coordinator.exportToObsidian(session) } },
        onOpenExport: { coordinator.openExportedNote(session) },
        onCopyMarkdown: { coordinator.copyMarkdown(session) },
        onRevealAudio: { Task { await coordinator.revealAudio(session) } },
        onDelete: { sessionPendingDeletion = session },
        webhookEndpoints: coordinator.webhooks.enabledEndpoints,
        canSendToWebhooks: !isImported && coordinator.canSendToWebhooks(session),
        onSendToWebhook: { coordinator.sendToWebhooks(session, endpointID: $0) },
        webhookRecords: coordinator.webhooks.latestRecords(forNote: session.id),
        onRetryWebhook: { coordinator.retryWebhookDelivery($0) },
        canResendWebhookParts: { coordinator.canResendWebhookParts(session, endpointID: $0) },
        webhookPartTotal: {
          coordinator.webhooks.resumableSend(noteID: session.id, endpointID: $0)?.total
        },
        onResendMissingParts: {
          coordinator.resendWebhookParts(session, endpointID: $0, selection: .missing)
        },
        onResendParts: { coordinator.resendWebhookParts(session, endpointID: $0, partsText: $1) }
      )
    } else {
      EmptyStateView("No meeting selected", systemImage: "person.2")
    }
  }
}

private struct MeetingRow: View {
  let session: MeetingSession
  /// The Mac an imported meeting came from; nil for this Mac's own.
  let origin: String?

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall / 2) {
      HStack(spacing: 6) {
        if session.status == .recording || session.status == .processing {
          Circle()
            .fill(DesignTokens.Palette.recording)
            .frame(width: 7, height: 7)
            .accessibilityLabel("Recording")
        }
        Text(session.title)
          .lineLimit(1)
      }
      Text(metadata)
        .font(DesignTokens.Typography.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .padding(.vertical, DesignTokens.Spacing.xxSmall / 2)
    .accessibilityElement(children: .combine)
  }

  private var metadata: String {
    let time = session.startedAt.formatted(date: .omitted, time: .shortened)
    let base = "\(time) · \(MeetingDurationText.text(for: session.duration))"
    return origin.map { "\(base) · \($0)" } ?? base
  }
}

private struct MeetingDetailView: View {
  private static let topAnchorID = "meeting-detail-top"

  let session: MeetingSession
  let isActive: Bool
  let livePreviews: [MeetingAudioSource: String]
  let onTitleChange: (String) -> Void
  let onAttendeesChange: (String) -> Void
  let speakerActions: MeetingSpeakerActions
  let isSuggestingSpeakerNames: Bool
  let canResume: Bool
  let onResume: () -> Void
  let canRetryDiscard: Bool
  let onRetryDiscard: () -> Void
  let isStopping: Bool
  let contentActionsDisabled: Bool
  let isGeneratingNotes: Bool
  let onRegenerateNotes: () -> Void
  let onExport: () -> Void
  let onOpenExport: () -> Void
  let onCopyMarkdown: () -> Void
  let onRevealAudio: () -> Void
  let onDelete: () -> Void
  let webhookEndpoints: [MeetingWebhookEndpoint]
  let canSendToWebhooks: Bool
  let onSendToWebhook: (UUID?) -> Void
  let webhookRecords: [MeetingWebhookDeliveryRecord]
  let onRetryWebhook: (MeetingWebhookDeliveryRecord) -> Void
  let canResendWebhookParts: (UUID) -> Bool
  let webhookPartTotal: (UUID) -> Int?
  let onResendMissingParts: (UUID) -> Void
  let onResendParts: (UUID, String) -> Void
  @State private var titleDraft = ""
  @FocusState private var titleIsFocused: Bool
  @State private var attendeesDraft = ""
  @FocusState private var attendeesAreFocused: Bool
  @State private var partsPromptEndpoint: MeetingWebhookEndpoint?
  @State private var partsDraft = ""
  @State private var speakerPendingRename: MeetingSpeakerKey?
  @State private var speakerNameDraft = ""
  @State private var contentTab: MeetingContentTab = .notes

  /// A finished meeting with notes shows Notes and Transcript as two tabs; a live meeting, or
  /// one without notes, shows everything in one scroll as before.
  private var showsContentTabs: Bool {
    !isActive && hasNotes
  }

  private var hasNotes: Bool {
    let manual = session.manualNotesMarkdown?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return !manual.isEmpty || !(session.notesMarkdown ?? "").isEmpty
  }

  private var showsNotes: Bool { !showsContentTabs || contentTab == .notes }
  private var showsTranscript: Bool { !showsContentTabs || contentTab == .transcript }

  var body: some View {
    let speakers = session.speakerDirectory
    let blocks = MeetingTranscriptFormatter.blocks(
      tokens: session.transcriptTokens,
      speakers: speakers
    )
    VStack(alignment: .leading, spacing: 0) {
      header(speakers: speakers)
        .padding(DesignTokens.Spacing.large)

      Divider()

      ScrollViewReader { proxy in
        FollowingTranscriptScrollView(
          isLive: isActive,
          trigger: MeetingTranscriptFollowTrigger(
            tokenCount: session.transcriptTokens.count,
            previews: livePreviews
          ),
          sessionID: session.id,
          animated: true
        ) {
          LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            Color.clear
              .frame(height: 0)
              .id(Self.topAnchorID)

            if showsNotes {
              notesContent
            }

            if showsTranscript {
              if !showsContentTabs, hasNotes {
                SectionHeader("Transcript")
                  .padding(.top, DesignTokens.Spacing.xSmall)
              }

              let previewSources = MeetingAudioSource.allCases.filter {
                !(livePreviews[$0] ?? "").isEmpty
              }
              if blocks.isEmpty, previewSources.isEmpty {
                Text(isActive ? "Listening…" : "No transcript was captured.")
                  .foregroundStyle(.secondary)
              } else {
                ForEach(blocks) { block in
                  transcriptBlock(block, speakers: speakers)
                    .id(block.id)
                }
              }
              ForEach(previewSources, id: \.self) { source in
                transcriptPreview(
                  source: source,
                  text: livePreviews[source] ?? "",
                  speakers: speakers
                )
                .id("live-\(source.rawValue)")
              }
            }
          }
          .frame(maxWidth: DesignTokens.Width.settingsContent, alignment: .leading)
          .padding(DesignTokens.Spacing.large)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: session.id, initial: true) { _, _ in
          Task { @MainActor in
            await Task.yield()
            // A live meeting opens at the newest text so following starts on;
            // a past meeting opens at the top.
            if isActive {
              proxy.scrollTo(
                TranscriptFollowState.bottomAnchorID,
                anchor: .bottom
              )
            } else {
              proxy.scrollTo(Self.topAnchorID, anchor: .top)
            }
          }
        }
      }
    }
    .onChange(of: session.id, initial: true) { _, _ in
      titleDraft = session.title
      contentTab = .notes
    }
    .onChange(of: session.title) { _, title in
      if !titleIsFocused {
        titleDraft = title
      }
    }
    .onChange(of: session.id, initial: true) { _, _ in
      attendeesDraft = MeetingAttendees.text(session.attendees)
    }
    .onChange(of: session.attendees) { _, attendees in
      if !attendeesAreFocused {
        attendeesDraft = MeetingAttendees.text(attendees)
      }
    }
    .alert(
      "Resend parts to \(partsPromptEndpoint?.displayName ?? "webhook")",
      isPresented: Binding(
        get: { partsPromptEndpoint != nil },
        set: { if !$0 { partsPromptEndpoint = nil } }
      )
    ) {
      TextField("Parts", text: $partsDraft, prompt: Text("2,3"))
      Button("Resend") {
        if let endpoint = partsPromptEndpoint {
          onResendParts(endpoint.id, partsDraft)
        }
        partsPromptEndpoint = nil
      }
      Button("Cancel", role: .cancel) { partsPromptEndpoint = nil }
    } message: {
      Text(partsPromptMessage)
    }
  }

  private func beginRename(_ speaker: MeetingSpeakerKey, speakers: MeetingSpeakerDirectory) {
    speakerNameDraft = speakers.hasCustomName(speaker) ? speakers.name(for: speaker) : ""
    speakerPendingRename = speakers.canonical(speaker)
  }

  private func speakerMenu<Label: View>(
    _ speaker: MeetingSpeakerKey,
    speakers: MeetingSpeakerDirectory,
    @ViewBuilder label: @escaping () -> Label
  ) -> some View {
    MeetingSpeakerMenu(
      speaker: speaker,
      directory: speakers,
      attendees: session.attendees,
      onRename: { beginRename(speaker, speakers: speakers) },
      onName: { speakerActions.rename(speaker, $0) },
      onMerge: { speakerActions.merge(speaker, $0) },
      onSeparate: { speakerActions.separate(speaker) },
      label: label
    )
    .disabled(contentActionsDisabled)
  }

  @ViewBuilder
  private func speakersRow(speakers: MeetingSpeakerDirectory) -> some View {
    if !speakers.speakers.isEmpty {
      HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
        Image(systemName: "person.wave.2")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        ViewThatFits(in: .horizontal) {
          speakerChips(speakers: speakers)
          ScrollView(.horizontal, showsIndicators: false) {
            speakerChips(speakers: speakers)
          }
        }
        if showsTerminalActions,
           !MeetingSpeakerNameSuggester.candidates(in: speakers).isEmpty {
          if isSuggestingSpeakerNames {
            ProgressView().controlSize(.small)
          } else {
            Button("Suggest Names", action: speakerActions.suggest)
              .buttonStyle(.borderless)
              .controlSize(.small)
              .help("Find names said in the meeting with the summary model")
          }
        }
      }
      .font(.callout)
    }
  }

  private func speakerChips(speakers: MeetingSpeakerDirectory) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      ForEach(speakers.speakers, id: \.rawValue) { speaker in
        speakerMenu(speaker, speakers: speakers) {
          HStack(spacing: 5) {
            Circle()
              .fill(MeetingCompanionStyle.tint(for: speaker, in: speakers))
              .frame(width: 7, height: 7)
            Text(speakers.name(for: speaker))
              .lineLimit(1)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(.quaternary.opacity(0.6), in: Capsule())
          .contentShape(Capsule())
        }
      }
    }
  }

  @ViewBuilder
  private func speakerSuggestions(speakers: MeetingSpeakerDirectory) -> some View {
    ForEach(session.speakerSuggestions) { suggestion in
      if let speaker = suggestion.speakerKey {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xSmall) {
          Image(systemName: "lightbulb")
            .foregroundStyle(.yellow)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text("\(speakers.name(for: speaker)) might be \(suggestion.name)")
              .font(.callout.weight(.medium))
            Text("“\(suggestion.evidence)”")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }
          Spacer()
          Button("Accept") { speakerActions.accept(suggestion) }
            .controlSize(.small)
          Button("Dismiss") { speakerActions.dismiss(suggestion) }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(DesignTokens.Spacing.xSmall)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
      }
    }
  }

  /// Your notes, then the generated summary, as plain body text.
  @ViewBuilder private var notesContent: some View {
    if let manualNotes = session.manualNotesMarkdown,
       !manualNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        SectionHeader("Your notes")
        HermesMarkdownView(text: manualNotes)
      }
    }

    if let notes = session.notesMarkdown, !notes.isEmpty {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        SectionHeader("Summary")
        HermesMarkdownView(text: notes)
      }
    }
  }

  private var contentTabPicker: some View {
    Picker("Show", selection: $contentTab) {
      ForEach(MeetingContentTab.allCases) { tab in
        Text(tab.title).tag(tab)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .fixedSize()
    .accessibilityLabel("Notes or transcript")
  }

  private var partsPromptMessage: String {
    let total = partsPromptEndpoint.flatMap { webhookPartTotal($0.id) }
    let range = total.map { " The last split send had \($0) parts." } ?? ""
    return "Part numbers to send again with the same send ID, for example 3 or 2,3.\(range)"
  }

  private func header(speakers: MeetingSpeakerDirectory) -> some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 12) {
          titleField
            .frame(minWidth: 180)

          Spacer()

          if showsTerminalActions {
            terminalActions
          }
        }

        VStack(alignment: .leading, spacing: 8) {
          titleField
          if showsTerminalActions {
            HStack {
              Spacer()
              terminalActions
            }
          }
        }
      }

      // Wraps like text, so a chip moves to the next line instead of being cut short.
      ChipFlowLayout(spacing: DesignTokens.Spacing.xSmall) {
        PillChip(
          session.startedAt.formatted(date: .abbreviated, time: .shortened),
          systemImage: "calendar"
        )
        PillChip(MeetingDurationText.text(for: session.duration), systemImage: "clock")
        if let app = session.detectedApp {
          PillChip(app, systemImage: "video")
        }
        if session.automaticallyStarted {
          PillChip("Automatic", systemImage: "bolt")
        }
      }

      attendeesField
        .disabled(contentActionsDisabled)

      speakersRow(speakers: speakers)
        .disabled(contentActionsDisabled)

      speakerSuggestions(speakers: speakers)
        .disabled(contentActionsDisabled)

      if let error = session.errorMessage {
        StatusBadge(.warning, error)
          .font(.footnote)
      }

      MeetingWebhookStatusList(records: webhookRecords, onRetry: onRetryWebhook)
        .disabled(contentActionsDisabled)

      if showsContentTabs {
        contentTabPicker
      }
    }
    .alert(
      "Rename \(speakerPendingRename.map { speakers.name(for: $0) } ?? "speaker")",
      isPresented: Binding(
        get: { speakerPendingRename != nil },
        set: { if !$0 { speakerPendingRename = nil } }
      )
    ) {
      TextField("Name", text: $speakerNameDraft)
      Button("Rename") {
        if let speaker = speakerPendingRename {
          speakerActions.rename(speaker, speakerNameDraft)
        }
        speakerPendingRename = nil
      }
      Button("Cancel", role: .cancel) { speakerPendingRename = nil }
    } message: {
      Text("Used in this meeting's transcript, notes, and exports. A name another speaker "
        + "already has merges the two. Leave empty to restore the default.")
    }
  }

  private var titleField: some View {
    TextField("Meeting title", text: $titleDraft)
      .textFieldStyle(.plain)
      .font(.title2.weight(.semibold))
      .disabled(contentActionsDisabled)
      .focused($titleIsFocused)
      .onSubmit(commitTitle)
      .onChange(of: titleIsFocused) { wasFocused, isFocused in
        if wasFocused && !isFocused {
          commitTitle()
        }
      }
  }

  private var attendeesField: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Image(systemName: "person.2")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField(
        "Attendees",
        text: $attendeesDraft,
        prompt: Text("Attendees, comma separated")
      )
      .textFieldStyle(.plain)
      .disabled(contentActionsDisabled)
      .focused($attendeesAreFocused)
      .onSubmit(commitAttendees)
      .onChange(of: attendeesAreFocused) { wasFocused, isFocused in
        if wasFocused && !isFocused {
          commitAttendees()
        }
      }
      .accessibilityLabel("Attendees")
    }
    .font(.callout)
  }

  private func commitAttendees() {
    let parsed = MeetingAttendees.parse(attendeesDraft)
    attendeesDraft = MeetingAttendees.text(parsed)
    guard parsed != session.attendees else { return }
    onAttendeesChange(attendeesDraft)
  }

  private var showsTerminalActions: Bool {
    !isActive && session.status.isTerminal
  }

  /// Full labels when they fit; otherwise icon-only buttons (labels stay for VoiceOver and the
  /// tooltip), never a cut-off label.
  private var terminalActions: some View {
    ViewThatFits(in: .horizontal) {
      terminalActionsRow(iconOnly: false)
      terminalActionsRow(iconOnly: true)
    }
  }

  private var exportTitle: String {
    session.exportedMarkdownPath == nil ? "Export to Obsidian" : "Re-export"
  }

  private func terminalActionsRow(iconOnly: Bool) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      if session.pendingDiscard != nil {
        Button("Retry Discard", systemImage: "trash", action: onRetryDiscard)
          .iconOnlyLabel(iconOnly)
          .disabled(!canRetryDiscard)
          .help("Finish the discard already confirmed")
      } else {
        Button(action: onResume) {
          Label("Resume Recording", systemImage: "record.circle")
        }
        .iconOnlyLabel(iconOnly)
        .disabled(!canResume)
        .help("Continue recording into this meeting and regenerate its summary when done")
      }

      Button(action: onExport) {
        if iconOnly {
          Label(exportTitle, systemImage: "square.and.arrow.up")
            .labelStyle(.iconOnly)
        } else {
          Text(exportTitle)
        }
      }
      .disabled(contentActionsDisabled || isGeneratingNotes)
      .help(exportTitle)

      Menu {
        Button(
          session.notesMarkdown == nil ? "Retry Summary" : "Regenerate Summary",
          systemImage: "arrow.clockwise",
          action: onRegenerateNotes
        )
        .disabled(contentActionsDisabled || isGeneratingNotes)

        Button("Copy as Markdown", systemImage: "doc.on.doc", action: onCopyMarkdown)
          .disabled(contentActionsDisabled || isGeneratingNotes)

        if !webhookEndpoints.isEmpty {
          sendToWebhookMenu
        }

        if let exportedPath = session.exportedMarkdownPath,
           FileManager.default.fileExists(atPath: exportedPath) {
          Button("Open in Obsidian", systemImage: "arrow.up.forward.app", action: onOpenExport)
            .disabled(contentActionsDisabled)
        }

        Button("Show Audio in Finder", systemImage: "waveform", action: onRevealAudio)
          .disabled(contentActionsDisabled)

        Divider()

        Button("Delete Meeting…", systemImage: "trash", role: .destructive, action: onDelete)
          .disabled(isStopping || isGeneratingNotes)
      } label: {
        if isGeneratingNotes {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: "ellipsis.circle")
        }
      }
      .menuIndicator(.hidden)
      .fixedSize()
      .help("More actions")
      .accessibilityLabel("More meeting actions")
    }
  }

  @ViewBuilder private var sendToWebhookMenu: some View {
    if webhookEndpoints.count == 1, let only = webhookEndpoints.first {
      Button(
        "Send to \(only.displayName)",
        systemImage: "paperplane",
        action: { onSendToWebhook(only.id) }
      )
      .disabled(!canSendToWebhooks)
      if only.splitIntoParts {
        resendPartsButtons(for: only, suffix: " to \(only.displayName)")
      }
    } else {
      Menu {
        Button("All Enabled Webhooks") { onSendToWebhook(nil) }
        Divider()
        ForEach(webhookEndpoints) { endpoint in
          Button(endpoint.displayName) { onSendToWebhook(endpoint.id) }
        }
        ForEach(webhookEndpoints.filter(\.splitIntoParts)) { endpoint in
          Section(endpoint.displayName) {
            resendPartsButtons(for: endpoint, suffix: "")
          }
        }
      } label: {
        Label("Send to Webhook", systemImage: "paperplane")
      }
      .disabled(!canSendToWebhooks)
    }
  }

  /// "Resend Missing Parts" and "Resend Parts..." for a split endpoint: they act on the
  /// note's newest split send to it.
  @ViewBuilder
  private func resendPartsButtons(
    for endpoint: MeetingWebhookEndpoint,
    suffix: String
  ) -> some View {
    let enabled = canResendWebhookParts(endpoint.id)
    Button(
      "Resend Missing Parts\(suffix)",
      systemImage: "arrow.clockwise",
      action: { onResendMissingParts(endpoint.id) }
    )
    .disabled(!enabled)
    Button("Resend Parts\(suffix)…", systemImage: "number") {
      partsDraft = ""
      partsPromptEndpoint = endpoint
    }
    .disabled(!enabled)
  }

  private func commitTitle() {
    let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    let committed = trimmed.isEmpty ? "Meeting" : trimmed
    titleDraft = committed
    guard committed != session.title else { return }
    onTitleChange(committed)
  }

  private func transcriptBlock(
    _ block: MeetingTranscriptBlock,
    speakers: MeetingSpeakerDirectory
  ) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        speakerMenu(block.speaker, speakers: speakers) {
          Text(block.displayName)
            .font(.callout.weight(.semibold))
            .foregroundStyle(MeetingCompanionStyle.tint(for: block.speaker, in: speakers))
            .contentShape(Rectangle())
        }
        Text(MeetingTranscriptFormatter.timestamp(block.startTime))
          .font(.footnote.monospacedDigit())
          .foregroundStyle(.tertiary)
      }
      Text(block.text)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func transcriptPreview(
    source: MeetingAudioSource,
    text: String,
    speakers: MeetingSpeakerDirectory
  ) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text("\(source == .microphone ? speakers.name(for: .microphone) : "Call") • Live")
        .font(.callout.weight(.semibold))
        .foregroundStyle(MeetingCompanionStyle.tint(for: source))
      Text(text)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

}

/// What the meeting detail can do to its speakers.
struct MeetingSpeakerActions {
  let rename: (MeetingSpeakerKey, String) -> Void
  let merge: (MeetingSpeakerKey, MeetingSpeakerKey) -> Void
  let separate: (MeetingSpeakerKey) -> Void
  let accept: (MeetingSpeakerSuggestion) -> Void
  let dismiss: (MeetingSpeakerSuggestion) -> Void
  let suggest: () -> Void
}

/// Lays chips out left to right and wraps to the next line when one doesn't fit, like words in
/// a paragraph. A chip wider than the whole line gets the line to itself.
private struct ChipFlowLayout: Layout {
  var spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = rows(for: subviews, width: proposal.width ?? .infinity)
    let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
    return CGSize(width: rows.map(\.width).max() ?? 0, height: height)
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    var y = bounds.minY
    for row in rows(for: subviews, width: bounds.width) {
      var x = bounds.minX
      for index in row.indices {
        let size = subviews[index].sizeThatFits(.unspecified)
        let width = min(size.width, bounds.width)
        subviews[index].place(
          at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
          proposal: ProposedViewSize(width: width, height: size.height)
        )
        x += width + spacing
      }
      y += row.height + spacing
    }
  }

  private struct Row {
    var indices: [Int] = []
    var width: CGFloat = 0
    var height: CGFloat = 0
  }

  private func rows(for subviews: Subviews, width maxWidth: CGFloat) -> [Row] {
    var rows: [Row] = []
    var row = Row()
    for index in subviews.indices {
      let size = subviews[index].sizeThatFits(.unspecified)
      let width = min(size.width, maxWidth)
      if !row.indices.isEmpty && row.width + spacing + width > maxWidth {
        rows.append(row)
        row = Row()
      }
      row.width += (row.indices.isEmpty ? 0 : spacing) + width
      row.height = max(row.height, size.height)
      row.indices.append(index)
    }
    if !row.indices.isEmpty { rows.append(row) }
    return rows
  }
}

extension View {
  /// Shows only the label's icon when `iconOnly` is true; the title stays as the accessibility
  /// label. Pair with `ViewThatFits` so a row of actions drops to icons instead of clipping.
  @ViewBuilder func iconOnlyLabel(_ iconOnly: Bool) -> some View {
    if iconOnly {
      labelStyle(.iconOnly)
    } else {
      self
    }
  }
}
