import Combine
import Foundation
import Observation
import Testing
@testable import WonderWhisper

/// Whether a mutation invalidates what `read` observed, the way SwiftUI decides to re-render a
/// view: `withObservationTracking` registers every observable property `read` touches, and its
/// `onChange` fires (synchronously, before the new value is stored) when one of them changes.
@MainActor
func observationFires(reading read: () -> Void, when mutate: () -> Void) -> Bool {
  final class Flag: @unchecked Sendable { var fired = false }
  let flag = Flag()
  withObservationTracking(read) { flag.fired = true }
  mutate()
  return flag.fired
}

/// Counts message-list polls, so a test can see whether the Beeper response monitor runs.
private final class CountingBeeperAPIClient: BeeperAPIClient {
  private let lock = NSLock()
  private var polls = 0
  var pollCount: Int { lock.withLock { polls } }

  init() {
    super.init(accessTokenProvider: { "test-token" })
  }

  override func listMessages(
    settings: BeeperSettings,
    cursor: String? = nil,
    direction: MessageListDirection? = nil
  ) async throws -> BeeperMessagePage {
    lock.withLock { polls += 1 }
    return BeeperMessagePage(items: [], newestCursor: cursor)
  }
}

/// `DictationViewModel`, `MeetingCoordinator` and `BeeperController` are `@Observable`: a view
/// re-renders only for the properties it reads, never for an unrelated change. The AppKit
/// controllers follow their values through Combine subjects that replay the current value once
/// and then deliver each change.
@Suite(.serialized)
@MainActor
struct ObservableIsolationTests {
  private func makeCoordinator() async -> (MeetingCoordinator, URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ObservableIsolationTests-\(UUID().uuidString)", isDirectory: true)
    let coordinator = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    for _ in 0..<200 where coordinator.isLoadingSessions {
      try? await Task.sleep(for: .milliseconds(10))
    }
    return (coordinator, root)
  }

  private func incoming(_ id: String, text: String = "hello") -> BeeperMessage {
    BeeperMessage(
      id: id,
      chatID: "chat1",
      senderName: "Sam",
      timestampString: "2026-12-12T09:00:01Z",
      text: text,
      type: "TEXT",
      isSender: false
    )
  }

  // MARK: - Property-level isolation

  @Test func dictationStatusChangeLeavesUnrelatedReadersAlone() {
    let vm = DictationViewModel()

    #expect(!observationFires(reading: { _ = vm.settingsNotice; _ = vm.prompts }) {
      vm.receiveControllerStatus("Transcribing")
    })
    #expect(observationFires(reading: { _ = vm.status }) {
      vm.receiveControllerStatus("Processing")
    })
    #expect(!observationFires(reading: { _ = vm.status }) {
      vm.settingsNotice = "Saved."
    })
  }

  @Test func beeperChangesNeverInvalidateDictationViewModelReaders() {
    let vm = DictationViewModel()
    let dictationReaders = {
      _ = vm.status
      _ = vm.isRecording
      _ = vm.settingsNotice
      _ = vm.prompts
      _ = vm.simpleVoiceEngine
    }

    #expect(!observationFires(reading: dictationReaders) {
      vm.beeper.lastResponseText = "On my way"
      vm.beeper.lastResponseSender = "Sam"
      vm.beeper.connectionStatus = "Beeper response received."
    })
    #expect(observationFires(reading: { _ = vm.beeper.lastResponseText }) {
      vm.beeper.lastResponseText = "Later"
    })
  }

  @Test func meetingSelectionLeavesSessionListReadersAlone() async {
    let (coordinator, root) = await makeCoordinator()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(!observationFires(reading: {
      _ = coordinator.sessions
      _ = coordinator.statusMessage
      _ = coordinator.activeSessionID
    }) {
      coordinator.selectedSessionID = UUID()
    })
    #expect(observationFires(reading: { _ = coordinator.selectedSessionID }) {
      coordinator.selectedSessionID = nil
    })
  }

  // MARK: - BeeperController

  @Test func beeperIsOffByDefaultAndPollsNothing() async throws {
    let client = CountingBeeperAPIClient()
    let beeper = BeeperController(client: client, history: HistoryStore())
    #expect(!beeper.isEnabled)
    #expect(!beeper.isRecording)
    #expect(beeper.responseWindowStates.isEmpty)

    // Chats and monitoring configured, but the integration itself stays off: still no polling.
    beeper.chats = [BeeperChatEntry(chatID: "chat1", alias: "Sam")]
    beeper.responseMonitoringEnabled = true
    try await Task.sleep(for: .milliseconds(100))
    #expect(client.pollCount == 0)
  }

  @Test func beeperResponsePanelOpensAndClosesThroughItsPublisher() {
    let beeper = BeeperController(client: CountingBeeperAPIClient(), history: HistoryStore())
    let originalFilter = beeper.responseFilterKeywords
    let originalSuppress = beeper.suppressWhenChatAppFrontmost
    beeper.responseFilterKeywords = ""
    beeper.suppressWhenChatAppFrontmost = false
    defer {
      beeper.responseFilterKeywords = originalFilter
      beeper.suppressWhenChatAppFrontmost = originalSuppress
    }
    var panelCounts: [Int] = []
    let sink = beeper.responseWindowStatesPublisher.sink { panelCounts.append($0.count) }
    defer { sink.cancel() }

    #expect(observationFires(reading: { _ = beeper.responseWindowStates }) {
      beeper.showBeeperResponse(incoming("m1"))
    })
    #expect(beeper.lastResponseText == "hello")
    #expect(beeper.connectionSucceeded == true)
    guard let sessionID = beeper.responseWindowStates.first?.id else {
      Issue.record("No response panel opened")
      return
    }

    beeper.dismissHermesResponse(sessionID: sessionID)
    #expect(beeper.responseWindowStates.isEmpty)
    #expect(panelCounts == [0, 1, 0])
  }

  // MARK: - AppKit bridges

  @Test func dictationBridgesReplayOnceThenDeliverEachChange() {
    let vm = DictationViewModel()
    var statuses: [String] = []
    var errors: [String?] = []
    var bag = Set<AnyCancellable>()
    vm.statusPublisher.sink { statuses.append($0) }.store(in: &bag)
    // The menu bar's pattern: drop the replayed value so only real changes fire.
    vm.dictationErrorPublisher.dropFirst().sink { errors.append($0) }.store(in: &bag)

    vm.receiveControllerStatus("Transcribing")
    vm.receiveControllerStatus("Idle")
    vm.dictationError = "The microphone stopped responding."

    #expect(statuses == ["Idle", "Transcribing", "Idle"])
    #expect(errors == ["The microphone stopped responding."])
    // The subject sends after the value is stored.
    #expect(vm.status == statuses.last)
  }

  @Test func coordinatorLoadingBridgeSettlesExactlyOnce() async {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ObservableIsolationTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let coordinator = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    var loading: [Bool] = []
    let sink = coordinator.isLoadingSessionsPublisher.sink { loading.append($0) }
    defer { sink.cancel() }

    for _ in 0..<200 where coordinator.isLoadingSessions {
      try? await Task.sleep(for: .milliseconds(10))
    }

    #expect(loading == [true, false])
  }

  @Test func recordingBarShowsOncePerRecordingAndNotAtLaunch() async throws {
    let vm = DictationViewModel()
    var shows = 0
    let bar = RecordingBarOverlayController(viewModel: vm, orderFront: { _ in shows += 1 })
    let drain = { for _ in 0..<5 { try await Task.sleep(nanoseconds: 10_000_000) } }
    try await drain()
    #expect(shows == 0)

    vm.isRecording = true
    try await drain()
    #expect(shows == 1)

    vm.isRecording = false
    vm.receiveControllerStatus("Idle")
    try await drain()
    #expect(shows == 1)
    _ = bar
  }
}
