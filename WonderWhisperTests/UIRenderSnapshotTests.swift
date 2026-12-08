import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Renders the main screens offscreen to PNG for visual review, once per appearance. Opt-in: runs
/// only when `WW_RENDER_DIR` is set, e.g.
/// `TEST_RUNNER_WW_RENDER_DIR=/path xcodebuild test -only-testing:WonderWhisperTests/UIRenderSnapshotTests`.
/// `WW_RENDER_APPEARANCES` picks the appearances (`dark`, `light` or `dark,light`, the default);
/// each image name ends in `-dark` or `-light`.
@MainActor
struct UIRenderSnapshotTests {
  private static let outputDirectory = ProcessInfo.processInfo.environment["WW_RENDER_DIR"]
  private static let appearances: [ColorScheme] = {
    let raw = ProcessInfo.processInfo.environment["WW_RENDER_APPEARANCES"] ?? "dark,light"
    let schemes = raw.split(separator: ",").compactMap { name -> ColorScheme? in
      switch name.trimmingCharacters(in: .whitespaces) {
      case "dark": return .dark
      case "light": return .light
      default: return nil
      }
    }
    return schemes.isEmpty ? [.dark, .light] : schemes
  }()

  @Test(.enabled(if: outputDirectory != nil))
  func renderScreens() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )
    let vm = try await liveViewModel()

    // Taller than the real window so each pane renders top to bottom in one image.
    let settingsSize = CGSize(
      width: DesignTokens.Width.settingsWindow - DesignTokens.Width.settingsSidebar,
      height: 1500
    )
    let router = SettingsRouter.shared
    let panes: [(String, AnyView)] = [
      ("settings-1-general", AnyView(GeneralSettingsPane(vm: vm))),
      ("settings-2-transcription", AnyView(TranscriptionSettingsPane(vm: vm))),
      ("settings-3-models", AnyView(ModelsSettingsPane(vm: vm))),
      ("settings-4-audio", AnyView(AudioSettingsPane(vm: vm))),
      ("settings-5-meetings", AnyView(MeetingSettingsPane(
        coordinator: vm.meetingCoordinator,
        favoriteModels: vm.favoriteOpenRouterModels
      ))),
      ("settings-6-shortcuts", AnyView(ShortcutsSettingsPane(vm: vm))),
      ("settings-8-permissions", AnyView(PermissionsView()))
    ]
    // The whole Settings window, chrome and sidebar included, at its real size.
    let tabs = SettingsTab.allCases
    let originalTab = router.selectedTab
    for tab in tabs {
      router.selectedTab = tab
      try await render(
        AnyView(SettingsRootView(vm: vm)),
        size: CGSize(
          width: DesignTokens.Width.settingsWindow,
          height: DesignTokens.Width.settingsWindowHeight
        ),
        to: directory,
        name: "settings-window-\(tab.rawValue)"
      )
    }
    router.selectedTab = originalTab

    for (name, view) in panes {
      try await render(view, size: settingsSize, to: directory, name: name)
    }
    for integration in SettingsTab.Integration.allCases {
      router.selectedIntegration = integration
      try await render(
        AnyView(IntegrationsSettingsPane(vm: vm, router: router)),
        size: settingsSize,
        to: directory,
        name: "settings-7-integrations-\(integration.rawValue)"
      )
    }

    // Meetings with made-up data from a scratch store: the Meetings page, then a meeting with
    // notes and one without (it opens on its transcript).
    let meetings = try await sampleMeetingCoordinator()
    try await render(
      mainWindow(page: .meetings, meetings: meetings) {
        TimelinePage(
          vm: vm, history: vm.history, meetings: meetings, filter: .meetings, search: "",
          onCompare: { _, _ in }, onOpenMeeting: { _, _ in }
        )
      },
      size: CGSize(width: 1100, height: 720),
      to: directory,
      name: "meetings-list"
    )
    // A stopped meeting still being finished, above a finished one from another Mac.
    if var finishing = meetings.sessions.first, let finished = meetings.sessions.last {
      finishing.status = .processing
      try await render(
        AnyView(
          VStack(spacing: 0) {
            TimelineMeetingRow(session: finishing, origin: nil, isRecording: false, onOpen: {})
            TimelineMeetingRow(session: finished, origin: "Studio Mac", isRecording: false,
                               onOpen: {})
          }
          .frame(width: TimelinePage.Layout.column)
          .padding(24)
          .background(DesignTokens.Palette.windowBackground)
        ),
        size: CGSize(width: 728, height: 200),
        to: directory,
        name: "meetings-finishing"
      )
    }
    for (tab, session) in zip(["notes", "transcript"], meetings.sessions) {
      try await render(
        mainWindow(page: .meetings, meetings: meetings) {
          MeetingDetailPage(
            coordinator: meetings, sessionID: session.id, backTitle: "Meetings", onBack: {}
          )
        },
        size: CGSize(width: 1100, height: 720),
        to: directory,
        name: "meetings-\(tab)"
      )
    }

    // The real sidebar is vibrant and can't be cached offscreen; render its content on a
    // plain background instead.
    try await render(
      AnyView(
        MainSidebarList(selection: .constant(.meetings))
          .scrollContentBackground(.hidden)
          .background(Color(nsColor: .underPageBackgroundColor))
      ),
      size: CGSize(width: 220, height: 420),
      to: directory,
      name: "main-sidebar"
    )
    try await render(
      AnyView(OpenRouterModelBrowserView(vm: vm)),
      size: CGSize(width: 700, height: 600),
      to: directory,
      name: "sheet-model-browser"
    )
    // The Timeline with a meeting card among the entries (made-up meetings).
    try await seedSampleHistory(into: vm.history)
    try await render(
      AnyView(
        TimelinePage(
          vm: vm, history: vm.history, meetings: meetings, filter: .all, search: "",
          onCompare: { _, _ in }, onOpenMeeting: { _, _ in }
        )
        .background(DesignTokens.Palette.windowBackground)
      ),
      size: CGSize(width: 892, height: 900),
      to: directory,
      name: "content-timeline"
    )

    // Compare Models opened from an entry, with made-up results for the favourite models.
    let entry = try #require(vm.history.displayEntries.first)
    let outputs = [
      "Book the court for Thursday at 7pm, doubles.",
      "Could you book the court for Thursday at 7 pm? Doubles.",
      "Book the court Thursday 7pm, doubles."
    ]
    let results = zip(vm.favoriteOpenRouterModels, outputs).enumerated().map { index, pair in
      ModelComparisonResult(
        modelID: pair.0.id, modelName: pair.0.name, reasoning: .off, output: pair.1,
        duration: 0.82 + Double(index) * 0.29, errorMessage: nil
      )
    }
    for (label, size) in [("default", CGSize(width: 1100, height: 720)),
                          ("minimum", CGSize(width: 780, height: 500))] {
      try await render(
        mainWindow(page: .comparison, meetings: meetings) {
          ModelComparisonView(
            vm: vm, source: .constant(ModelComparisonSource(entry: entry)),
            backTitle: "Today", initialResults: results
          )
        },
        size: size,
        to: directory,
        name: "compare-results-\(label)"
      )
    }
  }

  /// The main window around a page that `ContentView` opens from its own state (a meeting, or
  /// Compare Models from an entry): the sidebar, the header, then the page.
  private func mainWindow(
    page: SimpleSidebarItem,
    meetings: MeetingCoordinator,
    @ViewBuilder content: () -> some View
  ) -> AnyView {
    AnyView(
      NavigationSplitView {
        MainSidebarList(selection: .constant(page))
          .navigationSplitViewColumnWidth(min: 180, ideal: ContentView.Layout.sidebar, max: 260)
      } detail: {
        VStack(spacing: 0) {
          MainHeader(
            page: page, meetings: meetings, search: .constant(""),
            isSearching: .constant(false), onSelect: { _ in }
          )
          content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DesignTokens.Palette.windowBackground)
      }
    )
  }

  /// The meeting page in the main window at its minimum width (780 pt), where the meeting header
  /// is tightest, and at the 900 pt it first opens at. Made-up meetings only, so it can run on
  /// its own:
  /// `-only-testing:WonderWhisperTests/UIRenderSnapshotTests/renderMeetingAtMinimumWidth`.
  @Test(.enabled(if: outputDirectory != nil))
  func renderMeetingAtMinimumWidth() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )
    let meetings = try await sampleMeetingCoordinator()
    let session = try #require(meetings.sessions.first)
    let page = mainWindow(page: .meetings, meetings: meetings) {
      MeetingDetailPage(
        coordinator: meetings, sessionID: session.id, backTitle: "Meetings", onBack: {}
      )
    }
    for width in [780, 900] {
      try await render(
        page,
        size: CGSize(width: CGFloat(width), height: 552),
        to: directory,
        name: "meetings-\(width)"
      )
    }
  }

  /// Every main-window destination at the default (1100 × 720) and minimum (780 × 500) window
  /// sizes, with made-up history, vocabulary and Hermes sessions, plus the Settings window at its
  /// real size for comparison. Images are named `main-<size>-<destination>-<appearance>`:
  /// `-only-testing:WonderWhisperTests/UIRenderSnapshotTests/renderMainWindow()`.
  @Test(.enabled(if: outputDirectory != nil))
  func renderMainWindow() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )
    let vm = try await liveViewModel()
    try await seedSampleHistory(into: vm.history)
    let originalVocabulary = (vm.vocabCustom, vm.vocabSpelling)
    vm.vocabCustom = "WonderWhisper\nParakeet\nSoniox\nHolland Club"
    vm.vocabSpelling = "wonder whisper -> WonderWhisper\nsony ox -> Soniox"
    let originalSessions = vm.hermesSessions
    let originalHermesSelection = vm.selectedHermesSessionID
    vm.hermesSessions = Self.sampleHermesSessions()
    vm.selectedHermesSessionID = vm.hermesSessions.first?.id
    defer {
      vm.hermesSessions = originalSessions
      vm.selectedHermesSessionID = originalHermesSelection
      vm.vocabCustom = originalVocabulary.0
      vm.vocabSpelling = originalVocabulary.1
    }

    let original = vm.simpleSidebarSelection
    let sizes: [(String, CGSize)] = [
      ("default", CGSize(width: 1100, height: 720)),
      ("minimum", CGSize(width: 780, height: 500))
    ]
    for (label, size) in sizes {
      for item in SimpleSidebarItem.displayOrder + [.comparison] {
        vm.simpleSidebarSelection = item
        try await render(
          AnyView(ContentView(vm: vm)),
          size: size,
          to: directory,
          name: "main-\(label)-\(item.rawValue)"
        )
      }
    }
    vm.simpleSidebarSelection = original

    let router = SettingsRouter.shared
    let originalTab = router.selectedTab
    router.selectedTab = .general
    try await render(
      AnyView(SettingsRootView(vm: vm)),
      size: CGSize(
        width: DesignTokens.Width.settingsWindow,
        height: DesignTokens.Width.settingsWindowHeight
      ),
      to: directory,
      name: "settings-window-general"
    )
    router.selectedTab = originalTab
  }

  /// Writes made-up history entries into the test host's scratch store and reloads it.
  private func seedSampleHistory(into history: HistoryStore) async throws {
    // Once per test host: a second call would add the same samples again.
    guard history.displayEntries.isEmpty else { return }
    let entriesDirectory = AppStoragePaths.appSupportRoot()
      .appendingPathComponent("History/entries", isDirectory: true)
    try FileManager.default.createDirectory(
      at: entriesDirectory,
      withIntermediateDirectories: true
    )
    let now = Date()
    let samples: [(String, String, String, String, TimeInterval)] = [
      ("Notes", "com.apple.Notes", "book the court for thursday at seven doubles",
       "Book the court for Thursday at 7pm, doubles.", 4 * 60),
      ("Mail", "com.apple.mail",
       "hi sam thanks for the notes on the sidebar can we move the long help into info buttons "
         + "and keep one line under each row cheers",
       "Hi Sam,\n\nThanks for the notes on the sidebar. Can we move the long help into info "
         + "buttons and keep one line under each row?\n\nCheers", 38 * 60),
      ("International Customer Experience and Workflow Automation Studio", "com.example.sample",
       "send the weekly summary to the team", "Send the weekly summary to the team.", 90 * 60),
      ("Safari", "com.apple.Safari", "best padel rackets for control twenty twenty six",
       "Best padel rackets for control 2026", 3 * 3600),
      ("TextEdit", "com.apple.TextEdit",
       "remind me to send the roadmap draft to alex before friday",
       "Remind me to send the roadmap draft to Alex before Friday.", 26 * 3600),
      ("Messages", "com.apple.MobileSMS", "running ten minutes late see you soon",
       "Running ten minutes late, see you soon.", 50 * 3600)
    ]
    for (index, sample) in samples.enumerated() {
      let date = now.addingTimeInterval(-sample.4)
      let entry = HistoryEntry(
        id: UUID(), date: date, appName: sample.0, bundleID: sample.1,
        transcript: sample.2, output: sample.3, audioFilename: nil,
        screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
        screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil,
        selectedText: nil, activeTextField: nil,
        llmSystemMessage: index == 1 ? "Clean up the dictation." : nil,
        llmUserMessage: index == 1 ? sample.2 : nil,
        transcriptionModel: "parakeet-unified", llmModel: index == 1 ? "sample/model" : nil,
        transcriptionSeconds: 0.4, llmSeconds: index == 1 ? 0.9 : nil, totalSeconds: 1.4,
        promptID: index == 2 ? SimplePromptKind.command.promptID : SimplePromptKind.dictation.promptID
      )
      let url = entriesDirectory.appendingPathComponent("\(entry.id).json")
      try JSONEncoder().encode(entry).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
    history.refresh()
    for _ in 0..<50 where history.entries.count < samples.count {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
  }

  private static func sampleHermesSessions() -> [HermesChatSession] {
    let now = Date()
    let booking = HermesChatSession(
      title: "Book Thursday padel",
      conversationName: "sample-1",
      createdAt: now.addingTimeInterval(-900),
      updatedAt: now.addingTimeInterval(-600),
      status: .responded,
      messages: [
        HermesChatMessage(
          role: .user,
          text: "Book the court for Thursday at seven and tell the group it's doubles.",
          createdAt: now.addingTimeInterval(-900),
          contextLabels: ["Clipboard"],
          clipboardText: "Thursday 7pm, court 3"
        ),
        HermesChatMessage(
          role: .assistant,
          text: "## Court booked\n\nThursday 7pm is booked for **doubles**.\n\n"
            + "- Court 3, 90 minutes\n- Reminder set for 6pm",
          createdAt: now.addingTimeInterval(-600)
        )
      ]
    )
    let roadmap = HermesChatSession(
      title: "Roadmap draft",
      conversationName: "sample-2",
      createdAt: now.addingTimeInterval(-7200),
      updatedAt: now.addingTimeInterval(-7000),
      status: .waiting,
      messages: [
        HermesChatMessage(
          role: .user,
          text: "Summarise the three roadmap themes for Alex.",
          createdAt: now.addingTimeInterval(-7200)
        )
      ]
    )
    let archived = HermesChatSession(
      title: "Holiday packing list",
      conversationName: "sample-3",
      createdAt: now.addingTimeInterval(-90_000),
      updatedAt: now.addingTimeInterval(-90_000),
      status: .archived,
      messages: [
        HermesChatMessage(role: .user, text: "Packing list for a week in Bali.",
                          createdAt: now.addingTimeInterval(-90_000))
      ]
    )
    return [booking, roadmap, archived]
  }

  /// A sheet whose default button is the screen's one filled action (the meeting summary prompt
  /// editor), with made-up text:
  /// `-only-testing:WonderWhisperTests/UIRenderSnapshotTests/renderPrimaryButtonSheet()`.
  @Test(.enabled(if: outputDirectory != nil))
  func renderPrimaryButtonSheet() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )
    let prompt = "Summarise the meeting in three parts: decisions, action items with owners, "
      + "and open questions. Keep it short."
    try await render(
      AnyView(MeetingSummaryPromptEditor(prompt: .constant(prompt), onCancel: {}, onSave: {})),
      size: CGSize(width: 680, height: 560),
      to: directory,
      name: "sheet-summary-prompt"
    )
  }

  /// The floating overlays (streaming preview, Hermes response panel and its minimised pill) on a plain window background, with made-up text only. Builds the views
  /// directly, never the overlay controllers, so nothing shows on screen and no view model runs:
  /// `-only-testing:WonderWhisperTests/UIRenderSnapshotTests/renderOverlays()`.
  @Test(.enabled(if: outputDirectory != nil))
  func renderOverlays() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )

    for (name, text) in [
      ("overlay-preview", "Book the court for Thursday at seven and tell the group it's doubles."),
      ("overlay-preview-empty", "")
    ] {
      let previewSize = CGSize(width: 400, height: 100)
      try await render(
        overlayStage(size: previewSize) {
          let preview = TranscriptContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
          preview.layoutSubtreeIfNeeded()
          preview.setText(text)
          let height = preview.preferredHeight()
          preview.frame = NSRect(x: 0, y: (100 - height) / 2, width: 400, height: height)
          let stage = NSView(frame: NSRect(origin: .zero, size: previewSize))
          stage.addSubview(preview)
          return stage
        },
        size: previewSize,
        to: directory,
        name: name
      )
    }

    let hermes = HermesResponseWindowState(
      source: .hermes,
      title: "Hermes",
      text: "## Court booked\n\nThursday 7pm is booked for **doubles**.\n\n"
        + "- Court 3, 90 minutes\n- Reminder set for 6pm\n\nAnything else for the group?"
    )
    let beeper = HermesResponseWindowState(
      source: .beeper,
      title: "Padel group",
      text: "Sounds good, see you all Thursday. Who's bringing balls?",
      beeperChatID: "!sample:beeper.local",
      newerCount: 2
    )
    let panelSize = HermesResponseWindowLayout.defaultContentSize
    for (name, state, isComposerOpen) in [
      ("overlay-hermes-panel", hermes, false),
      ("overlay-beeper-panel-reply", beeper, true)
    ] {
      let draft = HermesTextReplyDraft()
      draft.text = isComposerOpen ? "I'll bring them." : ""
      try await render(
        AnyView(
          HermesResponsePanelView(
            state: state,
            isForeground: true,
            textReplyDraft: draft,
            isTextReplyVisible: isComposerOpen,
            onCopyRaw: {},
            onCopyFormatted: {},
            onReply: {},
            onToggleTextReply: {},
            onCancelTextReply: {},
            onSendTextReply: { _ in },
            onMinimize: {},
            onClose: {},
            onMute: { _ in },
            onOpenBeeper: {}
          )
          .padding(DesignTokens.Spacing.medium)
          .background(DesignTokens.Palette.windowBackground)
        ),
        size: CGSize(width: panelSize.width + 32, height: panelSize.height + 32),
        to: directory,
        name: name
      )
    }

    let pill = HermesResponseWindowLayout.pillSize
    try await render(
      AnyView(
        HermesResponsePillView(state: beeper, onRestore: {})
          .frame(width: pill.width + 48, height: pill.height + 32)
          .background(DesignTokens.Palette.windowBackground)
      ),
      size: CGSize(width: pill.width + 48, height: pill.height + 32),
      to: directory,
      name: "overlay-hermes-pill"
    )
  }

  /// An AppKit overlay view centred on the window background, as a SwiftUI view for `render`.
  private func overlayStage(size: CGSize, make: @escaping () -> NSView) -> AnyView {
    AnyView(
      AppKitStage(make: make)
        .frame(width: size.width, height: size.height)
        .background(DesignTokens.Palette.windowBackground)
    )
  }

  /// A coordinator over a scratch store holding three made-up meetings, newest selected.
  private func sampleMeetingCoordinator() async throws -> MeetingCoordinator {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("WWRenderMeetings-\(UUID().uuidString)", isDirectory: true)
    let store = MeetingSessionStore(rootDirectory: root)
    let now = Date()
    let today = Calendar.current.startOfDay(for: now).addingTimeInterval(10 * 3600)
    func token(_ source: MeetingAudioSource, _ start: TimeInterval, _ text: String,
               speaker: String? = nil) -> MeetingTranscriptToken {
      MeetingTranscriptToken(source: source, startTime: start, endTime: start + 4, text: text,
                             speaker: speaker)
    }
    let review = MeetingSession(
      title: "Weekly design review",
      startedAt: today,
      endedAt: today.addingTimeInterval(42 * 60),
      recordedDuration: 42 * 60,
      detectedApp: "Zoom",
      automaticallyStarted: true,
      status: .completed,
      transcriptTokens: [
        token(.microphone, 2, "Morning both. Shall we start with the settings window?"),
        token(.systemAudio, 9, "Sure. The sidebar version reads much more calmly.", speaker: "1"),
        token(.systemAudio, 18, "I'd still trim the footers on the meetings page.", speaker: "2"),
        token(.microphone, 27, "Agreed. Let's move the long help behind info buttons.")
      ],
      manualNotesMarkdown: "- Ship the sidebar first\n- Footers move into info buttons",
      notesMarkdown: "## Decisions\n- The Settings window moves to a sidebar.\n"
        + "- Long help moves behind info buttons.\n\n## Follow-ups\n"
        + "- Sam drafts the meetings list grouping.\n- Alex checks contrast in light mode.",
      attendees: ["Alex", "Sam"],
      speakerNames: ["systemAudio:1": "Alex", "systemAudio:2": "Sam"]
    )
    let planning = MeetingSession(
      title: "Roadmap planning",
      startedAt: today.addingTimeInterval(-20 * 3600),
      recordedDuration: 65 * 60,
      status: .completed,
      transcriptTokens: [
        token(.microphone, 1, "Three themes for next quarter: speed, quiet design, meetings."),
        token(.systemAudio, 8, "Meetings first, I think. That's where the feedback is.",
              speaker: "1")
      ]
    )
    let standup = MeetingSession(
      title: "Team stand-up",
      startedAt: today.addingTimeInterval(-6 * 24 * 3600),
      recordedDuration: 14 * 60,
      status: .completed
    )
    for session in [review, planning, standup] {
      _ = try await store.save(session)
    }
    let coordinator = MeetingCoordinator(store: store)
    for _ in 0..<50 where coordinator.sessions.count < 3 {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    coordinator.selectedSessionID = review.id
    return coordinator
  }

  private func liveViewModel() async throws -> DictationViewModel {
    for _ in 0..<50 {
      if let vm = SettingsRouter.shared.viewModel { return vm }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return try #require(SettingsRouter.shared.viewModel)
  }

  private func render(
    _ view: AnyView,
    size: CGSize,
    to directory: String,
    name: String,
  ) async throws {
    for scheme in Self.appearances {
      try await render(
        view,
        size: size,
        to: directory,
        name: "\(name)-\(scheme == .dark ? "dark" : "light")",
        scheme: scheme
      )
    }
  }

  private func render(
    _ view: AnyView,
    size: CGSize,
    to directory: String,
    name: String,
    scheme: ColorScheme
  ) async throws {
    // Always borderless, far off every display, never key, and the app never activates. A
    // titled window is moved back onto a display when it is ordered in or resized by its
    // hosting controller, so window renders have no title bar and are drawn directly.
    let window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    let host = NSHostingView(rootView: view.preferredColorScheme(scheme))
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    window.orderFrontRegardless()
    window.alphaValue = 0.01
    try await Task.sleep(nanoseconds: 1_200_000_000)

    guard let target = window.contentView else { return }
    target.layoutSubtreeIfNeeded()
    guard let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
    target.cacheDisplay(in: target.bounds, to: rep)
    window.orderOut(nil)
    window.close()
    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
    try rep.representation(using: .png, properties: [:])?.write(to: url)
  }
}

/// Hosts an AppKit view built on demand, so overlay views render through the SwiftUI path.
private struct AppKitStage: NSViewRepresentable {
  let make: () -> NSView

  func makeNSView(context: Context) -> NSView { make() }
  func updateNSView(_ nsView: NSView, context: Context) {}
}
