import SwiftUI

/// One meeting's page (Paper "A · darker · Meeting detail"): a back link to the page it was
/// opened from, the title and its facts, speakers and attendees, then Notes or Transcript in
/// the reading column. Opened from a meeting row on the Timeline.
struct MeetingDetailPage: View {
  @ObservedObject var coordinator: MeetingCoordinator
  let sessionID: UUID
  /// Where Back returns: "Meetings", or the day the meeting sits under on the Timeline.
  let backTitle: String
  var onBack: () -> Void
  @State private var sessionPendingDeletion: MeetingSession?
  /// Why an action on this meeting failed (an export, a delete): the Timeline's status line
  /// is covered while this page is open.
  @State private var actionError: String?
  /// The last transcript load failed: the page offers Retry instead of waiting forever.
  @State private var transcriptLoadFailed = false
  @State private var transcriptLoadAttempt = 0

  /// This Mac's meeting, or a read-only one from another Mac.
  private var session: MeetingSession? {
    coordinator.sessions.first { $0.id == sessionID }
      ?? coordinator.importedSessions.first { $0.id == sessionID }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      backButton
        .padding(.top, 22)
        .padding(.bottom, 10)
        .frame(maxWidth: Layout.column, alignment: .leading)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .frame(maxWidth: .infinity)
      if let session {
        detail(session)
      } else {
        EmptyStateView("This meeting was deleted", systemImage: "person.2")
      }
    }
    .onAppear { coordinator.selectedSessionID = sessionID }
    // After launch meetings hold only their summary; the transcript loads when one is opened
    // (again if it was ever dropped from memory).
    .task(id: TranscriptLoad(
      sessionID: sessionID,
      loaded: session?.isTranscriptLoaded ?? true,
      attempt: transcriptLoadAttempt
    )) {
      transcriptLoadFailed = false
      if session?.isTranscriptLoaded == false {
        transcriptLoadFailed = await coordinator.loadTranscript(for: sessionID) == nil
          && session?.isTranscriptLoaded == false
      }
    }
    .onChange(of: coordinator.lastError) { _, error in
      if let error { actionError = error }
    }
    .alert(
      "Delete meeting?",
      isPresented: Binding(
        get: { sessionPendingDeletion != nil },
        set: { if !$0 { sessionPendingDeletion = nil } }
      ),
      presenting: sessionPendingDeletion
    ) { session in
      Button("Delete", role: .destructive) {
        sessionPendingDeletion = nil
        Task {
          await coordinator.delete(session)
          // A refused or failed delete keeps the meeting: stay and say why.
          if self.session == nil {
            onBack()
          } else {
            actionError = coordinator.lastError ?? "The meeting could not be deleted."
          }
        }
      }
      Button("Cancel", role: .cancel) {
        sessionPendingDeletion = nil
      }
    } message: { session in
      Text("This removes \(session.title), its transcript, and its locally stored audio.")
    }
    .alert(
      "Something went wrong",
      isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    ) {
      Button("OK", role: .cancel) { actionError = nil }
    } message: {
      Text(actionError ?? "")
    }
  }

  private struct TranscriptLoad: Equatable {
    let sessionID: UUID
    let loaded: Bool
    let attempt: Int
  }

  private var backButton: some View {
    Button(action: onBack) {
      HStack(spacing: 5) {
        Image(systemName: "chevron.left")
          .font(.system(size: 11, weight: .semibold))
        Text(backTitle)
          .font(.system(size: 13))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .keyboardShortcut("[", modifiers: .command)
    .help("Back to \(backTitle)")
    .accessibilityLabel("Back to \(backTitle)")
  }

  private func detail(_ session: MeetingSession) -> some View {
    let isImported = coordinator.importedOrigins[session.id] != nil
    let isActive = session.id == coordinator.activeSessionID
    // Only the live meeting follows the coordinator's previews; any other meeting reads an
    // idle source that never changes, so a meeting recording elsewhere never re-renders it.
    return MeetingLivePreviewReader(
      telemetry: isActive ? coordinator.liveTelemetry : MeetingLivePreviewIdleSource.telemetry
    ) { livePreviews in
      meetingDetailView(
        session, isImported: isImported, isActive: isActive, livePreviews: livePreviews
      )
    }
  }

  private func meetingDetailView(
    _ session: MeetingSession,
    isImported: Bool,
    isActive: Bool,
    livePreviews: [MeetingAudioSource: String]
  ) -> MeetingDetailView {
    MeetingDetailView(
      session: session,
      origin: coordinator.importedOrigins[session.id],
      isActive: isActive,
      livePreviews: livePreviews,
      transcriptLoadFailed: transcriptLoadFailed,
      onRetryTranscript: { transcriptLoadAttempt += 1 },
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
  }

  enum Layout {
    /// The reading column, the Timeline's width.
    static let column: CGFloat = TimelinePage.Layout.column
  }
}

/// Hands its content the live transcript previews. It is the only part of the meeting page that
/// observes `MeetingLiveTelemetry`, so preview updates never re-render the coordinator's other
/// observers.
private struct MeetingLivePreviewReader<Content: View>: View {
  @ObservedObject var telemetry: MeetingLiveTelemetry
  @ViewBuilder var content: ([MeetingAudioSource: String]) -> Content

  var body: some View {
    content(telemetry.transcriptPreviews)
  }
}

/// Stands in for a meeting that is not recording: never written to.
@MainActor
private enum MeetingLivePreviewIdleSource {
  static let telemetry = MeetingLiveTelemetry()
}

private struct MeetingDetailView: View {
  private static let topAnchorID = "meeting-detail-top"

  let session: MeetingSession
  /// The Mac an imported meeting came from; nil for this Mac's own.
  let origin: String?
  let isActive: Bool
  let livePreviews: [MeetingAudioSource: String]
  let transcriptLoadFailed: Bool
  let onRetryTranscript: () -> Void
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
  /// Speaker directory and transcript blocks between renders.
  @State private var transcriptCache = MeetingTranscriptBlockCache()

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
    let speakers = transcriptCache.speakerDirectory(for: session)
    // The Notes tab never shows the blocks, so it never groups the tokens.
    let blocks = showsTranscript
      ? transcriptCache.blocks(
        sessionID: session.id, tokens: session.transcriptTokens, speakers: speakers
      )
      : []
    VStack(alignment: .leading, spacing: 0) {
      header(speakers: speakers)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
          Rectangle().fill(DesignTokens.Palette.separator).frame(height: 0.5)
        }
        .frame(maxWidth: MeetingDetailPage.Layout.column, alignment: .leading)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .frame(maxWidth: .infinity)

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
                if !isActive, !session.isTranscriptLoaded, transcriptLoadFailed {
                  HStack(spacing: DesignTokens.Spacing.small) {
                    Text("The transcript could not be loaded.")
                      .foregroundStyle(.secondary)
                    Button("Retry", action: onRetryTranscript)
                  }
                } else {
                  Text(isActive ? "Listening…"
                    : session.isTranscriptLoaded ? "No transcript was captured."
                    : "Loading transcript…")
                    .foregroundStyle(.secondary)
                }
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
          .font(.system(size: 15))
          .lineSpacing(4)
          .frame(maxWidth: MeetingDetailPage.Layout.column, alignment: .leading)
          .padding(.horizontal, DesignTokens.Spacing.large)
          .padding(.top, 10)
          .padding(.bottom, DesignTokens.Spacing.xLarge)
          .frame(maxWidth: .infinity)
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

  /// Speakers as chips, the attendees after "with", Suggest Names, and Notes or Transcript on
  /// the right.
  private func speakersRow(speakers: MeetingSpeakerDirectory) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      if !speakers.speakers.isEmpty {
        ViewThatFits(in: .horizontal) {
          speakerChips(speakers: speakers)
          ScrollView(.horizontal, showsIndicators: false) {
            speakerChips(speakers: speakers)
          }
        }
        .layoutPriority(1)
        .disabled(contentActionsDisabled)
      }
      attendeesField
        .disabled(contentActionsDisabled)
      if showsTerminalActions,
         !MeetingSpeakerNameSuggester.candidates(in: speakers).isEmpty {
        if isSuggestingSpeakerNames {
          ProgressView().controlSize(.small)
        } else {
          Button("Suggest Names", action: speakerActions.suggest)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(contentActionsDisabled)
            .help("Find names said in the meeting with the summary model")
        }
      }
      if showsContentTabs {
        contentTabPicker
      }
    }
    .font(.system(size: 12))
  }

  private func speakerChips(speakers: MeetingSpeakerDirectory) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      ForEach(speakers.speakers, id: \.rawValue) { speaker in
        speakerMenu(speaker, speakers: speakers) {
          HStack(spacing: 5) {
            Circle()
              .fill(MeetingCompanionStyle.tint(for: speaker, in: speakers))
              .frame(width: 6, height: 6)
            Text(speakers.name(for: speaker))
              .lineLimit(1)
          }
          .padding(.horizontal, 9)
          .frame(height: 22)
          .background(DesignTokens.Palette.cardFill, in: Capsule())
          .overlay(Capsule().strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5))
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

  /// Your notes, then the generated summary, as plain body text. The summary is titled only
  /// when your notes sit above it.
  @ViewBuilder private var notesContent: some View {
    let manualNotes = session.manualNotesMarkdown?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !manualNotes.isEmpty {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        SectionHeader("Your notes")
        MeetingNotesText(markdown: manualNotes)
      }
    }

    if let notes = session.notesMarkdown, !notes.isEmpty {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        if !manualNotes.isEmpty {
          SectionHeader("Summary")
        }
        MeetingNotesText(markdown: notes)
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
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 6) {
          titleField
          Text(factsLine)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(minWidth: 180, alignment: .leading)
        Spacer(minLength: 0)
        if showsTerminalActions {
          terminalActions
            .padding(.top, 4)
        }
      }

      speakersRow(speakers: speakers)
        .padding(.top, 18)

      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        speakerSuggestions(speakers: speakers)
          .disabled(contentActionsDisabled)

        if let error = session.errorMessage {
          StatusBadge(.warning, error)
            .font(.footnote)
        }

        MeetingWebhookStatusList(records: webhookRecords, onRetry: onRetryWebhook)
          .disabled(contentActionsDisabled)
      }
      .padding(.top, DesignTokens.Spacing.xSmall)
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

  /// "Tuesday 8 December, 10:00 am · 42m · Zoom · Automatic", then the Mac it came from.
  private var factsLine: String {
    let day = session.startedAt.formatted(.dateTime.weekday(.wide).day().month(.wide))
    let time = session.startedAt.formatted(date: .omitted, time: .shortened)
    var parts = ["\(day), \(time)", MeetingDurationText.text(for: session.duration)]
    if let app = session.detectedApp, !app.isEmpty { parts.append(app) }
    if session.automaticallyStarted { parts.append("Automatic") }
    if let origin { parts.append(origin) }
    return parts.joined(separator: " · ")
  }

  private var titleField: some View {
    TextField("Meeting title", text: $titleDraft)
      .textFieldStyle(.plain)
      .font(.system(size: 28, weight: .bold))
      .tracking(-0.56)
      .disabled(contentActionsDisabled)
      .focused($titleIsFocused)
      .onSubmit(commitTitle)
      .onChange(of: titleIsFocused) { wasFocused, isFocused in
        if wasFocused && !isFocused {
          commitTitle()
        }
      }
  }

  /// "with Alex, Priya, Sam": the attendees, edited in place.
  private var attendeesField: some View {
    HStack(spacing: DesignTokens.Spacing.xxSmall) {
      Text("with")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField(
        "Attendees",
        text: $attendeesDraft,
        prompt: Text("add attendees")
      )
      .textFieldStyle(.plain)
      .foregroundStyle(.secondary)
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

  private var exportTitle: String {
    session.exportedMarkdownPath == nil ? "Export to Obsidian" : "Re-export"
  }

  /// Export to Obsidian, filled, and everything else in a menu.
  private var terminalActions: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Button(exportTitle, action: onExport)
        .buttonStyle(.primary)
        .controlSize(.small)
        .disabled(contentActionsDisabled || isGeneratingNotes)
        .help(exportTitle)

      Menu {
        if session.pendingDiscard != nil {
          Button("Retry Discard", systemImage: "trash", action: onRetryDiscard)
            .disabled(!canRetryDiscard)
            .help("Finish the discard already confirmed")
        } else {
          Button("Resume Recording", systemImage: "record.circle", action: onResume)
            .disabled(!canResume)
            .help("Continue recording into this meeting and regenerate its summary when done")
        }

        Divider()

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

        Button("Delete Meeting\u{2026}", systemImage: "trash", role: .destructive, action: onDelete)
          .disabled(isStopping || isGeneratingNotes)
      } label: {
        if isGeneratingNotes {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: "ellipsis.circle")
            .font(.system(size: 15))
            .foregroundStyle(DesignTokens.Palette.sidebarSymbol)
        }
      }
      .menuStyle(.borderlessButton)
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

/// Meeting notes as Paper draws them: headings in small capitals, then bullets and paragraphs
/// at reading size with inline Markdown. Notes with a table or fenced code use the full
/// Markdown view, which keeps code verbatim.
struct MeetingNotesText: View {
  let markdown: String

  enum Block: Equatable {
    case heading(String)
    case bullet(String, level: Int)
    case paragraph(String)
  }

  static func needsFullMarkdown(_ markdown: String) -> Bool {
    markdown.contains("```") || HermesMarkdownContent.containsTable(markdown)
  }

  var body: some View {
    if Self.needsFullMarkdown(markdown) {
      HermesMarkdownView(text: markdown)
    } else {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(Self.blocks(markdown).enumerated()), id: \.offset) { index, block in
          switch block {
          case .heading(let text):
            Text(text.uppercased())
              .font(.system(size: 11, weight: .semibold))
              .tracking(0.5)
              .foregroundStyle(.secondary)
              .padding(.top, index == 0 ? 0 : 12)
              .accessibilityAddTraits(.isHeader)
          case .bullet(let text, let level):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              Text("\u{2022}")
              inline(text)
            }
            .padding(.leading, CGFloat(level) * 16)
          case .paragraph(let text):
            inline(text)
          }
        }
      }
      .font(.system(size: 15))
      .lineSpacing(4)
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func inline(_ text: String) -> some View {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    return Text((try? AttributedString(markdown: text, options: options)) ?? AttributedString(text))
      .fixedSize(horizontal: false, vertical: true)
  }

  /// One block per non-empty line: `#` headings, `-`, `*` or `•` bullets (two spaces of
  /// indent per level), and everything else as a paragraph.
  static func blocks(_ markdown: String) -> [Block] {
    markdown.split(whereSeparator: \.isNewline).compactMap { rawLine in
      let line = String(rawLine)
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { return nil }
      // A heading is one to six hashes and a space; "#follow-up" stays text.
      let hashes = trimmed.prefix { $0 == "#" }.count
      if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
        return .heading(String(trimmed.dropFirst(hashes)).trimmingCharacters(in: .whitespaces))
      }
      for marker in ["- ", "* ", "\u{2022} "] where trimmed.hasPrefix(marker) {
        let indent = line.prefix { $0 == " " }.count
        return .bullet(String(trimmed.dropFirst(marker.count)), level: indent / 2)
      }
      return .paragraph(trimmed)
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
