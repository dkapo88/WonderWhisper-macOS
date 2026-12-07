import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Renders the live meeting window offscreen to PNG for visual review: each tab at the default
/// and minimum panel sizes, the minimised pill and the auto-start toast, in light and dark.
/// Made-up data and a stubbed client only; no coordinator records anything. Opt-in: runs only
/// when `WW_RENDER_DIR` is set, e.g.
/// `TEST_RUNNER_WW_RENDER_DIR=/path xcodebuild test -only-testing:WonderWhisperTests/LiveMeetingRenderTests`.
@MainActor
struct LiveMeetingRenderTests {
  private static let outputDirectory = ProcessInfo.processInfo.environment["WW_RENDER_DIR"]

  private struct FinishedClient: MeetingAskStreamingClient {
    func streamAnswer(_ request: MeetingAskRequest) -> AsyncThrowingStream<String, Error> {
      AsyncThrowingStream { $0.finish() }
    }
  }

  private struct NoNotes: MeetingAskNoteSearching {
    func search(question: String, followUpTo previousQuestion: String?,
                contextTerms: [String]) throws -> [MeetingAskNoteExcerpt] { [] }
  }

  private static let session = MeetingSession(
    title: "Orchard Launch Sync",
    startedAt: Date().addingTimeInterval(-754),
    transcriptTokens: [],
    attendees: ["Bea Quill"],
    speakerNames: ["microphone": "Alex", "systemAudio:1": "Bea"]
  )

  private func askController(turns: [MeetingAskTurn]) -> MeetingAskController {
    let defaults = UserDefaults(suiteName: "WWLiveMeetingRender-\(UUID().uuidString)") ?? .standard
    var session = Self.session
    session.askTurns = turns
    let controller = MeetingAskController(environment: .init(
      activeSession: { session },
      livePreviews: { [:] },
      model: { "openai/gpt-5.4-nano" },
      hasKey: { _ in true },
      vaultRootPath: { "/fixture/vault" },
      meetingFolderPath: { nil },
      makeVault: { _, _ in NoNotes() },
      client: FinishedClient(),
      recordTurn: { _, _ in },
      defaults: defaults,
      flushInterval: 0
    ))
    controller.load(session)
    return controller
  }

  @Test(.enabled(if: outputDirectory != nil))
  func renderLiveMeeting() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

    let ask = askController(turns: [
      MeetingAskTurn(
        question: "Who owns the legal review?",
        answer: "Bea owns it and said it's due **Friday** [00:47]."
      ),
      MeetingAskTurn(
        question: "What tiers did we agree last time?",
        answer: "Seed, Grove and Forest.",
        sources: [MeetingAskSource(
          title: "2026-11-20 Orchard pricing review",
          relativePath: "Meetings/2026-11-20 Orchard pricing review.md"
        )],
        searchedNotes: true
      )
    ])
    let emptyAsk = askController(turns: [])

    let sizes = [
      ("default", MeetingOverlayLayout.defaultSize),
      ("minimum", MeetingOverlayLayout.minimumSize)
    ]
    let panels: [(String, LiveMeetingRenderPanel.Content)] = [
      ("transcript", .transcript),
      ("ask", .ask(ask)),
      ("ask-empty", .ask(emptyAsk)),
      ("context", .context),
      ("context-off", .contextOff)
    ]
    for (sizeName, size) in sizes {
      for (name, content) in panels {
        try await render(
          LiveMeetingRenderPanel(content: content, isMicrophoneMuted: sizeName == "minimum"),
          size: size,
          name: "live-\(name)-\(sizeName)",
          to: directory
        )
      }
    }

    try await render(
      MeetingRecordingPill(startedAt: Date().addingTimeInterval(-754), level: 0.6)
        .padding(DesignTokens.Spacing.medium),
      size: CGSize(width: MeetingRecordingPill.size.width + 32,
                   height: MeetingRecordingPill.size.height + 32),
      name: "live-pill",
      to: directory
    )
    try await render(
      MeetingAutoStartToastView(appName: "Zoom", onDiscard: {}, onKeep: {})
        .padding(DesignTokens.Spacing.medium),
      size: CGSize(width: 360, height: 96),
      name: "live-auto-start-toast",
      to: directory
    )
  }

  private func render(
    _ view: some View,
    size: CGSize,
    name: String,
    to directory: String
  ) async throws {
    for scheme in [ColorScheme.dark, .light] {
      let window = NSWindow(
        contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      window.backgroundColor = .windowBackgroundColor
      let host = NSHostingView(
        rootView: view
          .frame(width: size.width, height: size.height)
          .background(Color(nsColor: .underPageBackgroundColor))
          .preferredColorScheme(scheme)
      )
      host.frame = NSRect(origin: .zero, size: size)
      window.contentView = host
      window.orderFrontRegardless()
      window.alphaValue = 0.01
      try await Task.sleep(nanoseconds: 1_200_000_000)
      host.layoutSubtreeIfNeeded()
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
      host.cacheDisplay(in: host.bounds, to: rep)
      window.orderOut(nil)
      window.close()
      let file = "\(name)-\(scheme == .dark ? "dark" : "light").png"
      let url = URL(fileURLWithPath: directory).appendingPathComponent(file)
      try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
  }
}

/// The live meeting panel's layout around one tab, for rendering only. Mirrors
/// `MeetingOverlayView`, which needs a recording coordinator to show anything.
private struct LiveMeetingRenderPanel: View {
  enum Content {
    case transcript
    case ask(MeetingAskController)
    case context
    case contextOff
  }

  let content: Content
  var isMicrophoneMuted = false

  private var tab: MeetingOverlayTab {
    switch content {
    case .transcript: return .transcript
    case .ask: return .ask
    case .context, .contextOff: return .context
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      MeetingCompanionHeader(
        title: "Orchard Launch Sync",
        startedAt: Date().addingTimeInterval(-754),
        isStopping: false,
        onMinimize: {},
        onStop: {},
        onDiscard: {},
        isMicrophoneMuted: isMicrophoneMuted,
        onToggleMicrophoneMute: {}
      )
      MeetingOverlayTabPicker(selection: tab) { _ in }
        .padding(.horizontal, DesignTokens.Spacing.small)
        .padding(.bottom, DesignTokens.Spacing.xSmall)
      Divider().opacity(0.6)
      switch content {
      case .transcript:
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
          MeetingSpeakerTurnView(speaker: "Alex", timestamp: "00:05",
                                 text: "Shall we go through the launch checklist?",
                                 tint: MeetingCompanionStyle.microphoneTint)
          MeetingSpeakerTurnView(speaker: "Bea", timestamp: "00:12",
                                 text: "The pricing page is blocked on legal review. "
                                   + "I'll chase it today.",
                                 tint: MeetingCompanionStyle.speakerTints[0])
          MeetingSpeakerTurnView(speaker: "Alex", timestamp: "Live",
                                 text: "Great, and the launch email",
                                 tint: MeetingCompanionStyle.microphoneTint, isLive: true)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.small)
        .padding(.vertical, DesignTokens.Spacing.small)
      case .ask(let controller):
        MeetingAskTabView(controller: controller)
      case .context:
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
          MeetingContextCardView(
            term: "Pricing page",
            summary: "Three tiers agreed on 20 Nov: Seed, Grove and Forest. Legal sign-off "
              + "outstanding.",
            chips: [
              MeetingContextChip(id: UUID(), title: "Orchard pricing review",
                                 path: "Meetings/Orchard pricing review.md"),
              MeetingContextChip(id: UUID(), title: "Launch plan", path: "Launch plan.md")
            ],
            hasTicket: true,
            onOpenTicket: {},
            onOpenChip: { _ in }
          )
          Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Spacing.small)
        .padding(.vertical, DesignTokens.Spacing.small)
      case .contextOff:
        VStack {
          MeetingCompanionEmptyState(
            systemImage: "books.vertical",
            title: "Live context is off",
            message: "Turn it on in Settings → Meetings."
          )
          Spacer(minLength: 0)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .meetingPanelSurface()
    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous))
  }
}
