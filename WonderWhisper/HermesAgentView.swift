import SwiftUI

private enum HermesSessionListScope: String, CaseIterable, Identifiable {
  case active = "Active"
  case archive = "Archive"

  var id: String { rawValue }
}

enum HermesChatScrollBehavior {
  static let bottomAnchorID = "hermes-chat-bottom"
}

struct HermesAgentView: View {
  @ObservedObject var vm: DictationViewModel
  @State private var sessionListScope: HermesSessionListScope = .active
  @State private var showClearActiveConfirmation: Bool = false
  @State private var pendingDeleteSession: HermesChatSession?
  @State private var textReplyDrafts: [UUID: String] = [:]

  private let chatBottomID = HermesChatScrollBehavior.bottomAnchorID
  private let messageSideInset: CGFloat = DesignTokens.Spacing.xLarge

  var body: some View {
    chatSection
      .toolbar {
        ToolbarItemGroup(placement: .primaryAction) {
          if vm.hermesIsSending {
            ProgressView().controlSize(.small)
          }
          Button {
            sessionListScope = .active
            vm.startNewHermesSessionRecording()
          } label: {
            Label("New Session", systemImage: "plus")
              .labelStyle(.titleAndIcon)
          }
          .disabled(!vm.hermesAgentEnabled)
          .help(vm.hermesAgentEnabled
            ? "Record a new Hermes session"
            : "Turn on Hermes in Settings → Integrations")

          if !vm.activeHermesSessions.isEmpty {
            Button {
              showClearActiveConfirmation = true
            } label: {
              Label("Archive Active", systemImage: "archivebox")
            }
            .help("Archive all active Hermes sessions")
          }

          Button {
            SettingsRouter.shared.show(.integrations, integration: .hermes)
          } label: {
            Label("Hermes Settings", systemImage: "gearshape")
          }
          .help("Hermes settings")
        }
      }
    .onChange(of: sessionListScope) { _, _ in
      selectFirstDisplayedSession()
    }
    .confirmationDialog(
      "Archive all active Hermes sessions?",
      isPresented: $showClearActiveConfirmation,
      titleVisibility: .visible
    ) {
      Button("Archive Active Sessions", role: .destructive) {
        vm.archiveActiveHermesSessions()
        sessionListScope = .archive
        selectFirstDisplayedSession()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This removes active sessions from the main list and keeps them available in Archive.")
    }
    .alert(
      "Delete Hermes session?",
      isPresented: Binding(
        get: { pendingDeleteSession != nil },
        set: { if !$0 { pendingDeleteSession = nil } }
      )
    ) {
      Button("Delete Locally", role: .destructive) {
        if let sessionID = pendingDeleteSession?.id {
          vm.deleteHermesSession(sessionID)
          selectFirstDisplayedSession()
        }
        pendingDeleteSession = nil
      }
      Button("Cancel", role: .cancel) {
        pendingDeleteSession = nil
      }
    } message: {
      Text("This permanently removes the local WonderWhisper record for this session. It does not delete remote Hermes VPS context.")
    }
  }

  private var chatSection: some View {
    Group {
      if vm.hermesSessions.isEmpty {
        emptyChatView
      } else {
        HSplitView {
          sessionListView
            .frame(minWidth: 200, idealWidth: 260, maxWidth: 320)
            .frame(maxHeight: .infinity)

          selectedSessionView
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(DesignTokens.Spacing.large)
            .layoutPriority(1)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var emptyChatView: some View {
    EmptyStateView(
      "No Hermes sessions yet",
      systemImage: "bubble.left.and.bubble.right",
      message: vm.hermesAgentEnabled
        ? "Use the Hermes shortcut or New Session to start talking."
        : "Turn on Hermes in Settings to start a session.",
      actionTitle: vm.hermesAgentEnabled ? nil : "Open Hermes Settings"
    ) {
      SettingsRouter.shared.show(.integrations, integration: .hermes)
    }
  }

  private var sessionListView: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
      Picker("Sessions", selection: $sessionListScope) {
        ForEach(HermesSessionListScope.allCases) { scope in
          Text(scope.rawValue).tag(scope)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .accessibilityLabel("Session list")
      .padding([.horizontal, .top], DesignTokens.Spacing.small)

      if displayedSessions.isEmpty {
        emptySessionListView
      } else {
        List(selection: Binding(
          get: { vm.selectedHermesSessionID },
          set: { vm.selectHermesSession($0) }
        )) {
          ForEach(displayedSessions) { session in
            sessionRow(session)
              .tag(session.id)
              .neutralRowBackground(isSelected: session.id == vm.selectedHermesSessionID)
          }
        }
        .listStyle(.inset)
        .neutralListSelection()
      }
    }
    .frame(maxHeight: .infinity, alignment: .topLeading)
  }

  private var displayedSessions: [HermesChatSession] {
    switch sessionListScope {
    case .active:
      return vm.activeHermesSessions
    case .archive:
      return vm.archivedHermesSessions
    }
  }

  private var emptySessionListView: some View {
    EmptyStateView(
      sessionListScope == .active ? "No active sessions" : "No archived sessions",
      systemImage: sessionListScope == .active ? "bubble.left" : "archivebox",
      message: sessionListScope == .active
        ? "Archived sessions are available in Archive."
        : "Archived sessions will appear here."
    )
  }

  private var selectedSessionView: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let session = vm.selectedHermesSession {
        selectedSessionHeader(session)

        chatTranscript(for: session)
          .layoutPriority(1)

        textReplyComposer(for: session)

        // A disabled field needs its reason in view, whatever is typed in it.
        if !vm.canUseHermesTextReply(for: session) {
          Text(Self.replyUnavailable)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
            .layoutPriority(1)
        }
      } else {
        EmptyStateView("No session selected", systemImage: "bubble.left.and.bubble.right")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  /// The title, then the time and last message on one muted line; the symbol carries status.
  private func sessionRow(_ session: HermesChatSession) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Image(systemName: statusIcon(for: session.status))
        .foregroundStyle(statusColor(for: session.status))
        .frame(width: 16)
        .accessibilityLabel(statusTitle(for: session.status))
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall / 2) {
        Text(session.title)
          .lineLimit(1)
        Text(Self.relativeFormatter.localizedString(for: session.updatedAt, relativeTo: Date())
          + " · " + session.lastMessagePreview.replacingOccurrences(of: "\n", with: " "))
          .font(DesignTokens.Typography.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
    .padding(.vertical, DesignTokens.Spacing.xxSmall / 2)
    .accessibilityElement(children: .combine)
  }

  private func selectedSessionHeader(_ session: HermesChatSession) -> some View {
    HStack(alignment: .center, spacing: DesignTokens.Spacing.small) {
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxSmall) {
        Text(session.title)
          .font(DesignTokens.Typography.pageTitle)
          .lineLimit(1)
        StatusBadge(statusBadgeKind(for: session.status), statusTitle(for: session.status))
      }
      .layoutPriority(1)

      Spacer(minLength: DesignTokens.Spacing.xSmall)

      if vm.isHermesSessionActivelyWaiting(session) {
        ProgressView()
          .controlSize(.small)
      }

      // Full labels when they fit; icons (titles kept for VoiceOver) when the pane is narrow.
      ViewThatFits(in: .horizontal) {
        sessionActions(session, iconOnly: false)
        sessionActions(session, iconOnly: true)
      }
    }
  }

  private func sessionActions(_ session: HermesChatSession, iconOnly: Bool) -> some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      if session.isArchived {
        Button(action: { vm.restoreHermesSession(session.id); sessionListScope = .active }) {
          Label("Restore", systemImage: "arrow.uturn.backward.circle")
        }
        .iconOnlyLabel(iconOnly)
      } else {
        if vm.canInterruptHermesSession(session) {
          Button(action: { vm.interruptHermesSession(session.id) }) {
            Label("Interrupt", systemImage: "stop.circle")
          }
          .iconOnlyLabel(iconOnly)
        }

        Button(action: { vm.startHermesReply(to: session.id) }) {
          Label(
            vm.isHermesRecordingReply(to: session.id) ? "Send" : "Voice",
            systemImage: vm.isHermesRecordingReply(to: session.id) ? "paperplane.fill" : "mic.fill"
          )
        }
        .iconOnlyLabel(iconOnly)
        .disabled(!vm.hermesAgentEnabled || !vm.canUseHermesReplyButton(for: session))
      }

      Menu {
        Button("Show in Window", systemImage: "macwindow") {
          vm.showHermesResponseWindow(for: session.id)
        }
        .disabled(session.latestAssistantMessage == nil)

        if !session.isArchived {
          Button("Archive", systemImage: "archivebox") {
            vm.archiveHermesSession(session.id)
          }
        }

        Divider()

        Button("Delete…", systemImage: "trash", role: .destructive) {
          pendingDeleteSession = session
        }
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("More actions")
      .accessibilityLabel("More session actions")
    }
    .fixedSize()
  }

  private func chatTranscript(for session: HermesChatSession) -> some View {
    Group {
      if session.messages.isEmpty {
        EmptyStateView("No messages yet", systemImage: "bubble.left")
      } else {
        chatMessagesView(
          messages: session.messages,
          isWaiting: vm.isHermesSessionActivelyWaiting(session)
        )
      }
    }
  }

  private func textReplyComposer(for session: HermesChatSession) -> some View {
    let draft = textReplyDraftBinding(for: session.id)
    let canReply = vm.canUseHermesTextReply(for: session)
    let canSend = canReply
      && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    return HStack(alignment: .bottom, spacing: DesignTokens.Spacing.xSmall) {
      ZStack(alignment: .topLeading) {
        TextEditor(text: draft)
          .font(DesignTokens.Typography.body)
          .scrollContentBackground(.hidden)
          .frame(minHeight: 46, idealHeight: 64, maxHeight: 110)
          .disabled(!canReply)
          .accessibilityLabel("Reply to Hermes")
          .accessibilityValue(draft.wrappedValue)
          .accessibilityHint(canReply ? "Press Command-Return to send." : Self.replyUnavailable)

        if canReply, draft.wrappedValue.isEmpty {
          // Visual only: the label and hint say the same to VoiceOver.
          Text("Reply to Hermes. Press Command-Return to send.")
            .foregroundStyle(.tertiary)
            .padding(.leading, 5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
      .cardSurface(padding: DesignTokens.Spacing.xSmall)

      Button {
        sendTextReply(for: session)
      } label: {
        Label("Send", systemImage: "paperplane.fill")
      }
      .keyboardShortcut(.return, modifiers: [.command])
      .disabled(!canSend)
      .help("Send (⌘↩)")
    }
  }

  private func chatMessagesView(messages: [HermesChatMessage], isWaiting: Bool) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(messages) { message in
            chatMessageRow(message)
              .id(message.id)
          }

          if isWaiting {
            waitingRow
          }

          Color.clear
            .frame(height: 1)
            .id(chatBottomID)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .defaultScrollAnchor(.bottom)
      .onAppear {
        if !messages.isEmpty {
          scrollChatToBottom(proxy, animated: false)
        }
      }
      .onChange(of: vm.hermesChatMessages.count) { _, _ in
        scrollChatToBottom(proxy)
      }
      .onChange(of: vm.selectedHermesSessionID) { _, _ in
        scrollChatToBottom(proxy)
      }
      .onChange(of: isWaiting) { _, _ in
        scrollChatToBottom(proxy)
      }
    }
  }

  private func chatMessageRow(_ message: HermesChatMessage) -> some View {
    let isUser = message.role == .user

    return HStack(alignment: .top, spacing: 10) {
      if isUser {
        Color.clear
          .frame(width: messageSideInset)
      } else {
        chatAvatar(for: message.role)
      }

      VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
        HStack(spacing: DesignTokens.Spacing.xxSmall) {
          Text(roleTitle(for: message.role))
            .font(DesignTokens.Typography.caption.weight(.semibold))
          Text(Self.timeFormatter.string(from: message.createdAt))
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.secondary)
          copyMenu(for: message.text)
        }

        chatBubble(message)

        if !message.contextLabels.isEmpty {
          contextLabelsView(message)
        }
      }
      .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)

      if isUser {
        chatAvatar(for: message.role)
      } else {
        Color.clear
          .frame(width: messageSideInset)
      }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
  }

  private func chatAvatar(for role: HermesChatMessage.Role) -> some View {
    let systemName: String
    let color: Color
    switch role {
    case .user:
      systemName = "person.fill"
      color = .primary
    case .assistant:
      systemName = "sparkles"
      color = .secondary
    case .error:
      systemName = "exclamationmark.triangle.fill"
      color = DesignTokens.Palette.error
    }

    return Image(systemName: systemName)
      .font(DesignTokens.Typography.secondary.weight(.semibold))
      .foregroundStyle(color)
      .frame(width: 28, height: 28)
      .background(DesignTokens.Palette.cardFill, in: Circle())
      .accessibilityHidden(true)
  }

  private func chatBubble(_ message: HermesChatMessage) -> some View {
    Group {
      switch message.role {
      case .assistant:
        HermesMarkdownView(text: message.text)
      case .user, .error:
        Text(message.text)
          .font(DesignTokens.Typography.body)
          .lineSpacing(3)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(DesignTokens.Spacing.small)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      chatBubbleColor(for: message.role),
      in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        .strokeBorder(DesignTokens.Palette.separator, lineWidth: 0.5)
    )
    .contextMenu { copyButtons(for: message.text) }
  }

  /// One click copies the formatted message; the arrow beside it also offers Copy Raw.
  private func copyMenu(for text: String) -> some View {
    Menu {
      copyButtons(for: text)
    } label: {
      Image(systemName: "doc.on.doc")
    } primaryAction: {
      HermesResponseClipboard.copyFormatted(text)
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .controlSize(.small)
    .foregroundStyle(.secondary)
    .help("Copy formatted message")
    .accessibilityLabel("Copy formatted message")
  }

  @ViewBuilder
  private func copyButtons(for text: String) -> some View {
    Button("Copy Raw", systemImage: "doc.on.doc") {
      HermesResponseClipboard.copyRaw(text)
    }
    .help("Copy Markdown text")

    Button("Copy Formatted", systemImage: "doc.richtext") {
      HermesResponseClipboard.copyFormatted(text)
    }
    .help("Copy formatted rich text")
  }

  private func contextLabelsView(_ message: HermesChatMessage) -> some View {
    HermesContextLabelsView(
      labels: message.contextLabels,
      clipboardText: message.clipboardText
    )
  }

  private var waitingRow: some View {
    HStack(alignment: .top, spacing: 10) {
      chatAvatar(for: .assistant)
      HStack(spacing: DesignTokens.Spacing.xSmall) {
        ProgressView()
          .controlSize(.small)
        Text("Waiting for Hermes…")
          .foregroundStyle(.secondary)
      }
      .fixedSize()
      .cardSurface(padding: DesignTokens.Spacing.small)
      Spacer(minLength: DesignTokens.Spacing.xLarge)
    }
  }

  private func textReplyDraftBinding(for sessionID: UUID) -> Binding<String> {
    Binding(
      get: { textReplyDrafts[sessionID] ?? "" },
      set: { textReplyDrafts[sessionID] = $0 }
    )
  }

  private func sendTextReply(for session: HermesChatSession) {
    let text = textReplyDrafts[session.id] ?? ""
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    // Clear only once the reply is accepted. Both of `sendHermesTextReply`'s guards return
    // synchronously, so clearing first destroyed what Dane typed against a rejection the app
    // already knew about — no network, no race. The guards' `settingsNotice` is still what tells
    // him why; this only stops the text going with it.
    guard vm.sendHermesTextReply(trimmed, to: session.id) else { return }
    textReplyDrafts[session.id] = ""
  }

  private func roleTitle(for role: HermesChatMessage.Role) -> String {
    switch role {
    case .user: return "You"
    case .assistant: return "Hermes"
    case .error: return "Error"
    }
  }

  /// Neutral cards; your messages are the selection tone and errors a light red.
  private func chatBubbleColor(for role: HermesChatMessage.Role) -> Color {
    switch role {
    case .user:
      return DesignTokens.Palette.selection
    case .assistant:
      return DesignTokens.Palette.cardFill
    case .error:
      return DesignTokens.Palette.error.opacity(0.10)
    }
  }

  private func statusBadgeKind(for status: HermesChatSession.Status) -> StatusBadge.Kind {
    switch status {
    case .responded: return .ok
    case .waiting: return .info
    case .error: return .error
    case .interrupted: return .warning
    case .open, .archived, .closed: return .neutral
    }
  }

  private func statusTitle(for status: HermesChatSession.Status) -> String {
    switch status {
    case .open: return "Open"
    case .waiting: return "Waiting"
    case .responded: return "Responded"
    case .error: return "Error"
    case .interrupted: return "Interrupted"
    case .archived, .closed: return "Archived"
    }
  }

  private func statusIcon(for status: HermesChatSession.Status) -> String {
    switch status {
    case .open: return "bubble.left"
    case .waiting: return "hourglass"
    case .responded: return "checkmark.circle.fill"
    case .error: return "exclamationmark.triangle.fill"
    case .interrupted: return "exclamationmark.circle.fill"
    case .archived, .closed: return "archivebox.fill"
    }
  }

  private func statusColor(for status: HermesChatSession.Status) -> Color {
    switch status {
    case .open: return .secondary
    case .waiting: return .orange
    case .responded: return .green
    case .error: return .red
    case .interrupted: return .orange
    case .archived, .closed: return .secondary
    }
  }

  private func selectFirstDisplayedSession() {
    let selectedID = vm.selectedHermesSessionID
    if let selectedID,
       displayedSessions.contains(where: { $0.id == selectedID }) {
      return
    }
    vm.selectHermesSession(displayedSessions.first?.id)
  }

  private func scrollChatToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
    let scroll = {
      if animated {
        withAnimation(.easeOut(duration: 0.18)) {
          proxy.scrollTo(chatBottomID, anchor: .bottom)
        }
      } else {
        proxy.scrollTo(chatBottomID, anchor: .bottom)
      }
    }

    DispatchQueue.main.async {
      scroll()
      DispatchQueue.main.async {
        scroll()
      }
    }
  }

  private static let replyUnavailable =
    "Text replies are unavailable while this session is archived, waiting, or recording."

  private static let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    return formatter
  }()

  private static let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter
  }()
}

private struct HermesContextLabelsView: View {
  let labels: [String]
  let clipboardText: String?

  @State private var isClipboardPreviewPresented = false

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xxSmall) {
      ForEach(labels, id: \.self) { label in
        if isClipboardLabel(label), let clipboardText {
          PillChip(label, systemImage: "eye") {
            isClipboardPreviewPresented.toggle()
          }
          .help("Preview copied text sent with this message")
          .popover(isPresented: $isClipboardPreviewPresented, arrowEdge: .bottom) {
            clipboardPreview(clipboardText)
          }
        } else if isClipboardLabel(label) {
          PillChip(label)
            .help("Clipboard preview is unavailable for older messages")
        } else {
          PillChip(label)
        }
      }
    }
  }

  private func clipboardPreview(_ text: String) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Label("Clipboard text", systemImage: "doc.on.clipboard")
          .font(.headline)
        Spacer()
        Button {
          HermesResponseClipboard.copyRaw(text)
        } label: {
          Label("Copy", systemImage: "doc.on.doc")
        }
        .buttonStyle(.borderless)
      }

      ScrollView {
        Text(text)
          .font(.callout)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 240)
    }
    .padding(14)
    .frame(width: 430)
  }

  private func isClipboardLabel(_ label: String) -> Bool {
    label.localizedCaseInsensitiveCompare("Clipboard") == .orderedSame
  }
}

#Preview {
  HermesAgentView(vm: DictationViewModel())
}
