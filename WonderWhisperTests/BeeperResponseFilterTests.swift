import Foundation
import AppKit
import Testing
@testable import WonderWhisper

private final class SuspendedBeeperAPIClient: BeeperAPIClient {
  private let lock = NSLock()
  private var didStart = false
  private var replyToMessageID: String?
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var responseContinuation: CheckedContinuation<BeeperSendResponse, Error>?

  init() {
    super.init(accessTokenProvider: { "test-token" })
  }

  override func send(
    text: String,
    replyToMessageID: String? = nil,
    settings: BeeperSettings
  ) async throws -> BeeperSendResponse {
    try await withCheckedThrowingContinuation { continuation in
      lock.lock()
      self.replyToMessageID = replyToMessageID
      responseContinuation = continuation
      didStart = true
      let waiters = startWaiters
      startWaiters.removeAll()
      lock.unlock()
      waiters.forEach { $0.resume() }
    }
  }

  override func listMessages(
    settings: BeeperSettings,
    cursor: String? = nil,
    direction: MessageListDirection? = nil
  ) async throws -> BeeperMessagePage {
    BeeperMessagePage(items: [], newestCursor: cursor)
  }

  func waitUntilSendStarts() async {
    await withCheckedContinuation { continuation in
      lock.lock()
      if didStart {
        lock.unlock()
        continuation.resume()
      } else {
        startWaiters.append(continuation)
        lock.unlock()
      }
    }
  }

  func succeed() {
    lock.lock()
    let continuation = responseContinuation
    responseContinuation = nil
    lock.unlock()
    continuation?.resume(returning: BeeperSendResponse(
      chatID: "chat1",
      pendingMessageID: "pending"
    ))
  }

  func capturedReplyToMessageID() -> String? {
    lock.withLock { replyToMessageID }
  }
}

private final class RecordingSendBeeperAPIClient: BeeperAPIClient {
  private let lock = NSLock()
  private var sends = 0

  init() {
    super.init(accessTokenProvider: { "test-token" })
  }

  var sendCount: Int { lock.withLock { sends } }

  override func send(
    text: String,
    replyToMessageID: String? = nil,
    settings: BeeperSettings
  ) async throws -> BeeperSendResponse {
    lock.withLock { sends += 1 }
    return BeeperSendResponse(chatID: settings.normalizedChatID, pendingMessageID: "pending")
  }

  override func listMessages(
    settings: BeeperSettings,
    cursor: String? = nil,
    direction: MessageListDirection? = nil
  ) async throws -> BeeperMessagePage {
    BeeperMessagePage(items: [], newestCursor: cursor)
  }
}

/// Stands in for the view model: its post-processing hook runs while LLM cleanup would be in
/// flight, and can switch Beeper off at exactly that point.
@MainActor
private final class DisablingBeeperHost: BeeperControllerHost {
  var onPostProcess: (() -> Void)?
  private(set) var notices: [String?] = []

  func beeperDidPostNotice(_ message: String?) { notices.append(message) }
  func beeperActivityDidChange() {}
  func beeperHotkeyDidChange() {}
  func postProcessBeeperTranscriptIfNeeded(
    _ rawTranscript: String,
    turn: DictationController.TranscriptionOnlyResult
  ) async -> String {
    onPostProcess?()
    return rawTranscript
  }
}

@MainActor
@Suite(.serialized)
struct BeeperResponseFilterTests {
  @Test func emptyKeywordsNeverFilter() {
    #expect(!BeeperController.beeperResponseIsFiltered("running bash", keywords: ""))
    #expect(!BeeperController.beeperResponseIsFiltered("anything", keywords: "  ,  \n "))
  }

  @Test func matchesContainedTermCaseInsensitively() {
    let keywords = "running, bash"
    #expect(BeeperController.beeperResponseIsFiltered("Running tool…", keywords: keywords))
    #expect(BeeperController.beeperResponseIsFiltered("about to BASH something", keywords: keywords))
    #expect(!BeeperController.beeperResponseIsFiltered("Here is your final answer.", keywords: keywords))
  }

  @Test func splitsOnCommasAndNewlines() {
    let terms = BeeperController.beeperResponseFilterTerms("running,\n bash , , Tool ")
    #expect(terms == ["running", "bash", "tool"])
  }

  @Test func parsesChatIDsOrderedTrimmedDeduped() {
    let ids = BeeperController.parseBeeperChatIDs(" chat1,\n chat2 , , chat1\nchat3 ")
    #expect(ids == ["chat1", "chat2", "chat3"])  // order kept, blanks dropped, chat1 deduped
    #expect(BeeperController.parseBeeperChatIDs("  \n , ").isEmpty)
  }

  @Test func htmlDetectionMatchesTagsNotGenericsOrComparisons() {
    #expect(BeeperMessageTextFormatter.containsHTMLTags("<p>hi</p>"))
    #expect(BeeperMessageTextFormatter.containsHTMLTags("a <strong>b</strong>"))
    #expect(BeeperMessageTextFormatter.containsHTMLTags("see <code>x</code>"))
    // Must NOT trip on code generics or math in an otherwise plain-text reply.
    #expect(!BeeperMessageTextFormatter.containsHTMLTags("Use Array<Int> when x < y and y > z"))
    #expect(!BeeperMessageTextFormatter.containsHTMLTags("no markup here"))
  }

  @Test func htmlImportStripsTagsAndKeepsBoldAndMonospace() {
    let html = "<p><strong>Vision:</strong> uses <code>vision_analyze</code> now</p>"
    guard let attributed = HermesMarkdownContent.htmlAttributedString(from: html) else {
      Issue.record("HTML import returned nil")
      return
    }
    let rendered = attributed.string
    #expect(!rendered.contains("<") && !rendered.contains(">"))  // tags gone
    #expect(rendered.contains("Vision:"))
    #expect(rendered.contains("vision_analyze"))

    var hasBold = false
    var hasMono = false
    attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
      guard let font = value as? NSFont else { return }
      let traits = font.fontDescriptor.symbolicTraits
      if traits.contains(.bold) { hasBold = true }
      if traits.contains(.monoSpace) { hasMono = true }
    }
    #expect(hasBold)  // <strong> survived normalization
    #expect(hasMono)  // <code> survived normalization
  }

  @Test func chatEntryDecodesLegacyJSONWithoutIsEnabled() {
    // Chats persisted before isEnabled existed must still load (and default to on).
    let json = #"[{"id":"5E9F1C3A-0000-0000-0000-000000000001","chatID":"826380","alias":"Hermes"}]"#
    let chats = try! JSONDecoder().decode([BeeperChatEntry].self, from: Data(json.utf8))
    #expect(chats.count == 1)
    #expect(chats[0].chatID == "826380")
    #expect(chats[0].alias == "Hermes")
    #expect(chats[0].isEnabled == true)
    #expect(chats[0].mutedUntil == nil)
  }

  @Test func chatEntryRoundTripsMuteDeadline() throws {
    let deadline = Date(timeIntervalSince1970: 1_800_000_000)
    let original = BeeperChatEntry(
      chatID: "chat1",
      alias: "Sam",
      mutedUntil: deadline
    )
    let decoded = try JSONDecoder().decode(
      BeeperChatEntry.self,
      from: JSONEncoder().encode(original)
    )
    #expect(decoded == original)
  }

  @Test func muteDurationsUseNextLocalMorning() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
    let beforeMorning = calendar.date(from: DateComponents(
      year: 2026,
      month: 7,
      day: 26,
      hour: 2
    ))!
    let afterMorning = calendar.date(from: DateComponents(
      year: 2026,
      month: 7,
      day: 26,
      hour: 23
    ))!

    #expect(
      BeeperMuteDuration.untilMorning.deadline(from: beforeMorning, calendar: calendar)
        == calendar.date(from: DateComponents(year: 2026, month: 7, day: 26, hour: 7))
    )
    #expect(
      BeeperMuteDuration.untilMorning.deadline(from: afterMorning, calendar: calendar)
        == calendar.date(from: DateComponents(year: 2026, month: 7, day: 27, hour: 7))
    )
    #expect(
      BeeperMuteDuration.fifteenMinutes.deadline(from: beforeMorning)
        == beforeMorning.addingTimeInterval(15 * 60)
    )
    #expect(
      BeeperMuteDuration.oneHour.deadline(from: beforeMorning)
        == beforeMorning.addingTimeInterval(60 * 60)
    )
  }

  @Test func dedupedChatIDsExcludesDisabledChats() {
    let chats = [
      BeeperChatEntry(chatID: "chat1", alias: "On", isEnabled: true),
      BeeperChatEntry(chatID: "chat2", alias: "Paused", isEnabled: false),
      BeeperChatEntry(chatID: "chat3", alias: "On", isEnabled: true),
    ]
    #expect(BeeperController.dedupedChatIDs(chats) == ["chat1", "chat3"])  // chat2 paused
  }

  @Test func mutedChatsAreActiveDedupedAndUseAliasFallback() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let chats = [
      BeeperChatEntry(
        chatID: " chat1 ",
        alias: " Sam ",
        mutedUntil: now.addingTimeInterval(60)
      ),
      BeeperChatEntry(
        chatID: "chat1",
        alias: "duplicate",
        mutedUntil: now.addingTimeInterval(120)
      ),
      BeeperChatEntry(
        chatID: "chat2",
        alias: "  ",
        mutedUntil: now.addingTimeInterval(180)
      ),
      BeeperChatEntry(
        chatID: "expired",
        alias: "Old",
        mutedUntil: now
      ),
    ]
    let muted = BeeperController.mutedBeeperChats(from: chats, at: now)
    #expect(muted.map(\.chatID) == ["chat1", "chat2"])
    #expect(muted.map(\.displayName) == ["Sam", "chat2"])
  }

  /// Incoming text message from `sender`, timestamped `at` (ISO 8601).
  private func incoming(_ id: String, at timestamp: String, text: String? = nil) -> BeeperMessage {
    BeeperMessage(
      id: id,
      chatID: "chat1",
      senderName: "Sam",
      timestampString: timestamp,
      text: text ?? "message \(id)",
      type: "TEXT",
      isSender: false
    )
  }

  @Test func responseAccumulatorKeepsEveryMessageInArrivalOrder() {
    let firstBurst = [
      incoming("a", at: "2026-07-26T09:00:01Z"),
      incoming("b", at: "2026-07-26T09:00:02Z"),
    ]
    var accumulator = BeeperResponseAccumulator(messages: firstBurst)
    #expect(accumulator?.count == 2)
    #expect(accumulator?.latest.id == "b")

    accumulator?.append([
      incoming("c", at: "2026-07-26T09:00:03Z"),
      incoming("d", at: "2026-07-26T09:00:04Z"),
    ])
    #expect(accumulator?.count == 4)
    #expect(accumulator?.latest.id == "d")
    #expect(accumulator?.messages.map(\.id) == ["a", "b", "c", "d"])
    #expect(BeeperResponseAccumulator(messages: []) == nil)
  }

  @Test func threadBodyKeepsSingleMessageRichAndJoinsSeveralAsPlainText() {
    let single = [incoming("a", at: "2026-07-26T09:00:01Z", text: "hello")]
    let one = BeeperController.beeperThreadBody(single)
    #expect(one.text == single[0].richDisplayText)

    let many = [
      incoming("a", at: "2026-07-26T09:00:01Z", text: "first"),
      incoming("b", at: "2026-07-26T09:00:02Z", text: "second"),
    ]
    let thread = BeeperController.beeperThreadBody(many)
    #expect(thread.text == "first\n\nsecond")
    #expect(!thread.isHTML)
  }

  private func viewModel(
    client: BeeperAPIClient
  ) -> (viewModel: DictationViewModel, restore: () -> Void) {
    let viewModel = DictationViewModel(beeperClient: client)
    let originalPostProcessing = viewModel.beeper.postProcessingEnabled
    let originalClipboard = viewModel.beeper.clipboardContextEnabled
    let originalMonitoring = viewModel.beeper.responseMonitoringEnabled
    let originalSuppressFrontmost = viewModel.beeper.suppressWhenChatAppFrontmost
    let originalKeywords = viewModel.beeper.responseFilterKeywords
    let originalChats = viewModel.beeper.chats
    let originalEnabled = viewModel.beeper.isEnabled
    // Voice turns are only sent while Beeper is on (off is the shipped default).
    viewModel.beeper.isEnabled = true
    viewModel.beeper.postProcessingEnabled = false
    viewModel.beeper.clipboardContextEnabled = false
    viewModel.beeper.responseMonitoringEnabled = false
    viewModel.beeper.suppressWhenChatAppFrontmost = false
    viewModel.beeper.responseFilterKeywords = ""
    viewModel.beeper.chats = [BeeperChatEntry(chatID: "chat1", alias: "Sam")]
    return (viewModel, {
      viewModel.beeper.postProcessingEnabled = originalPostProcessing
      viewModel.beeper.clipboardContextEnabled = originalClipboard
      viewModel.beeper.responseMonitoringEnabled = originalMonitoring
      viewModel.beeper.suppressWhenChatAppFrontmost = originalSuppressFrontmost
      viewModel.beeper.responseFilterKeywords = originalKeywords
      viewModel.beeper.chats = originalChats
      viewModel.beeper.isEnabled = originalEnabled
    })
  }

  private func turn(_ transcript: String = "Reply") -> DictationController.TranscriptionOnlyResult {
    DictationController.TranscriptionOnlyResult(
      fileURL: nil,
      appName: "Beeper",
      bundleID: nil,
      transcript: transcript,
      screenContext: nil,
      screenContextMethod: nil,
      selectedText: nil,
      activeTextField: nil,
      transcriptionModel: "test",
      transcriptionSeconds: 0,
      totalSeconds: 0
    )
  }

  @Test func disabledBeeperDropsTurnWithoutSending() async {
    let client = RecordingSendBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    viewModel.beeper.isEnabled = false

    await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)

    #expect(client.sendCount == 0)
    #expect(viewModel.beeper.connectionSucceeded == false)
    #expect(viewModel.beeper.isSending == false)
  }

  @Test func disablingBeeperDuringCleanupPreventsTheSend() async {
    let client = RecordingSendBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    let host = DisablingBeeperHost()
    defer {
      viewModel.beeper.host = viewModel
      restore()
    }
    viewModel.beeper.host = host
    host.onPostProcess = { viewModel.beeper.isEnabled = false }

    await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)

    #expect(client.sendCount == 0)
    #expect(viewModel.beeper.connectionSucceeded == false)
    #expect(viewModel.beeper.isSending == false)
    #expect(host.notices.last == "Beeper is off. The dictation was not sent.")
  }

  @Test func enabledBeeperStillSendsTheTurn() async {
    let client = RecordingSendBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }

    await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)

    #expect(client.sendCount == 1)
    #expect(viewModel.beeper.connectionSucceeded == true)
  }

  @Test func delayedVoiceSendHoldsM2UntilSuccessFreshlyPresentsIt() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)

    let send = Task {
      await viewModel.beeper.submitBeeperTurn(
        turn(),
        responseWindowID: responseWindowID,
        recordHistory: false
      )
    }
    await client.waitUntilSendStarts()
    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)

    #expect(viewModel.beeper.responseWindowStates.last?.text == m1.richDisplayText)
    #expect(viewModel.beeper.responseWindowStates.last?.newerCount == 1)

    client.succeed()
    await send.value

    let presented = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(presented.id != responseWindowID)
    #expect(presented.text == m2.richDisplayText)
    #expect(presented.beeperChatID == m2.chatID)
  }

  @Test func recordingLocksM1BodyAndTargetUntilM1SendCompletes() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)
    viewModel.beeper.responseWindowStates = HermesResponseWindowLifecycle.replyRecordingStarted(
      viewModel.beeper.responseWindowStates,
      sessionID: responseWindowID
    )

    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)

    let recording = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(recording.text == m1.richDisplayText)
    #expect(recording.isRecordingReply)
    #expect(recording.newerCount == 1)

    let send = Task {
      await viewModel.beeper.submitBeeperTurn(
        turn(),
        responseWindowID: responseWindowID,
        recordHistory: false
      )
    }
    await client.waitUntilSendStarts()

    let sending = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(sending.text == m1.richDisplayText)
    #expect(!sending.isRecordingReply)
    #expect(sending.isSendingReply)
    #expect(client.capturedReplyToMessageID() == m1.id)

    client.succeed()
    await send.value

    let presented = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(presented.id != responseWindowID)
    #expect(presented.text == m2.richDisplayText)
  }

  /// Mute mid-recording used to dismiss the panel, and teardown deleted the reply target with
  /// it, so the transcription that arrived a moment later was sent to the chat with no
  /// `replyToMessageID`. Drives `beginBeeperReplyRecordingLock` and passes `responseWindowID: nil`
  /// so the send resolves its target the way production does.
  @Test func muteIsRejectedWhileRecordingSoM1TargetSurvivesToSend() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)
    viewModel.beeper.beginBeeperReplyRecordingLock()
    #expect(viewModel.beeper.responseWindowStates.last?.isRecordingReply == true)

    viewModel.beeper.muteBeeperResponse(sessionID: responseWindowID, duration: .oneHour)

    let afterMute = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(afterMute.id == responseWindowID)  // panel Dane is speaking to did not disappear
    #expect(afterMute.isRecordingReply)
    #expect(viewModel.beeper.chats.first?.mutedUntil == nil)  // chat not muted either

    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)

    let recording = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(recording.text == m1.richDisplayText)
    #expect(recording.newerCount == 1)

    let send = Task {
      await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)
    }
    await client.waitUntilSendStarts()

    let sending = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(sending.text == m1.richDisplayText)
    #expect(!sending.isRecordingReply)
    #expect(sending.isSendingReply)
    #expect(client.capturedReplyToMessageID() == m1.id)

    client.succeed()
    await send.value

    let presented = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(presented.id != responseWindowID)
    #expect(presented.text == m2.richDisplayText)
    #expect(presented.beeperChatID == m2.chatID)
  }

  /// Sibling teardown route to Mute: the header Close (and ⌘W, and `windowWillClose`) all land
  /// on `dismissHermesResponse`, which deleted the reply target mid-recording so the transcription
  /// arriving a moment later sent with no `replyToMessageID`. Drives
  /// `beginBeeperReplyRecordingLock` and passes `responseWindowID: nil` so the send resolves its
  /// own target the way production does.
  @Test func closeIsRejectedWhileRecordingSoM1TargetSurvivesToSend() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)
    viewModel.beeper.beginBeeperReplyRecordingLock()
    #expect(viewModel.beeper.responseWindowStates.last?.isRecordingReply == true)

    viewModel.beeper.dismissHermesResponse(sessionID: responseWindowID)

    let afterClose = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(afterClose.id == responseWindowID)  // panel Dane is speaking to did not disappear
    #expect(afterClose.isRecordingReply)

    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)

    let recording = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(recording.text == m1.richDisplayText)
    #expect(recording.newerCount == 1)

    let send = Task {
      await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)
    }
    await client.waitUntilSendStarts()

    let sending = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(sending.text == m1.richDisplayText)
    #expect(!sending.isRecordingReply)
    #expect(sending.isSendingReply)
    #expect(client.capturedReplyToMessageID() == m1.id)

    client.succeed()
    await send.value

    let presented = try #require(viewModel.beeper.responseWindowStates.last)
    #expect(presented.id != responseWindowID)
    #expect(presented.text == m2.richDisplayText)
    #expect(presented.beeperChatID == m2.chatID)
  }

  /// A minimized panel used to swallow the whole burst: it counted as attending, so M2 was folded
  /// into the hidden session and nothing brought it back — the displayed body *and*
  /// `beeperResponseWindowTargets` both moved to M2 behind an unchanged bubble, so a Voice Reply
  /// sent hours later replied to a message Dane never saw arrive. The fold is correct (one panel,
  /// one target); the missing half was the restore. The view model has no minimize concept by
  /// design, so this drives the fold here and asserts the signal the controller restores on.
  @Test func burstArrivalRetargetsOneSessionAndAsksForARestore() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)
    let beforeArrival = viewModel.beeper.responseWindowStates

    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)

    let afterArrival = viewModel.beeper.responseWindowStates
    #expect(afterArrival.count == 1)  // no second panel for the same chat
    let folded = try #require(afterArrival.last)
    #expect(folded.id == responseWindowID)  // the same session, restored rather than replaced
    // The burst appends into the open window: M1 stays visible with M2 threaded below it.
    #expect(folded.text == "M1\n\nM2")
    #expect(folded.newerCount == 0)  // nothing held: body and target moved together
    #expect(
      HermesResponseWindowLifecycle.burstRestoreSessionIDs(
        previous: beforeArrival,
        current: afterArrival
      ) == [responseWindowID]
    )

    // Production order: the arrival lands first, Dane hits Voice Reply on the restored panel
    // second. The lock is what `submitBeeperTurn` resolves its target from, so it has to be taken
    // here rather than passing `responseWindowID` — that is the whole point of the assertion.
    viewModel.beeper.beginBeeperReplyRecordingLock()
    let send = Task {
      await viewModel.beeper.submitBeeperTurn(turn(), recordHistory: false)
    }
    await client.waitUntilSendStarts()
    #expect(client.capturedReplyToMessageID() == m2.id)

    client.succeed()
    await send.value
  }

  @Test func activeMuteDropsArrivalsAndNothingResurfacesOnUnmute() async throws {
    let client = SuspendedBeeperAPIClient()
    let (viewModel, restore) = viewModel(client: client)
    defer { restore() }
    let m1 = incoming("m1", at: "2026-07-26T09:00:01Z", text: "M1")
    let m2 = incoming("m2", at: "2026-07-26T09:00:02Z", text: "M2")
    viewModel.beeper.showBeeperResponse(m1)
    let responseWindowID = try #require(viewModel.beeper.responseWindowStates.last?.id)

    let send = Task {
      await viewModel.beeper.submitBeeperTurn(
        turn(),
        responseWindowID: responseWindowID,
        recordHistory: false
      )
    }
    await client.waitUntilSendStarts()
    viewModel.beeper.muteBeeperResponse(
      sessionID: responseWindowID,
      duration: .oneHour
    )
    viewModel.beeper.showBeeperResponses([m2], chatID: m2.chatID)
    client.succeed()
    await send.value

    #expect(viewModel.beeper.responseWindowStates.isEmpty)
    // Mute is a drop, not a hold: unmuting brings nothing back.
    viewModel.beeper.unmuteBeeperChat(chatID: m2.chatID)
    #expect(viewModel.beeper.responseWindowStates.isEmpty)
  }

  @Test func responseWindowSourceIsExplicitAndCarriesChatID() {
    let generic = HermesResponseWindowState(source: .beeper, title: "Beeper Error", text: "Done")
    let beeper = HermesResponseWindowState(
      source: .beeper,
      title: "Beeper - Sam",
      text: "Hello",
      beeperChatID: "chat1"
    )
    #expect(generic.beeperChatID == nil)
    #expect(beeper.beeperChatID == "chat1")
  }

  @Test func pollCandidatesKeepWholeBurstNewestLast() {
    // Three messages between polls arrive on one page, deliberately out of order.
    let page = [
      incoming("b", at: "2026-07-26T09:00:05Z"),
      incoming("c", at: "2026-07-26T09:00:09Z"),
      incoming("a", at: "2026-07-26T09:00:01Z"),
    ]
    let candidates = BeeperController.beeperPollCandidates(
      page: page,
      seenMessageIDs: [],
      baselineDate: .distantPast,
      hadCursor: true
    )
    #expect(candidates.map(\.id) == ["a", "b", "c"])  // whole burst reaches the caller, ascending
    #expect(candidates.last?.id == "c")  // presented message is the newest, not the stalest
  }

  @Test func unfilteredCandidatesSkipFilteredTailInsteadOfSuppressingTheBurst() {
    let burst = [
      incoming("a", at: "2026-07-26T09:00:01Z", text: "moved to 3pm"),
      incoming("b", at: "2026-07-26T09:00:05Z", text: "see you then"),
      incoming("c", at: "2026-07-26T09:00:09Z", text: "ok"),  // newest, filtered
    ]
    let surviving = BeeperController.unfilteredBeeperCandidates(burst, keywords: "ok")
    #expect(surviving.last?.id == "b")  // newest survivor, not nothing at all
    // The drop log counts survivors, so a filtered message is never reported as pending.
    #expect(surviving.count - 1 == 1)

    // Every candidate filtered still suppresses, as the filter intends.
    #expect(BeeperController.unfilteredBeeperCandidates(burst, keywords: "moved, see, ok").isEmpty)
    // No filter set: unchanged, the newest wins and the whole burst is pending.
    let unfiltered = BeeperController.unfilteredBeeperCandidates(burst, keywords: "")
    #expect(unfiltered.last?.id == "c")
    #expect(unfiltered.count - 1 == 2)
  }

  @Test func pollCandidatesDropSeenAndPreBaselineMessages() {
    let baseline = ISO8601DateFormatter().date(from: "2026-07-26T09:00:00Z")!
    let page = [
      incoming("old", at: "2026-07-26T08:59:59Z"),  // backfill, before monitoring started
      incoming("seen", at: "2026-07-26T09:00:05Z"),
      incoming("new", at: "2026-07-26T09:00:06Z"),
      BeeperMessage(id: "mine", chatID: "chat1", timestampString: "2026-07-26T09:00:07Z",
                    text: "sent by me", type: "TEXT", isSender: true),
    ]
    let candidates = BeeperController.beeperPollCandidates(
      page: page,
      seenMessageIDs: ["seen"],
      baselineDate: baseline,
      hadCursor: false
    )
    #expect(candidates.map(\.id) == ["new"])
  }

  @Test func dedupedChatIDsTrimsDropsBlanksAndDuplicates() {
    let chats = [
      BeeperChatEntry(chatID: " chat1 ", alias: "Mum"),
      BeeperChatEntry(chatID: "", alias: "blank row"),
      BeeperChatEntry(chatID: "chat2", alias: "Work"),
      BeeperChatEntry(chatID: "chat1", alias: "dup"),
    ]
    // Gates monitor spawning: order kept, blanks dropped, chat1 deduped.
    #expect(BeeperController.dedupedChatIDs(chats) == ["chat1", "chat2"])
  }
}
