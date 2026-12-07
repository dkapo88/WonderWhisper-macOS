import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Renders the Ask tab's states offscreen to PNG for visual review, inside a stand-in for the
/// live meeting panel (same header, tab picker, material and size). Made-up data and a stubbed
/// client only. Opt-in: runs only when `WW_RENDER_DIR` is set, e.g.
/// `TEST_RUNNER_WW_RENDER_DIR=/path xcodebuild test -only-testing:WonderWhisperTests/MeetingAskRenderTests`.
@MainActor
struct MeetingAskRenderTests {
  private static let outputDirectory = ProcessInfo.processInfo.environment["WW_RENDER_DIR"]

  /// Yields the given chunks, then either finishes, fails, or stays open (an answer in flight).
  private struct ScriptedClient: MeetingAskStreamingClient {
    enum Ending: Sendable { case finish, fail(String), hang }
    let chunks: [String]
    let ending: Ending

    func streamAnswer(_ request: MeetingAskRequest) -> AsyncThrowingStream<String, Error> {
      AsyncThrowingStream { continuation in
        chunks.forEach { continuation.yield($0) }
        switch ending {
        case .finish: continuation.finish()
        case .fail(let body): continuation.finish(throwing: ProviderError.http(status: 503, body: body))
        case .hang: break
        }
      }
    }
  }

  private struct Searcher: MeetingAskNoteSearching {
    func search(question: String, followUpTo previousQuestion: String?,
                contextTerms: [String]) throws -> [MeetingAskNoteExcerpt] {
      [MeetingAskNoteExcerpt(
        title: "2026-11-20 Orchard pricing review",
        relativePath: "Meetings/2026-11-20 Orchard pricing review.md",
        excerpt: "Tiers agreed: Seed, Grove and Forest.",
        isMeetingNote: true,
        modifiedAt: Date()
      )]
    }
  }

  private static let session = MeetingSession(
    title: "Orchard Launch Sync",
    startedAt: Date().addingTimeInterval(-754),
    transcriptTokens: [
      MeetingTranscriptToken(source: .microphone, startTime: 5, endTime: 8,
                             text: "Shall we go through the launch checklist?"),
      MeetingTranscriptToken(source: .systemAudio, startTime: 12, endTime: 16,
                             text: "The pricing page is blocked on legal review.", speaker: "1"),
      MeetingTranscriptToken(source: .systemAudio, startTime: 47, endTime: 50,
                             text: "Bea owns it, due Friday.", speaker: "1")
    ],
    attendees: ["Bea Quill"],
    speakerNames: ["microphone": "Alex", "systemAudio:1": "Bea"]
  )

  private func controller(
    client: MeetingAskStreamingClient,
    hasKey: Bool = true,
    vaultRoot: String? = "/fixture/vault",
    turns: [MeetingAskTurn] = []
  ) -> MeetingAskController {
    let suite = "WWAskRender-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    var session = Self.session
    session.askTurns = turns
    let controller = MeetingAskController(environment: .init(
      activeSession: { session },
      livePreviews: { [:] },
      model: { "openai/gpt-5.4-nano" },
      hasKey: { _ in hasKey },
      vaultRootPath: { vaultRoot },
      meetingFolderPath: { nil },
      makeVault: { _, _ in Searcher() },
      client: client,
      recordTurn: { _, _ in },
      defaults: defaults,
      flushInterval: 0
    ))
    controller.load(session)
    return controller
  }

  private static let answeredTurns = [
    MeetingAskTurn(
      question: "Who owns the legal review?",
      answer: "Bea owns it and said it's due **Friday** [00:47]."
    ),
    MeetingAskTurn(
      question: "What pricing tiers did we agree last time?",
      answer: "In the last pricing review you agreed three tiers: Seed, Grove and Forest. "
        + "The legal owner was Bea Quill.",
      sources: [MeetingAskSource(
        title: "2026-11-20 Orchard pricing review",
        relativePath: "Meetings/2026-11-20 Orchard pricing review.md"
      )],
      searchedNotes: true
    )
  ]

  @Test(.enabled(if: outputDirectory != nil))
  func renderAskStates() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

    let empty = controller(client: ScriptedClient(chunks: [], ending: .finish))
    try await render(empty, tab: .ask, name: "ask-1-empty", to: directory)

    let answered = controller(
      client: ScriptedClient(chunks: [], ending: .finish),
      turns: Self.answeredTurns
    )
    try await render(answered, tab: .ask, name: "ask-2-answered-with-note", to: directory)

    let streaming = controller(client: ScriptedClient(
      chunks: ["So far: the checklist is on track except the pricing page, ",
               "which is blocked on legal review. Bea owns"],
      ending: .hang
    ), turns: [Self.answeredTurns[0]])
    streaming.draft = "Summarise the meeting so far"
    streaming.send()
    try await Task.sleep(nanoseconds: 300_000_000)
    try await render(streaming, tab: .ask, name: "ask-3-streaming", to: directory)
    streaming.stop()

    let thinking = controller(client: ScriptedClient(chunks: [], ending: .hang))
    thinking.draft = "What did Bea say about the launch date?"
    thinking.send()
    try await Task.sleep(nanoseconds: 300_000_000)
    try await render(thinking, tab: .ask, name: "ask-4-thinking", to: directory)
    thinking.stop()

    let failed = controller(client: ScriptedClient(chunks: [], ending: .fail("Service unavailable")))
    failed.draft = "Summarise the meeting so far"
    failed.send()
    try await Task.sleep(nanoseconds: 300_000_000)
    try await render(failed, tab: .ask, name: "ask-5-error-retry", to: directory)

    let off = controller(client: ScriptedClient(chunks: [], ending: .finish))
    off.searchNotes = false
    try await render(off, tab: .ask, name: "ask-6-switch-off", to: directory)

    let noFolder = controller(client: ScriptedClient(chunks: [], ending: .finish), vaultRoot: nil)
    try await render(noFolder, tab: .ask, name: "ask-7-no-folder", to: directory)

    let noKey = controller(client: ScriptedClient(chunks: [], ending: .finish), hasKey: false)
    try await render(noKey, tab: .ask, name: "ask-8-no-provider", to: directory)

    try await render(empty, tab: .transcript, name: "ask-0-tabs-transcript-default", to: directory)
  }

  private func render(
    _ controller: MeetingAskController,
    tab: MeetingOverlayTab,
    name: String,
    to directory: String
  ) async throws {
    let size = MeetingOverlayLayout.defaultSize
    let view = MeetingAskRenderPanel(controller: controller, tab: tab)
      .frame(width: size.width, height: size.height)
      .preferredColorScheme(.dark)
    let window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = .windowBackgroundColor
    let host = NSHostingView(rootView: view)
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
    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
    try rep.representation(using: .png, properties: [:])?.write(to: url)
  }
}

/// The live panel's chrome around a tab, for rendering only.
private struct MeetingAskRenderPanel: View {
  let controller: MeetingAskController
  let tab: MeetingOverlayTab

  var body: some View {
    VStack(spacing: 0) {
      MeetingCompanionHeader(
        title: "Orchard Launch Sync",
        startedAt: Date().addingTimeInterval(-754),
        isStopping: false,
        onMinimize: {},
        onStop: {},
        onDiscard: {},
        onToggleMicrophoneMute: {}
      )
      MeetingOverlayTabPicker(selection: tab) { _ in }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
      Divider().opacity(0.6)
      if tab == .ask {
        MeetingAskTabView(controller: controller)
      } else {
        VStack(alignment: .leading, spacing: 14) {
          MeetingSpeakerTurnView(speaker: "Alex", timestamp: "00:05",
                                 text: "Shall we go through the launch checklist?",
                                 tint: MeetingCompanionStyle.microphoneTint)
          MeetingSpeakerTurnView(speaker: "Bea", timestamp: "00:12",
                                 text: "The pricing page is blocked on legal review.",
                                 tint: MeetingCompanionStyle.remoteTint)
          Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous))
  }
}
