import AppKit
import Combine
import SwiftUI

private final class MeetingOverlayPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

enum MeetingOverlayLayout {
  static let defaultSize = NSSize(width: 360, height: 480)
  static let minimumSize = NSSize(width: 300, height: 320)
  static let bubbleSize = NSSize(
    width: MeetingRecordingPill.size.width,
    height: MeetingRecordingPill.size.height
  )
  static let edgeInset: CGFloat = 16

  static func bubbleOrigin(in visibleFrame: NSRect, near frame: NSRect) -> NSPoint {
    let x = visibleFrame.maxX - bubbleSize.width - edgeInset
    let proposedY = frame.midY - bubbleSize.height / 2
    let y = min(
      max(visibleFrame.minY + edgeInset, proposedY),
      visibleFrame.maxY - bubbleSize.height - edgeInset
    )
    return NSPoint(x: x.rounded(), y: y.rounded())
  }
}

enum MeetingBubbleInteractionPolicy {
  static let dragThreshold: CGFloat = 4

  static func isDrag(deltaX: CGFloat, deltaY: CGFloat) -> Bool {
    hypot(deltaX, deltaY) >= dragThreshold
  }
}

@MainActor
final class MeetingOverlayWindowController: NSObject, NSWindowDelegate {
  private let coordinator: MeetingCoordinator
  private let askController: MeetingAskController
  /// The companion and the bubble are created when a meeting first needs them, not at launch,
  /// and their SwiftUI content is mounted only while they are on screen.
  private var panel: MeetingOverlayPanel?
  private var bubblePanel: MeetingOverlayPanel?
  /// The companion's tab, kept here so it survives the content being unmounted while the
  /// meeting is minimised to the bubble.
  private var selectedTab: MeetingOverlayTab = .transcript
  /// The SwiftUI hosts while mounted. Tracked here rather than read from `contentView`: a new
  /// panel already has a plain AppKit content view, and an unmounted one gets an empty view.
  private var panelHost: NSView?
  private var bubbleHost: NSView?
  private var autoStartPanel: NSPanel?
  private var autoStartTask: Task<Void, Never>?
  private var autoStartSessionID: UUID?
  private var hasPositionedPanel = false
  private var hasPositionedBubble = false
  private var cancellables: Set<AnyCancellable> = []

  /// Whether the companion and bubble panels exist yet (tests).
  var hasAllocatedPanels: Bool { panel != nil || bubblePanel != nil }
  /// Whether the companion's window currently shows its SwiftUI content (tests).
  var companionContentIsMounted: Bool { panelHost.map { panel?.contentView === $0 } ?? false }
  /// Whether the bubble's window currently shows its SwiftUI content (tests).
  var bubbleContentIsMounted: Bool { bubbleHost.map { bubblePanel?.contentView === $0 } ?? false }
  /// Whether either panel currently hosts SwiftUI content (tests).
  var hasMountedContent: Bool { companionContentIsMounted || bubbleContentIsMounted }

  init(coordinator: MeetingCoordinator) {
    self.coordinator = coordinator
    self.askController = MeetingAskController(coordinator: coordinator)
    super.init()

    Publishers.CombineLatest3(
      coordinator.$activeSessionID,
      coordinator.$meetingOverlayEnabled,
      coordinator.$overlayMinimizedSessionID
    )
      .removeDuplicates { lhs, rhs in
        lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2
      }
      .sink { [weak self] sessionID, enabled, minimizedSessionID in
        guard let self else { return }
        if sessionID == nil || !enabled {
          self.hidePanel()
          self.hideBubble()
        } else if sessionID == minimizedSessionID {
          self.showBubble()
        } else {
          self.hideBubble()
          self.show()
        }
      }
      .store(in: &cancellables)

    coordinator.$activeSessionID
      .removeDuplicates()
      .sink { [weak self] sessionID in
        if let self, let panel = self.panel, let sheet = panel.attachedSheet {
          panel.endSheet(sheet, returnCode: .cancel)
        }
        self?.updateAutoStartToast(sessionID: sessionID)
      }
      .store(in: &cancellables)

    coordinator.$isStopping
      .filter { $0 }
      .sink { [weak self] _ in
        guard let panel = self?.panel, let sheet = panel.attachedSheet else { return }
        panel.endSheet(sheet, returnCode: .cancel)
      }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        guard let self, self.bubblePanel != nil,
              self.coordinator.overlayMinimizedSessionID
                == self.coordinator.activeSessionID else { return }
        if !self.bubbleIsVisibleOnScreen {
          self.positionBubble()
        }
      }
      .store(in: &cancellables)
  }

  private func companionPanel() -> MeetingOverlayPanel {
    if let panel { return panel }
    let panel = MeetingOverlayPanel(
      contentRect: NSRect(origin: .zero, size: MeetingOverlayLayout.defaultSize),
      styleMask: [.borderless, .resizable],
      backing: .buffered,
      defer: false
    )
    panel.title = "Meeting Companion"
    panel.titleVisibility = .hidden
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = true
    panel.isReleasedWhenClosed = false
    panel.isFloatingPanel = true
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.contentMinSize = MeetingOverlayLayout.minimumSize
    panel.animationBehavior = .utilityWindow
    panel.delegate = self
    self.panel = panel
    return panel
  }

  private func meetingBubblePanel() -> MeetingOverlayPanel {
    if let bubblePanel { return bubblePanel }
    let bubblePanel = MeetingOverlayPanel(
      contentRect: NSRect(origin: .zero, size: MeetingOverlayLayout.bubbleSize),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    bubblePanel.title = "Meeting Recording"
    bubblePanel.titleVisibility = .hidden
    bubblePanel.isOpaque = false
    bubblePanel.backgroundColor = .clear
    bubblePanel.hasShadow = true
    bubblePanel.isMovableByWindowBackground = true
    bubblePanel.isReleasedWhenClosed = false
    bubblePanel.isFloatingPanel = true
    bubblePanel.hidesOnDeactivate = false
    bubblePanel.becomesKeyOnlyIfNeeded = true
    bubblePanel.level = .floating
    bubblePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    bubblePanel.contentMinSize = MeetingOverlayLayout.bubbleSize
    bubblePanel.contentMaxSize = MeetingOverlayLayout.bubbleSize
    bubblePanel.animationBehavior = .utilityWindow
    self.bubblePanel = bubblePanel
    return bubblePanel
  }

  /// Creates the companion if needed and mounts its SwiftUI content; shown by `show()`.
  func mountCompanionContent() {
    let panel = companionPanel()
    guard panelHost == nil else { return }
    let host = NSHostingView(
      rootView: MeetingOverlayView(
        coordinator: coordinator,
        askController: askController,
        initialTab: selectedTab,
        onTabChange: { [weak self] in self?.selectedTab = $0 },
        onDiscard: { [weak self] in self?.confirmDiscard() }
      )
    )
    panel.contentView = host
    panelHost = host
  }

  /// Creates the bubble if needed and mounts its SwiftUI content; shown by `showBubble()`.
  func mountBubbleContent() {
    let bubblePanel = meetingBubblePanel()
    guard bubbleHost == nil else { return }
    let host = NSHostingView(rootView: MeetingOverlayBubbleContainerView(coordinator: coordinator))
    bubblePanel.contentView = host
    bubbleHost = host
  }

  /// Hides the companion and unmounts its content, so a hidden companion renders nothing.
  /// A sheet still attached (the discard alert) keeps it mounted until the sheet ends.
  func hidePanel() {
    guard let panel else { return }
    panel.orderOut(nil)
    if panel.attachedSheet == nil { unmountPanelContent() }
  }

  private func unmountPanelContentIfHidden() {
    guard let panel, !panel.isVisible, panel.attachedSheet == nil else { return }
    unmountPanelContent()
  }

  private func unmountPanelContent() {
    guard let panel, panelHost != nil else { return }
    panel.contentView = NSView()
    panelHost = nil
  }

  func hideBubble() {
    guard let bubblePanel, bubbleHost != nil else { return }
    bubblePanel.orderOut(nil)
    bubblePanel.contentView = NSView()
    bubbleHost = nil
  }

  private func show() {
    mountCompanionContent()
    let panel = companionPanel()
    if !hasPositionedPanel {
      positionPanel()
      hasPositionedPanel = true
    }
    panel.orderFrontRegardless()
  }

  private func confirmDiscard() {
    guard panel?.attachedSheet == nil,
          !coordinator.isStopping,
          let sessionID = coordinator.activeSessionID,
          let runID = coordinator.recordingRunID(for: sessionID) else { return }
    coordinator.restoreMeetingOverlayForCurrentSession()
    show()
    let companion = companionPanel()
    let resumed = coordinator.isResumedRecording(sessionID)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = resumed ? "Discard the resumed recording?" : "Discard this meeting recording?"
    let explanation = resumed
      ? "This stops recording and reverts all changes since resuming, including audio, "
        + "transcript, notes, title, attendees and speaker edits. Your earlier saved meeting is kept."
      : "This stops recording and permanently deletes its local audio, transcript and manual notes. "
        + "It will not be processed or saved as a meeting."
    alert.informativeText = explanation + " Live cloud requests already sent cannot be undone."
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
    // Neutral native styling avoids AppKit's red-on-red destructive label.
    let discard = alert.addButton(withTitle: "Discard")
    discard.keyEquivalent = ""
    companion.makeKeyAndOrderFront(nil)
    // Cancel owns Return, so AppKit does not also assign it Escape automatically.
    let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53,
            self?.panel?.attachedSheet === alert.window else { return event }
      self?.panel?.endSheet(alert.window, returnCode: .cancel)
      return nil
    }
    alert.beginSheetModal(for: companion) { [weak self] response in
      if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
      // The companion may have been hidden while the sheet was up (the meeting ended).
      Task { @MainActor [weak self] in self?.unmountPanelContentIfHidden() }
      guard response == .alertSecondButtonReturn, let self else { return }
      Task { await self.coordinator.discardMeeting(sessionID: sessionID, runID: runID) }
    }
  }

  private func positionPanel() {
    guard let panel else { return }
    let pointer = NSEvent.mouseLocation
    let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
    guard let visible = screen?.visibleFrame else { return }
    let origin = NSPoint(
      x: max(visible.minX + 18, visible.maxX - panel.frame.width - 18),
      y: max(visible.minY + 18, visible.maxY - panel.frame.height - 72)
    )
    panel.setFrameOrigin(origin)
  }

  private func showBubble() {
    if !hasPositionedBubble || !bubbleIsVisibleOnScreen {
      positionBubble()
    }
    hidePanel()
    mountBubbleContent()
    meetingBubblePanel().orderFrontRegardless()
  }

  private var bubbleIsVisibleOnScreen: Bool {
    guard let bubblePanel else { return false }
    return NSScreen.screens.contains { screen in
      let intersection = screen.visibleFrame.intersection(bubblePanel.frame)
      return intersection.width >= MeetingOverlayLayout.bubbleSize.width / 2
        && intersection.height >= MeetingOverlayLayout.bubbleSize.height / 2
    }
  }

  private func positionBubble() {
    let bubblePanel = meetingBubblePanel()
    let pointer = NSEvent.mouseLocation
    let screen = panel?.screen
      ?? NSScreen.screens.first(where: { $0.frame.contains(pointer) })
      ?? NSScreen.main
    guard let visibleFrame = screen?.visibleFrame else { return }
    // Before the companion was ever shown, its frame would have been the default one.
    let companionFrame = panel?.frame
      ?? NSRect(origin: .zero, size: MeetingOverlayLayout.defaultSize)
    bubblePanel.setFrameOrigin(
      MeetingOverlayLayout.bubbleOrigin(in: visibleFrame, near: companionFrame)
    )
    hasPositionedBubble = true
  }

  private func updateAutoStartToast(sessionID: UUID?) {
    guard let sessionID,
          let session = coordinator.sessions.first(where: { $0.id == sessionID }),
          session.automaticallyStarted else {
      hideAutoStartToast()
      return
    }
    showAutoStartToast(session: session)
  }

  private func showAutoStartToast(session: MeetingSession) {
    hideAutoStartToast()
    autoStartSessionID = session.id
    let content = MeetingAutoStartToastView(
      appName: session.detectedApp ?? session.title,
      onDiscard: { [weak self] in
        guard let self else { return }
        guard coordinator.activeSessionID == session.id else { return }
        confirmDiscard()
      },
      onKeep: { [weak self] in
        self?.hideAutoStartToast(expectedSessionID: session.id)
      }
    )
    let hosting = NSHostingView(rootView: content)
    hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 64)
    let toast = NSPanel(
      contentRect: hosting.frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    toast.level = .statusBar
    toast.isOpaque = false
    toast.backgroundColor = .clear
    toast.hasShadow = true
    toast.collectionBehavior = [
      .canJoinAllSpaces,
      .fullScreenAuxiliary,
      .stationary,
      .ignoresCycle
    ]
    toast.contentView = hosting
    if let visible = NSScreen.main?.visibleFrame {
      toast.setFrameOrigin(NSPoint(
        x: visible.maxX - hosting.frame.width - 16,
        y: visible.maxY - hosting.frame.height - 12
      ))
    }
    toast.orderFrontRegardless()
    autoStartPanel = toast
    autoStartTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 12_000_000_000)
      guard !Task.isCancelled else { return }
      self?.hideAutoStartToast(expectedSessionID: session.id)
    }
  }

  private func hideAutoStartToast(expectedSessionID: UUID? = nil) {
    if let expectedSessionID, autoStartSessionID != expectedSessionID { return }
    autoStartTask?.cancel()
    autoStartTask = nil
    autoStartPanel?.orderOut(nil)
    autoStartPanel = nil
    autoStartSessionID = nil
  }
}

private struct MeetingOverlayBubbleContainerView: View {
  @ObservedObject var coordinator: MeetingCoordinator

  var body: some View {
    if let session = coordinator.activeSession {
      MeetingOverlayBubbleView(
        coordinator: coordinator,
        telemetry: coordinator.liveTelemetry,
        session: session
      )
    } else {
      Color.clear
    }
  }
}

private struct MeetingOverlayBubbleView: View {
  let coordinator: MeetingCoordinator
  /// The level bar is the only thing here that changes at audio rate.
  @ObservedObject var telemetry: MeetingLiveTelemetry
  let session: MeetingSession

  private var audioLevel: CGFloat {
    CGFloat(telemetry.peakAudioLevel)
  }

  var body: some View {
    ZStack {
      MeetingRecordingPill(startedAt: session.startedAt, level: audioLevel)

      MeetingBubbleInteractionView(
        toolTip: "Restore \(session.title)",
        onRestore: coordinator.restoreMeetingOverlayForCurrentSession
      )
    }
    .frame(
      width: MeetingOverlayLayout.bubbleSize.width,
      height: MeetingOverlayLayout.bubbleSize.height
    )
    .accessibilityLabel("Meeting recording")
    .accessibilityHint("Restore the meeting companion")
  }
}

private struct MeetingBubbleInteractionView: NSViewRepresentable {
  let toolTip: String
  let onRestore: () -> Void

  func makeNSView(context: Context) -> MeetingBubbleInteractionNSView {
    let view = MeetingBubbleInteractionNSView()
    view.onRestore = onRestore
    view.toolTip = toolTip
    view.setAccessibilityElement(true)
    view.setAccessibilityRole(.button)
    view.setAccessibilityLabel("Meeting recording")
    view.setAccessibilityHelp("Click to restore. Drag to reposition.")
    return view
  }

  func updateNSView(_ view: MeetingBubbleInteractionNSView, context: Context) {
    view.onRestore = onRestore
    view.toolTip = toolTip
  }
}

private final class MeetingBubbleInteractionNSView: NSView {
  var onRestore: (() -> Void)?
  private var mouseDownLocation: NSPoint?
  private var windowOriginAtMouseDown: NSPoint?
  private var didDrag = false

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    true
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownLocation = NSEvent.mouseLocation
    windowOriginAtMouseDown = window?.frame.origin
    didDrag = false
  }

  override func mouseDragged(with event: NSEvent) {
    guard let mouseDownLocation, let windowOriginAtMouseDown else { return }
    let currentLocation = NSEvent.mouseLocation
    let deltaX = currentLocation.x - mouseDownLocation.x
    let deltaY = currentLocation.y - mouseDownLocation.y
    if MeetingBubbleInteractionPolicy.isDrag(deltaX: deltaX, deltaY: deltaY) {
      didDrag = true
    }
    guard didDrag else { return }
    window?.setFrameOrigin(NSPoint(
      x: windowOriginAtMouseDown.x + deltaX,
      y: windowOriginAtMouseDown.y + deltaY
    ))
  }

  override func mouseUp(with event: NSEvent) {
    defer {
      mouseDownLocation = nil
      windowOriginAtMouseDown = nil
      didDrag = false
    }
    if !didDrag {
      onRestore?()
    }
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .openHand)
  }

  override func accessibilityPerformPress() -> Bool {
    onRestore?()
    return true
  }
}

/// Makes the header bar drag the borderless companion panel. `isMovableByWindowBackground`
/// alone no longer moves windows whose content is an `NSHostingView` (macOS 27), so the header
/// hands the mouse-down to AppKit's native window drag instead.
private struct MeetingOverlayDragHandle: NSViewRepresentable {
  func makeNSView(context: Context) -> MeetingOverlayDragHandleNSView {
    MeetingOverlayDragHandleNSView()
  }

  func updateNSView(_ view: MeetingOverlayDragHandleNSView, context: Context) {}
}

private final class MeetingOverlayDragHandleNSView: NSView {
  override var mouseDownCanMoveWindow: Bool { true }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    true
  }

  override func mouseDown(with event: NSEvent) {
    window?.performDrag(with: event)
  }
}

private struct MeetingOverlayView: View {
  @ObservedObject var coordinator: MeetingCoordinator
  let askController: MeetingAskController
  let onTabChange: (MeetingOverlayTab) -> Void
  let onDiscard: () -> Void
  @State private var selectedTab: MeetingOverlayTab

  init(
    coordinator: MeetingCoordinator,
    askController: MeetingAskController,
    initialTab: MeetingOverlayTab,
    onTabChange: @escaping (MeetingOverlayTab) -> Void,
    onDiscard: @escaping () -> Void
  ) {
    self.coordinator = coordinator
    self.askController = askController
    self.onTabChange = onTabChange
    self.onDiscard = onDiscard
    _selectedTab = State(initialValue: initialTab)
  }

  var body: some View {
    VStack(spacing: 0) {
      if let session = coordinator.activeSession {
        let runID = coordinator.recordingRunID(for: session.id)
        MeetingCompanionHeader(
          title: session.title,
          startedAt: session.startedAt,
          isStopping: coordinator.isStopping,
          onMinimize: coordinator.minimizeMeetingOverlayForCurrentSession,
          onStop: { Task { await coordinator.stopMeeting(expectedRunID: runID) } },
          onDiscard: onDiscard,
          isDiscarding: coordinator.discardingSessionID == session.id,
          isMicrophoneMuted: coordinator.isMicrophoneMuted,
          onToggleMicrophoneMute: coordinator.toggleMicrophoneMute
        )
        .background(MeetingOverlayDragHandle())

        MeetingOverlayTabPicker(selection: selectedTab) {
          selectedTab = $0
          onTabChange($0)
        }
          .equatable()
          .padding(.horizontal, DesignTokens.Spacing.small)
          .padding(.bottom, DesignTokens.Spacing.xSmall)

        // Outside the tabs and the scroll view, so it stays in sight on every tab.
        if let warning = coordinator.captureWarning {
          MeetingCompanionStatusRow(text: warning)
            .padding(.horizontal, DesignTokens.Spacing.small)
            .padding(.bottom, DesignTokens.Spacing.xSmall)
        }

        Divider()
          .opacity(0.6)

        if selectedTab == .transcript {
          MeetingOverlayTranscriptView(session: session, telemetry: coordinator.liveTelemetry)
        } else if selectedTab == .context {
          context
        } else if selectedTab == .ask {
          MeetingAskTabView(controller: askController)
        } else {
          notes(session)
        }
      } else {
        MeetingCompanionEmptyState(
          systemImage: "person.2.slash",
          title: "No active meeting",
          message: "Start a meeting from the menu bar."
        )
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .meetingPanelSurface()
    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous))
  }

  private var context: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
        if !coordinator.liveObsidianContextEnabled {
          MeetingCompanionEmptyState(
            systemImage: "books.vertical",
            title: "Live context is off",
            message: "Turn it on in Settings → Meetings."
          )
        } else if coordinator.obsidianVaultPath == nil {
          MeetingCompanionEmptyState(
            systemImage: "folder.badge.questionmark",
            title: "No Obsidian vault selected",
            message: "Choose your vault in Settings → Meetings."
          )
        } else if coordinator.contextCards.isEmpty || coordinator.isContextSearching {
          MeetingCompanionStatusRow(
            text: coordinator.contextStatus,
            isBusy: coordinator.isContextSearching
          )
        }

        if let error = coordinator.contextError {
          Label(error, systemImage: "exclamationmark.triangle.fill")
            .font(DesignTokens.Typography.secondary)
            .foregroundStyle(DesignTokens.Palette.warning)
            .fixedSize(horizontal: false, vertical: true)
        }

        ForEach(coordinator.contextCards) { card in
          MeetingContextCardView(
            term: card.term,
            summary: card.summary,
            chips: card.matches.map {
              MeetingContextChip(id: $0.id, title: $0.title, path: $0.path)
            },
            hasTicket: card.externalURL != nil,
            onOpenTicket: {
              if let url = card.externalURL { NSWorkspace.shared.open(url) }
            },
            onOpenChip: { chip in
              MeetingObsidianExporter.open(URL(fileURLWithPath: chip.path))
            }
          )
        }
      }
      .padding(.horizontal, DesignTokens.Spacing.small)
      .padding(.vertical, DesignTokens.Spacing.small)
    }
  }

  private func notes(_ session: MeetingSession) -> some View {
    MeetingManualNotesView(coordinator: coordinator, session: session)
  }
}

/// The companion's live transcript. It alone observes the live previews, so a preview update
/// re-renders this list and nothing else; the finished blocks are regrouped only when the
/// transcript changes.
private struct MeetingOverlayTranscriptView: View {
  let session: MeetingSession
  @ObservedObject var telemetry: MeetingLiveTelemetry
  @State private var transcriptCache = MeetingTranscriptBlockCache()

  var body: some View {
    let previews = telemetry.transcriptPreviews
    let speakers = transcriptCache.speakerDirectory(for: session)
    let blocks = transcriptCache.blocks(
      sessionID: session.id, tokens: session.transcriptTokens, speakers: speakers
    )
    FollowingTranscriptScrollView(
      isLive: true,
      trigger: MeetingTranscriptFollowTrigger(
        tokenCount: session.transcriptTokens.count,
        previews: previews
      ),
      sessionID: session.id
    ) {
      LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
        let previewSources = MeetingAudioSource.allCases.filter {
          !(previews[$0] ?? "").isEmpty
        }
        if blocks.isEmpty, previewSources.isEmpty {
          MeetingCompanionStatusRow(text: "Listening…")
        }
        ForEach(blocks) { block in
          MeetingSpeakerTurnView(
            speaker: block.displayName,
            timestamp: MeetingTranscriptFormatter.timestamp(block.startTime),
            text: block.text,
            tint: MeetingCompanionStyle.tint(for: block.speaker, in: speakers)
          )
          .id(block.id)
        }
        ForEach(previewSources, id: \.self) { source in
          MeetingSpeakerTurnView(
            speaker: source == .microphone ? speakers.name(for: .microphone) : "Call",
            timestamp: "Live",
            text: previews[source] ?? "",
            tint: MeetingCompanionStyle.tint(for: source),
            isLive: true
          )
          .id("live-\(source.rawValue)")
        }
      }
      .padding(.horizontal, DesignTokens.Spacing.small)
      .padding(.vertical, DesignTokens.Spacing.small)
    }
  }
}

private struct MeetingManualNotesView: View {
  @ObservedObject var coordinator: MeetingCoordinator
  let session: MeetingSession
  @State private var draft = ""
  @FocusState private var editorIsFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ZStack(alignment: .topLeading) {
        if draft.isEmpty {
          Text("Jot down decisions, owners, follow-ups…")
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 9)
            .padding(.vertical, 11)
            .allowsHitTesting(false)
        }
        TextEditor(text: $draft)
          .font(.body)
          .focused($editorIsFocused)
          .scrollContentBackground(.hidden)
          .padding(4)
          .disabled(coordinator.isStopping)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(
        DesignTokens.Palette.panelCardFill,
        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
      )
    }
    .padding(.horizontal, DesignTokens.Spacing.small)
    .padding(.vertical, DesignTokens.Spacing.small)
    .onChange(of: session.id, initial: true) { _, _ in
      draft = session.manualNotesMarkdown ?? ""
    }
    .onChange(of: session.manualNotesMarkdown) { _, notes in
      guard !editorIsFocused else { return }
      draft = notes ?? ""
    }
    .onChange(of: draft) { _, notes in
      coordinator.updateManualNotes(notes, for: session.id)
    }
    .onChange(of: editorIsFocused) { wasFocused, isFocused in
      if wasFocused && !isFocused {
        coordinator.commitManualNotes(for: session.id)
      }
    }
    .onDisappear {
      coordinator.commitManualNotes(for: session.id)
    }
  }
}

struct MeetingAutoStartToastView: View {
  let appName: String
  let onDiscard: () -> Void
  let onKeep: () -> Void

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xSmall) {
      Image(systemName: "record.circle.fill")
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(DesignTokens.Palette.recording)
        .font(.title3)
      VStack(alignment: .leading, spacing: 2) {
        Text("Recording meeting")
          .font(DesignTokens.Typography.headline)
        Text(appName)
          .font(DesignTokens.Typography.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer()
      Button("Discard", role: .destructive, action: onDiscard)
        .controlSize(.small)
      Button("Keep", action: onKeep)
        .controlSize(.small)
        .buttonStyle(.primary)
    }
    .padding(.horizontal, DesignTokens.Spacing.small)
    .padding(.vertical, DesignTokens.Spacing.small)
    .meetingPanelSurface()
  }
}
