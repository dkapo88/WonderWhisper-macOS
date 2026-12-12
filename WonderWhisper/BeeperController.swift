import Foundation
import AppKit
import Combine
import Observation

/// A monitored Beeper chat: the opaque chat ID plus a human-readable alias so the
/// user can tell which chat each ID maps to in settings, and whether it's actively
/// monitored.
struct BeeperChatEntry: Codable, Identifiable, Equatable {
  var id = UUID()
  var chatID: String = ""
  var alias: String = ""
  var isEnabled: Bool = true
  var mutedUntil: Date?

  init(id: UUID = UUID(),
       chatID: String = "",
       alias: String = "",
       isEnabled: Bool = true,
       mutedUntil: Date? = nil) {
    self.id = id
    self.chatID = chatID
    self.alias = alias
    self.isEnabled = isEnabled
    self.mutedUntil = mutedUntil
  }

  // Decode defensively so chats persisted before a field existed still load
  // (e.g. entries saved without `isEnabled` default to enabled).
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    chatID = try container.decodeIfPresent(String.self, forKey: .chatID) ?? ""
    alias = try container.decodeIfPresent(String.self, forKey: .alias) ?? ""
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    mutedUntil = try container.decodeIfPresent(Date.self, forKey: .mutedUntil)
  }
}

enum BeeperMuteDuration: Equatable {
  case fifteenMinutes
  case oneHour
  case untilMorning

  func deadline(from now: Date, calendar: Calendar = .current) -> Date {
    switch self {
    case .fifteenMinutes:
      return now.addingTimeInterval(15 * 60)
    case .oneHour:
      return now.addingTimeInterval(60 * 60)
    case .untilMorning:
      let todayMorning = calendar.date(
        bySettingHour: 7,
        minute: 0,
        second: 0,
        of: now
      ) ?? now
      guard todayMorning > now else {
        return calendar.date(byAdding: .day, value: 1, to: todayMorning) ?? now
      }
      return todayMorning
    }
  }
}

struct BeeperResponseAccumulator: Equatable {
  private(set) var messages: [BeeperMessage]

  var count: Int { messages.count }
  // Invariant: never empty — `init?` rejects an empty array and `append` only grows it.
  var latest: BeeperMessage { messages[messages.count - 1] }

  init?(messages: [BeeperMessage]) {
    guard !messages.isEmpty else { return nil }
    self.messages = messages
  }

  mutating func append(_ messages: [BeeperMessage]) {
    self.messages.append(contentsOf: messages)
  }
}

/// What `BeeperController` needs from the dictation view model that owns it.
@MainActor
protocol BeeperControllerHost: AnyObject {
  /// A Beeper status worth surfacing app-wide (the Settings notice line).
  func beeperDidPostNotice(_ message: String?)
  /// `isSending` or `isAwaitingResponse` changed, so the dictation status line re-derives.
  func beeperActivityDidChange()
  /// `isEnabled` or `selection` changed, so the prompt hotkeys re-register.
  func beeperHotkeyDidChange()
  /// The optional LLM cleanup of a voice message before it is sent.
  func postProcessBeeperTranscriptIfNeeded(
    _ rawTranscript: String,
    turn: DictationController.TranscriptionOnlyResult
  ) async -> String
}

/// The experimental Beeper Desktop integration: its settings, the ambient response monitor,
/// voice and text replies, and the response panels `HermesResponseWindowController` shows.
/// Split out of `DictationViewModel` so Beeper state changes only invalidate the views that
/// read Beeper state. Off by default, and off it starts no task and polls nothing.
@MainActor
@Observable
final class BeeperController {
  /// The open response panels. `HermesResponseWindowController` renders them from
  /// `responseWindowStatesPublisher`, so panels open and close with the main window closed.
  var responseWindowStates: [HermesResponseWindowState] = [] {
    didSet { responseWindowStatesSubject.send(responseWindowStates) }
  }
  @ObservationIgnored private lazy var responseWindowStatesSubject =
    CurrentValueSubject<[HermesResponseWindowState], Never>(responseWindowStates)
  var responseWindowStatesPublisher: AnyPublisher<[HermesResponseWindowState], Never> {
    responseWindowStatesSubject.eraseToAnyPublisher()
  }
  var isEnabled: Bool = AppConfig.defaults.object(forKey: "beeper.enabled") as? Bool ?? false {
    didSet {
      AppConfig.defaults.set(isEnabled, forKey: "beeper.enabled")
      host?.beeperHotkeyDidChange()
      updateClipboardMonitorEnabled()
      refreshBeeperResponseMonitor()
    }
  }
  var baseURLString: String =
    AppConfig.defaults.string(forKey: "beeper.api.baseURL") ?? AppConfig.defaultBeeperBaseURLString {
    didSet {
      AppConfig.defaults.set(baseURLString, forKey: "beeper.api.baseURL")
      refreshBeeperResponseMonitor()
    }
  }
  var chats: [BeeperChatEntry] = BeeperController.loadChats() {
    didSet {
      BeeperController.saveChats(chats)
      // Only disrupt live monitors when the actual chat IDs change, not when
      // the user is just editing an alias label.
      if Self.dedupedChatIDs(chats) != Self.dedupedChatIDs(oldValue) {
        refreshBeeperResponseMonitor()
      }
    }
  }
  /// Base font size (pt) for response-window content. Drives the markdown and
  /// HTML renderers via `HermesMarkdownContent.baseFontSize`.
  var responseWindowFontSize: Double =
    (AppConfig.defaults.object(forKey: AppConfig.responseWindowFontSizeKey) as? Double)
    ?? Double(NSFont.systemFontSize) {
    didSet {
      AppConfig.defaults.set(responseWindowFontSize, forKey: AppConfig.responseWindowFontSizeKey)
      // The renderer reads this on each render; new/reopened windows pick it up.
      HermesMarkdownContent.baseFontSize = CGFloat(responseWindowFontSize)
    }
  }
  /// Comma/newline-separated terms; an incoming Beeper reply containing any of them
  /// (e.g. tool-call indicators like "running" or "bash") is suppressed instead of
  /// popping a response window, so only the final message surfaces.
  var responseFilterKeywords: String =
    AppConfig.defaults.string(forKey: "beeper.response.filterKeywords") ?? "" {
    didSet {
      AppConfig.defaults.set(responseFilterKeywords, forKey: "beeper.response.filterKeywords")
    }
  }
  var selection: HotkeyManager.Selection? = BeeperController.loadSelection() {
    didSet {
      persistSelection()
      host?.beeperHotkeyDidChange()
    }
  }
  var postProcessingEnabled: Bool = {
    let key = SimpleDefaultsKey.beeperPostProcessingEnabled
    return AppConfig.defaults.object(forKey: key) as? Bool ?? true
  }() {
    didSet {
      AppConfig.defaults.set(
        postProcessingEnabled,
        forKey: SimpleDefaultsKey.beeperPostProcessingEnabled
      )
    }
  }
  var clipboardContextEnabled: Bool = {
    let key = SimpleDefaultsKey.beeperClipboardContextEnabled
    return AppConfig.defaults.object(forKey: key) as? Bool ?? true
  }() {
    didSet {
      AppConfig.defaults.set(
        clipboardContextEnabled,
        forKey: SimpleDefaultsKey.beeperClipboardContextEnabled
      )
      updateClipboardMonitorEnabled()
    }
  }
  var clipboardTimeoutSeconds: Double = {
    let key = SimpleDefaultsKey.beeperClipboardTimeoutSeconds
    let value = AppConfig.defaults.object(forKey: key) as? Double
      ?? HermesClipboardContextPolicy.defaultRetentionWindow
    return HermesClipboardContextPolicy.clampedRetentionWindow(value)
  }() {
    didSet {
      let clamped = HermesClipboardContextPolicy.clampedRetentionWindow(
        clipboardTimeoutSeconds
      )
      if clamped != clipboardTimeoutSeconds {
        clipboardTimeoutSeconds = clamped
        return
      }
      AppConfig.defaults.set(clamped, forKey: SimpleDefaultsKey.beeperClipboardTimeoutSeconds)
    }
  }
  var responseMonitoringEnabled: Bool = {
    let key = SimpleDefaultsKey.beeperResponseMonitoringEnabled
    return AppConfig.defaults.object(forKey: key) as? Bool ?? true
  }() {
    didSet {
      AppConfig.defaults.set(
        responseMonitoringEnabled,
        forKey: SimpleDefaultsKey.beeperResponseMonitoringEnabled
      )
      refreshBeeperResponseMonitor()
    }
  }
  /// When on, suppress the Beeper response window if Telegram or Beeper is the
  /// frontmost app (you're likely already reading the reply in that chat app).
  var suppressWhenChatAppFrontmost: Bool = {
    let key = SimpleDefaultsKey.beeperSuppressWhenChatAppFrontmost
    return AppConfig.defaults.object(forKey: key) as? Bool ?? false
  }() {
    didSet {
      AppConfig.defaults.set(
        suppressWhenChatAppFrontmost,
        forKey: SimpleDefaultsKey.beeperSuppressWhenChatAppFrontmost
      )
    }
  }
  var responsePollingIntervalSeconds: Double = {
    let key = SimpleDefaultsKey.beeperResponsePollingIntervalSeconds
    let stored = AppConfig.defaults.object(forKey: key) as? Double ?? 10
    return BeeperController.clampedBeeperPollingInterval(stored)
  }() {
    didSet {
      let clamped = Self.clampedBeeperPollingInterval(
        responsePollingIntervalSeconds
      )
      if clamped != responsePollingIntervalSeconds {
        responsePollingIntervalSeconds = clamped
        return
      }
      AppConfig.defaults.set(
        clamped,
        forKey: SimpleDefaultsKey.beeperResponsePollingIntervalSeconds
      )
      refreshBeeperResponseMonitor()
    }
  }
  var connectionStatus: String?
  var connectionSucceeded: Bool?
  var isSending: Bool = false {
    didSet { if isSending != oldValue { host?.beeperActivityDidChange() } }
  }
  var isAwaitingResponse: Bool = false {
    didSet {
      if isAwaitingResponse != oldValue { host?.beeperActivityDidChange() }
    }
  }
  var lastSentText: String = ""
  var lastResponseText: String = ""
  var lastResponseSender: String = ""

  @ObservationIgnored private let client: BeeperAPIClient
  /// The prompt a Beeper voice message is recording under; nil when none is. Tracked: Settings
  /// shows "Send Recording" while it is set.
  private(set) var activeRecordingPromptID: UUID?
  @ObservationIgnored private var responseMonitorTasks: [Task<Void, Never>] = []
  @ObservationIgnored private var focusedResponseSessionID: UUID?
  @ObservationIgnored private var clipboardTask: Task<String?, Never>?
  private struct BeeperReplyTarget {
    let chatID: String
    let messageID: String
  }
  /// Per-window reply target: which chat + message a Beeper response window
  /// replies to (and threads onto) when you reply from it.
  @ObservationIgnored private var responseWindowTargets: [UUID: BeeperReplyTarget] = [:]
  /// Panels whose text composer currently holds a non-empty draft, pushed over from
  /// `HermesResponseWindowController`. See `hasResponseWindowDraft(sessionID:)`.
  @ObservationIgnored private var responseWindowDraftSessionIDs: Set<UUID> = []
  // ponytail: in-memory only; persist messages only if Beeper stops being the canonical inbox.
  @ObservationIgnored private var responseAccumulators: [String: BeeperResponseAccumulator] = [:]
  /// The response panel the recording voice message replies to, if any.
  @ObservationIgnored private(set) var responseWindowIDForActiveRecording: UUID?
  @ObservationIgnored private let clipboardMonitor = ClipboardContextMonitor(
    maximumRetentionWindow: HermesClipboardContextPolicy.maximumRetentionWindow,
    // Turned on in `init` only when an enabled integration takes clipboard context.
    startsEnabled: false
  )

  @ObservationIgnored weak var host: BeeperControllerHost?
  @ObservationIgnored private let history: HistoryStore

  init(client: BeeperAPIClient? = nil, history: HistoryStore) {
    self.client = client ?? BeeperAPIClient(
      accessTokenProvider: {
        KeychainService().getSecret(forKey: AppConfig.beeperAccessTokenAlias)
      }
    )
    self.history = history
    // Off (the default), neither starts anything: no monitor task and no pasteboard polling.
    // The clipboard monitor actor starts disabled, so only an enabled config needs the hop.
    if clipboardContextNeeded {
      updateClipboardMonitorEnabled()
    }
    refreshBeeperResponseMonitor()
  }

  deinit {
    responseMonitorTasks.forEach { $0.cancel() }
    clipboardTask?.cancel()
  }

  func sendResponseWindowTextReply(_ text: String, sessionID: UUID) {
    // ponytail: a response-window state and its Beeper reply target are created and destroyed
    // together, and that pairing is the only reason branching on the target alone is safe.
    // Branch on the target and guard the snapshot *inside* — never fold both into one
    // condition. The snapshot is display context; the target is the address. Losing the
    // former is not a reason to drop the reply silently.
    guard let target = responseWindowTargets[sessionID] else { return }
    guard let snapshot = responseWindowStates.first(where: { $0.id == sessionID }) else {
      // Log first: the assertion traps the process in debug, so a line after it never
      // runs there, and it is compiled out of release — leaving the drop untraceable.
      AppLog.dictation.error("Beeper target with no response-window state — reply dropped")
      assertionFailure("Beeper target with no response-window state — pairing invariant broken")
      return
    }
    Task {
      await submitBeeperTextReply(
        text,
        responseWindowID: sessionID,
        target: target,
        snapshot: snapshot
      )
    }
  }

  func activateHermesSession(_ sessionID: UUID) {
    focusedResponseSessionID = sessionID
  }

  func dismissHermesResponse(sessionID: UUID) {
    // Every explicit dismissal — header Close, ⌘W, Escape's dismiss branch, `windowWillClose`
    // — funnels here, so this is where the invariant belongs: while a voice reply is
    // recording, only cancelling that recording may release the panel. Teardown deletes
    // `responseWindowTargets[sessionID]` and the active-recording window ID, and the
    // transcription arriving a moment later resolves both as nil — sending with no
    // `replyToMessageID`, and with several chats configured possibly to the wrong chat.
    // Escape still cancels the recording first (`HermesEscapeResolver`), which is the exit.
    guard !isRecordingReplyPanel(sessionID: sessionID) else { return }
    if let target = responseWindowTargets[sessionID] {
      _ = takeBeeperResponses(chatID: target.chatID)
    }
    removeHermesResponseWindow(for: sessionID)
  }

  /// True while a Beeper voice message is recording.
  var isRecording: Bool {
    activeRecordingPromptID != nil
  }

  func saveBeeperAccessToken(_ value: String) {
    let kc = KeychainService()
    do {
      try kc.setSecret(value, forKey: AppConfig.beeperAccessTokenAlias)
      connectionStatus = "Beeper access token saved."
      connectionSucceeded = nil
      host?.beeperDidPostNotice("Beeper access token saved.")
    } catch {
      let message = "Could not save Beeper access token: \(error.localizedDescription)"
      connectionStatus = message
      connectionSucceeded = false
      host?.beeperDidPostNotice(message)
    }
  }

  func testBeeperConnection() async {
    connectionStatus = "Testing Beeper connection..."
    connectionSucceeded = nil
    do {
      try await client.checkConnection(settings: currentBeeperSettings())
      connectionStatus = "Beeper Desktop API reachable and token accepted."
      connectionSucceeded = true
      host?.beeperDidPostNotice(connectionStatus)
    } catch {
      connectionStatus = "Beeper connection failed: \(error.localizedDescription)"
      connectionSucceeded = false
      host?.beeperDidPostNotice(connectionStatus)
    }
  }


  private func currentBeeperSettings(chatID: String? = nil) -> BeeperSettings {
    BeeperSettings(
      baseURLString: baseURLString,
      chatID: chatID ?? defaultChatID,
      timeout: 20
    )
  }

  /// Ordered, de-duplicated, non-empty chat IDs from the configured chats.
  /// The first entry is the default target for new voice messages.
  var chatIDList: [String] { Self.dedupedChatIDs(chats) }

  static func dedupedChatIDs(_ chats: [BeeperChatEntry]) -> [String] {
    var seen = Set<String>()
    return chats
      .filter { $0.isEnabled }
      .map { $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .filter { seen.insert($0).inserted }
  }

  var defaultChatID: String { chatIDList.first ?? "" }

  var mutedBeeperChats: [(chatID: String, displayName: String, mutedUntil: Date)] {
    Self.mutedBeeperChats(from: chats, at: Date())
  }

  static func mutedBeeperChats(
    from chats: [BeeperChatEntry],
    at now: Date
  ) -> [(chatID: String, displayName: String, mutedUntil: Date)] {
    var seen = Set<String>()
    return chats.compactMap { chat in
      let chatID = chat.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !chatID.isEmpty,
            seen.insert(chatID).inserted,
            let mutedUntil = chat.mutedUntil,
            mutedUntil > now else { return nil }
      let alias = chat.alias.trimmingCharacters(in: .whitespacesAndNewlines)
      return (chatID, alias.isEmpty ? chatID : alias, mutedUntil)
    }
  }

  func muteBeeperChat(
    chatID rawChatID: String,
    duration: BeeperMuteDuration,
    now: Date = Date()
  ) {
    let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !chatID.isEmpty else { return }
    // Mute drops, never defers: anything held for this chat goes with it.
    responseAccumulators[chatID] = nil
    setBeeperMutedUntil(
      duration.deadline(from: now),
      chatID: chatID
    )
  }

  func muteBeeperResponse(
    sessionID: UUID,
    duration: BeeperMuteDuration,
    now: Date = Date()
  ) {
    guard let target = responseWindowTargets[sessionID] else { return }
    // Second boundary guard for the same invariant the disabled control enforces: the target
    // map is torn down with the window, so a mute that lands mid-recording would strand the
    // in-flight transcription with no reply target. The invariant must not rest on one
    // SwiftUI modifier.
    guard !isRecordingReplyPanel(sessionID: sessionID) else { return }
    muteBeeperChat(chatID: target.chatID, duration: duration, now: now)
    dismissBeeperResponseWindow(sessionID)
  }

  func unmuteBeeperChat(chatID rawChatID: String) {
    let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !chatID.isEmpty else { return }
    setBeeperMutedUntil(nil, chatID: chatID)
  }

  private func setBeeperMutedUntil(_ deadline: Date?, chatID: String) {
    var updated = chats
    var changed = false
    for index in updated.indices where
      updated[index].chatID.trimmingCharacters(in: .whitespacesAndNewlines) == chatID {
      guard updated[index].mutedUntil != deadline else { continue }
      // ponytail: deadline-only edits must not restart monitors; the didSet guard compares IDs.
      updated[index].mutedUntil = deadline
      changed = true
    }
    if changed {
      chats = updated
    }
  }

  private func appendBeeperResponses(_ messages: [BeeperMessage], chatID: String) {
    guard !messages.isEmpty else { return }
    if var accumulator = responseAccumulators[chatID] {
      accumulator.append(messages)
      responseAccumulators[chatID] = accumulator
    } else {
      responseAccumulators[chatID] = BeeperResponseAccumulator(messages: messages)
    }
  }

  private func takeBeeperResponses(chatID: String) -> BeeperResponseAccumulator? {
    responseAccumulators.removeValue(forKey: chatID)
  }

  private func completeSuccessfulBeeperReply(
    responseWindowID: UUID?,
    chatID: String?
  ) {
    dismissBeeperResponseWindow(responseWindowID)
    guard let chatID,
          beeperMutedUntil(chatID: chatID).map({ $0 > Date() }) != true,
          let pendingResponses = takeBeeperResponses(chatID: chatID) else { return }
    presentBeeperThread(pendingResponses.messages)
  }

  private func beeperMutedUntil(chatID: String) -> Date? {
    chats.first {
      $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) == chatID
    }?.mutedUntil
  }

  private func flushBeeperResponses(chatID: String) {
    guard let accumulator = responseAccumulators[chatID] else { return }
    if let sessionID = newestAttendingBeeperResponseWindowID(chatID: chatID),
       let state = responseWindowStates.first(where: { $0.id == sessionID }) {
      let isHoldingBody = hasResponseWindowDraft(sessionID: sessionID)
        || state.isRecordingReply
        || state.isSendingReply
      if isHoldingBody {
        responseWindowStates = HermesResponseWindowLifecycle.burstCoalesced(
          responseWindowStates,
          sessionID: sessionID,
          newerCount: accumulator.count
        )
        return
      }

      _ = takeBeeperResponses(chatID: chatID)
      coalesceBeeperResponse(
        accumulator.messages,
        into: sessionID
      )
      return
    }

    _ = takeBeeperResponses(chatID: chatID)
    AppLog.dictation.log(
      "Beeper response accumulator flushed chat=\(chatID, privacy: .public) count=\(accumulator.count, privacy: .public)"
    )
    presentBeeperThread(accumulator.messages)
  }

  /// The displayed body for a window holding one or more messages of the same chat.
  /// A single message keeps its rich HTML rendering; a thread of several renders each
  /// message's plain text separated by blank lines.
  // ponytail: multi-message threads flatten HTML to plain text; per-message rendering only if missed.
  static func beeperThreadBody(_ messages: [BeeperMessage]) -> (text: String, isHTML: Bool) {
    if messages.count == 1, let only = messages.first {
      return (only.richDisplayText, only.hasHTMLBody)
    }
    return (messages.map(\.displayText).joined(separator: "\n\n"), false)
  }

  private func newestAttendingBeeperResponseWindowID(chatID: String) -> UUID? {
    responseWindowStates.reversed().first {
      responseWindowTargets[$0.id]?.chatID == chatID && isAttending(sessionID: $0.id)
    }?.id
  }

  /// Appends a burst into the panel already showing this chat: the displayed body keeps the
  /// message the user was reading and the new ones join below it, and the reply target moves to
  /// the newest message.
  private func coalesceBeeperResponse(
    _ messages: [BeeperMessage],
    into sessionID: UUID
  ) {
    guard let latest = messages.last,
          let state = responseWindowStates.first(where: { $0.id == sessionID })
    else { return }
    let sender = latest.displaySender
    responseWindowTargets[sessionID] = BeeperReplyTarget(
      chatID: latest.chatID,
      messageID: latest.id
    )
    // Appending plain text into an HTML body would corrupt it, so an HTML body is
    // flattened to plain text the moment the window becomes a thread.
    let existing = state.isHTML
      ? BeeperMessageTextFormatter.displayText(from: state.text)
      : state.text
    let appended = messages.map(\.displayText).joined(separator: "\n\n")
    responseWindowStates = HermesResponseWindowLifecycle.burstCoalesced(
      responseWindowStates,
      sessionID: sessionID,
      title: sender == "Beeper" ? "Beeper" : "Beeper - \(sender)",
      text: existing.isEmpty ? appended : existing + "\n\n" + appended,
      isHTML: false,
      newerCount: 0
    )
    lastResponseText = latest.displayText
    lastResponseSender = sender
    isAwaitingResponse = false
    connectionStatus = "Beeper response received."
    connectionSucceeded = true
    host?.beeperDidPostNotice(connectionStatus)
    AppLog.dictation.log(
      "Beeper response coalesced chat=\(latest.chatID, privacy: .public) id=\(latest.id, privacy: .public)"
    )
  }

  /// `Open Beeper` on the status line. Plain app launch — a chat deep link is not worth
  /// hunting for, and the panel already carries the message that matters.
  func openBeeperApp() {
    guard let url = NSWorkspace.shared.urlForApplication(
      withBundleIdentifier: Self.beeperBundleIdentifier
    ) else {
      AppLog.dictation.warning("Open Beeper failed: app not installed")
      return
    }
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
  }

  private static let beeperBundleIdentifier = "com.automattic.beeper.desktop"

  private static let chatsKey = "beeper.chats"

  static func loadChats() -> [BeeperChatEntry] {
    let defaults = AppConfig.defaults
    if let data = defaults.data(forKey: chatsKey),
       let entries = try? JSONDecoder().decode([BeeperChatEntry].self, from: data) {
      return entries
    }
    // Migrate legacy newline/comma-separated chat IDs (no aliases yet).
    let legacy = defaults.string(forKey: "beeper.chat.id") ?? ""
    return parseBeeperChatIDs(legacy).map { BeeperChatEntry(chatID: $0) }
  }

  static func saveChats(_ chats: [BeeperChatEntry]) {
    guard let data = try? JSONEncoder().encode(chats) else { return }
    AppConfig.defaults.set(data, forKey: chatsKey)
  }

  static func parseBeeperChatIDs(_ raw: String) -> [String] {
    var seen = Set<String>()
    return raw
      .split(whereSeparator: { $0 == "\n" || $0 == "," })
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .filter { seen.insert($0).inserted }
  }

  /// The focused response window, but only when it's a Beeper window; else nil.
  /// Drives "reply to whatever window is on top" for the voice hotkey.
  private func focusedBeeperResponseWindowID() -> UUID? {
    guard let id = focusedResponseSessionID,
          responseWindowTargets[id] != nil else { return nil }
    return id
  }

  /// A voice message is about to record: claims its reply panel and starts capturing clipboard
  /// context. Logged with the prompt it records under.
  func prepareRecording(promptID: UUID) {
    isAwaitingResponse = false
    beginBeeperReplyRecordingLock()
    AppLog.dictation.log(
      "Beeper recording begin prompt=\(promptID.uuidString, privacy: .public) replyWindow=\(self.responseWindowIDForActiveRecording?.uuidString ?? "none", privacy: .public)"
    )
    prepareBeeperContextCapture()
  }

  /// The voice message is recording under `promptID`.
  func recordingStarted(promptID: UUID) {
    activeRecordingPromptID = promptID
    connectionStatus = "Recording Beeper message..."
    connectionSucceeded = nil
  }

  /// The voice message stopped recording and its transcript is about to be sent.
  func recordingEnded() {
    activeRecordingPromptID = nil
  }

  /// Claims the focused Beeper panel as the reply target for the recording that is starting, and
  /// marks it recording so the burst hold and Mute both see it.
  ///
  /// Split out of `beginBeeperRecording` unchanged so the regression can drive the real
  /// resolution — `focusedBeeperResponseWindowID` and this field — without audio hardware. The
  /// stranded-target bug lived in the seam between this and `submitBeeperTurn`, so a test that
  /// sets the state by hand cannot see it.
  func beginBeeperReplyRecordingLock() {
    responseWindowIDForActiveRecording = focusedBeeperResponseWindowID()
    guard let responseWindowID = responseWindowIDForActiveRecording else { return }
    responseWindowStates = HermesResponseWindowLifecycle.replyRecordingStarted(
      responseWindowStates,
      sessionID: responseWindowID
    )
  }

  func submitBeeperTurn(
    _ turn: DictationController.TranscriptionOnlyResult,
    responseWindowID: UUID? = nil,
    recordHistory: Bool = true
  ) async {
    let rawTranscript = turn.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rawTranscript.isEmpty else {
      clearActiveRecording(cancelContext: true)
      connectionStatus = BeeperClientError.emptyInput.localizedDescription
      connectionSucceeded = false
      host?.beeperDidPostNotice(connectionStatus)
      return
    }
    // Beeper can be switched off while ASR runs; the turn is dropped, never sent.
    guard isEnabled else {
      clearActiveRecording(cancelContext: true)
      reportBeeperTurnDroppedWhileDisabled()
      return
    }

    let responseWindowIDToDismiss = responseWindowID
      ?? responseWindowIDForActiveRecording
    let replyTarget = responseWindowIDToDismiss.flatMap { responseWindowTargets[$0] }
    if let responseWindowIDToDismiss {
      responseWindowStates = HermesResponseWindowLifecycle.replySendStarted(
        responseWindowStates,
        sessionID: responseWindowIDToDismiss
      )
      responseWindowStates = HermesResponseWindowLifecycle.replyRecordingCancelled(
        responseWindowStates,
        sessionID: responseWindowIDToDismiss
      )
    }

    isSending = true
    connectionStatus = "Sending to Beeper..."
    connectionSucceeded = nil
    defer {
      isSending = false
      if let responseWindowIDToDismiss {
        responseWindowStates = HermesResponseWindowLifecycle.replySendFinished(
          responseWindowStates,
          sessionID: responseWindowIDToDismiss
        )
      }
    }

    do {
      let clipboardText = await consumeBeeperClipboardContext()
      let transcript = await host?.postProcessBeeperTranscriptIfNeeded(rawTranscript, turn: turn)
        ?? rawTranscript
      let outboundText = HermesClipboardContextPolicy.enrichedInputText(
        input: transcript,
        clipboardText: clipboardText
      )
      // Clipboard and LLM cleanup above can take seconds; Beeper may have been turned off since.
      guard isEnabled else {
        responseWindowIDForActiveRecording = nil
        reportBeeperTurnDroppedWhileDisabled()
        return
      }
      let settings = currentBeeperSettings(chatID: replyTarget?.chatID)
      if responseMonitoringEnabled {
        ensureBeeperResponseMonitorRunning()
      }
      let start = Date()
      AppLog.dictation.log(
        "Beeper send starting chars=\(outboundText.count, privacy: .public) chat=\(settings.normalizedChatID, privacy: .public) dismissWindow=\(responseWindowIDToDismiss?.uuidString ?? "none", privacy: .public)"
      )
      let response = try await client.send(
        text: outboundText,
        replyToMessageID: replyTarget?.messageID,
        settings: settings
      )
      let sendSeconds = Date().timeIntervalSince(start)

      completeSuccessfulBeeperReply(
        responseWindowID: responseWindowIDToDismiss,
        chatID: replyTarget?.chatID
      )
      responseWindowIDForActiveRecording = nil
      lastSentText = outboundText
      AppLog.dictation.log(
        "Beeper send succeeded pending=\(response.pendingMessageID, privacy: .public)"
      )
      connectionStatus = responseMonitoringEnabled
        ? "Sent to Beeper. Watching for response..."
        : "Sent to Beeper."
      connectionSucceeded = true
      host?.beeperDidPostNotice(connectionStatus)

      if recordHistory {
        await history.append(
          fileURL: turn.fileURL,
          appName: turn.appName,
          bundleID: turn.bundleID,
          transcript: transcript,
          output: "",
          screenContext: nil,
          screenContextMethod: nil,
          screenImage: nil,
          selectedText: turn.selectedText,
          activeTextField: turn.activeTextField,
          llmSystemMessage: nil,
          llmUserMessage: outboundText,
          transcriptionModel: turn.transcriptionModel,
          llmModel: "Beeper Desktop API",
          transcriptionSeconds: turn.transcriptionSeconds,
          llmSeconds: sendSeconds,
          totalSeconds: turn.totalSeconds + sendSeconds
        )
      }
    } catch {
      AppLog.dictation.error("Beeper send failed: \(error.localizedDescription, privacy: .public)")
      responseWindowIDForActiveRecording = nil
      connectionStatus = "Beeper send failed: \(error.localizedDescription)"
      connectionSucceeded = false
      host?.beeperDidPostNotice(connectionStatus)
    }
  }

  private func reportBeeperTurnDroppedWhileDisabled() {
    AppLog.dictation.log("Beeper turn dropped: Beeper was disabled before send")
    connectionStatus = "Beeper is off. The dictation was not sent."
    connectionSucceeded = false
    host?.beeperDidPostNotice(connectionStatus)
  }

  private func submitBeeperTextReply(_ text: String,
                                     responseWindowID: UUID,
                                     target: BeeperReplyTarget,
                                     snapshot: HermesResponseWindowState) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    guard isEnabled else {
      connectionStatus = "Enable Beeper before sending a text reply."
      connectionSucceeded = false
      host?.beeperDidPostNotice(connectionStatus)
      reportBeeperReplyFailure(
        HermesReplyFailureCopy.beeperDisabled,
        responseWindowID: responseWindowID,
        target: target,
        snapshot: snapshot,
        preservedText: trimmed
      )
      return
    }
    // Request guard. Read and set in the same synchronous run before the first `await`: both
    // this and the caller are @MainActor, so two queued Tasks cannot interleave and the second
    // sees `true`. Not `isSending` — that one is app-global, so with two concurrent sends
    // the first `defer` clears it while the second is still in flight.
    guard responseWindowStates.first(where: { $0.id == responseWindowID })?
      .isSendingReply != true else { return }
    responseWindowStates = HermesResponseWindowLifecycle.replySendStarted(
      responseWindowStates,
      sessionID: responseWindowID
    )

    isSending = true
    connectionStatus = "Sending to Beeper..."
    connectionSucceeded = nil
    defer {
      isSending = false
      responseWindowStates = HermesResponseWindowLifecycle.replySendFinished(
        responseWindowStates,
        sessionID: responseWindowID
      )
    }

    do {
      let settings = currentBeeperSettings(chatID: target.chatID)
      if responseMonitoringEnabled {
        ensureBeeperResponseMonitorRunning()
      }

      _ = try await client.send(
        text: trimmed,
        replyToMessageID: target.messageID,
        settings: settings
      )

      completeSuccessfulBeeperReply(
        responseWindowID: responseWindowID,
        chatID: target.chatID
      )
      lastSentText = trimmed
      connectionStatus = responseMonitoringEnabled
        ? "Sent to Beeper. Watching for response..."
        : "Sent to Beeper."
      connectionSucceeded = true
      host?.beeperDidPostNotice(connectionStatus)

      await history.append(
        fileURL: nil,
        appName: "Beeper",
        bundleID: nil,
        transcript: trimmed,
        output: "",
        screenContext: nil,
        screenContextMethod: nil,
        screenImage: nil,
        selectedText: nil,
        activeTextField: nil,
        llmSystemMessage: nil,
        llmUserMessage: trimmed,
        transcriptionModel: nil,
        llmModel: "Beeper Desktop API",
        transcriptionSeconds: nil,
        llmSeconds: nil,
        totalSeconds: nil
      )
    } catch {
      connectionStatus = "Beeper text reply failed: \(error.localizedDescription)"
      connectionSucceeded = false
      host?.beeperDidPostNotice(connectionStatus)
      reportBeeperReplyFailure(
        HermesReplyFailureCopy.beeperSendFailed,
        responseWindowID: responseWindowID,
        target: target,
        snapshot: snapshot,
        preservedText: trimmed
      )
    }
  }

  /// Two paths, one write. The panel usually survives the send, so the common path mutates in
  /// place. If the user dismissed it mid-flight the state is gone, and the snapshot is the only thing
  /// that can rebuild it — `BeeperReplyTarget` is two IDs, with no title, body or `isHTML`.
  ///
  /// Restoring the target is not bookkeeping. Without it, Retry finds no Beeper target and the
  /// reply is dropped, triggered by the recovery gesture. Same operation as the append, always.
  ///
  /// `isSendingReply` goes false explicitly on both paths: a snapshot taken after the flag was
  /// set would re-present a panel with its editor, Send and Cancel disabled forever.
  private func reportBeeperReplyFailure(_ copy: String,
                                        responseWindowID: UUID,
                                        target: BeeperReplyTarget,
                                        snapshot: HermesResponseWindowState,
                                        preservedText: String) {
    if responseWindowStates.contains(where: { $0.id == responseWindowID }) {
      responseWindowStates = HermesResponseWindowLifecycle.replySendFailed(
        responseWindowStates,
        sessionID: responseWindowID,
        failure: copy
      )
      return
    }
    responseWindowTargets[responseWindowID] = target
    responseWindowStates.append(
      HermesResponseWindowLifecycle.replyRepresented(
        snapshot,
        failure: copy,
        preservedText: preservedText
      )
    )
  }

  /// Cancel discards the draft, so the line describing it goes too. Hide Text does not call this.
  func clearResponseWindowReplyFailure(sessionID: UUID) {
    responseWindowStates = HermesResponseWindowLifecycle.replyFailureCleared(
      responseWindowStates,
      sessionID: sessionID
    )
  }

  private func refreshBeeperResponseMonitor() {
    responseMonitorTasks.forEach { $0.cancel() }
    responseMonitorTasks = []
    isAwaitingResponse = false
    let chatIDs = chatIDList
    let monitoredChatIDs = Set(chatIDs)
    responseAccumulators = responseAccumulators.filter {
      monitoredChatIDs.contains($0.key)
    }
    guard isEnabled, responseMonitoringEnabled else { return }
    guard !chatIDs.isEmpty else { return }

    // Long-lived: started without iCloud-sync remote-apply provenance, so its own later
    // writes (e.g. clearing an expired mute) count as this Mac's edits.
    responseMonitorTasks = SettingsSyncProvenance.withoutRemoteApply {
      chatIDs.map { chatID in
        let settings = currentBeeperSettings(chatID: chatID)
        return Task { [weak self] in
          await Self.monitorConfiguredBeeperChat(settings: settings) { self }
        }
      }
    }
  }

  private func ensureBeeperResponseMonitorRunning() {
    guard responseMonitorTasks.isEmpty else { return }
    refreshBeeperResponseMonitor()
  }

  /// Ambient poll loop. Holds the controller only through `owner()` for one call at a time and
  /// never across `Task.sleep`, so dropping the last owner lets `deinit` run and cancel the task.
  private static func monitorConfiguredBeeperChat(
    settings: BeeperSettings,
    owner: () -> BeeperController?
  ) async {
    guard let start = await owner()?.startAmbientMonitor(settings: settings) else { return }
    var cursor = start.cursor
    var seenMessageIDs = start.seenMessageIDs

    while !Task.isCancelled {
      let cycleStartedAt = Date()
      guard let pollResult = await owner()?.pollConfiguredBeeperChatOnce(
        settings: settings,
        baselineDate: start.baselineDate,
        cursor: cursor,
        seenMessageIDs: seenMessageIDs
      ) else { return }
      cursor = pollResult.cursor
      seenMessageIDs = pollResult.seenMessageIDs
      let remainingInterval = start.interval - Date().timeIntervalSince(cycleStartedAt)
      if remainingInterval > 0 {
        try? await Task.sleep(nanoseconds: UInt64(remainingInterval * 1_000_000_000))
      }
    }
  }

  private func startAmbientMonitor(settings: BeeperSettings) async
    -> (interval: Double, baselineDate: Date, cursor: String?, seenMessageIDs: Set<String>) {
    let interval = Self.clampedBeeperPollingInterval(responsePollingIntervalSeconds)
    let baselineDate = Date()
    var cursor: String?
    var seenMessageIDs = Set<String>()

    do {
      let page = try await client.listMessages(settings: settings)
      cursor = page.newestCursor
      page.items.forEach { seenMessageIDs.insert($0.id) }
      AppLog.dictation.log(
        "Beeper ambient monitor started chat=\(settings.normalizedChatID, privacy: .public)"
      )
    } catch {
      AppLog.dictation.error(
        "Beeper ambient monitor baseline failed: \(error.localizedDescription, privacy: .public)"
      )
    }
    return (interval, baselineDate, cursor, seenMessageIDs)
  }

  private func pollConfiguredBeeperChatOnce(settings: BeeperSettings,
                                            baselineDate: Date,
                                            cursor: String?,
                                            seenMessageIDs: Set<String>)
    async -> (cursor: String?, seenMessageIDs: Set<String>) {
    var nextCursor = cursor
    var nextSeenMessageIDs = seenMessageIDs
    let hadCursor = cursor != nil
    do {
      let page = try await client.listMessages(
        settings: settings,
        cursor: nextCursor,
        direction: cursor == nil ? nil : .after
      )
      if let newestCursor = page.newestCursor {
        nextCursor = newestCursor
      }

      let candidates = Self.beeperPollCandidates(
        page: page.items,
        seenMessageIDs: nextSeenMessageIDs,
        baselineDate: baselineDate,
        hadCursor: hadCursor
      )

      page.items.forEach { nextSeenMessageIDs.insert($0.id) }

      showBeeperResponses(candidates, chatID: settings.normalizedChatID)
    } catch {
      AppLog.dictation.error(
        "Beeper ambient poll failed: \(error.localizedDescription, privacy: .public)"
      )
    }
    return (nextCursor, nextSeenMessageIDs)
  }

  /// The unseen incoming messages on a polled page, oldest first. Pure over the page
  /// so burst ordering is testable without a live Beeper.
  /// Before a cursor exists the baseline drops backfill from the first page; after that
  /// the cursor already scopes the page to new messages.
  static func beeperPollCandidates(page: [BeeperMessage],
                                   seenMessageIDs: Set<String>,
                                   baselineDate: Date,
                                   hadCursor: Bool) -> [BeeperMessage] {
    page
      .filter { !seenMessageIDs.contains($0.id) }
      .filter { message in
        if hadCursor { return true }
        guard let timestamp = message.timestamp else { return false }
        return timestamp.isOnOrAfter(baselineDate)
      }
      .filter(\.isIncomingText)
      .sorted(by: sortBeeperMessagesAscending)
  }

  /// The candidates the keyword filter would let through, oldest first. Both the pick and
  /// the burst count come off this one array: skipping past filtered messages stops one
  /// filtered word at the end of a burst suppressing the whole page, and counting only
  /// survivors keeps a deliberately filtered message out of the "pending" number.
  /// `showBeeperResponse` re-checks the winner — it stays the authoritative gate.
  static func unfilteredBeeperCandidates(_ candidates: [BeeperMessage],
                                         keywords: String) -> [BeeperMessage] {
    candidates.filter { !beeperResponseIsFiltered($0.displayText, keywords: keywords) }
  }

  /// Splits the user's filter setting into normalized, lowercased terms.
  static func beeperResponseFilterTerms(_ raw: String) -> [String] {
    raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
  }

  /// True when an incoming reply matches any filter term (case-insensitive substring),
  /// meaning it's an intermediate tool-call notice that should not open a window.
  static func beeperResponseIsFiltered(_ text: String, keywords raw: String) -> Bool {
    let terms = beeperResponseFilterTerms(raw)
    guard !terms.isEmpty else { return false }
    let haystack = text.lowercased()
    return terms.contains { haystack.contains($0) }
  }

  /// True when the frontmost app is a chat client (Telegram or Beeper), matched
  /// loosely by bundle id or name so the various Telegram/Beeper builds all count.
  static func isChatAppFrontmost() -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication else { return false }
    let id = (app.bundleIdentifier ?? "").lowercased()
    let name = (app.localizedName ?? "").lowercased()
    return ["telegram", "beeper"].contains { id.contains($0) || name.contains($0) }
  }

  /// Presentation entry point for one poll's worth of new messages.
  func showBeeperResponses(_ candidates: [BeeperMessage], chatID: String) {
    let surviving = Self.unfilteredBeeperCandidates(
      candidates,
      keywords: responseFilterKeywords
    )
    guard !surviving.isEmpty else { return }
    // Mute is a drop, not a hold: nothing is accumulated and nothing resurfaces later.
    if let deadline = beeperMutedUntil(chatID: chatID), deadline > Date() {
      AppLog.dictation.log(
        "Beeper responses dropped by mute chat=\(chatID, privacy: .public) count=\(surviving.count, privacy: .public)"
      )
      return
    }
    appendBeeperResponses(surviving, chatID: chatID)
    AppLog.dictation.log(
      "Beeper ambient monitor received chat=\(chatID, privacy: .public) count=\(surviving.count, privacy: .public)"
    )
    flushBeeperResponses(chatID: chatID)
  }

  func showBeeperResponse(_ message: BeeperMessage) {
    presentBeeperThread([message])
  }

  /// Opens a fresh response window carrying one or more messages of the same chat, replying
  /// to the newest.
  private func presentBeeperThread(_ messages: [BeeperMessage]) {
    guard let message = messages.last else { return }
    let text = message.displayText
    guard !Self.beeperResponseIsFiltered(text, keywords: responseFilterKeywords) else {
      AppLog.dictation.log(
        "Beeper response suppressed by keyword filter id=\(message.id, privacy: .public)"
      )
      return
    }
    let sender = message.displaySender
    if suppressWhenChatAppFrontmost, Self.isChatAppFrontmost() {
      lastResponseText = text
      lastResponseSender = sender
      isAwaitingResponse = false
      AppLog.dictation.log(
        "Beeper response window suppressed (chat app frontmost) id=\(message.id, privacy: .public)"
      )
      return
    }
    let responseWindowID = UUID()
    lastResponseText = text
    lastResponseSender = sender
    isAwaitingResponse = false
    connectionStatus = "Beeper response received."
    connectionSucceeded = true
    host?.beeperDidPostNotice(connectionStatus)
    responseWindowTargets[responseWindowID] = BeeperReplyTarget(
      chatID: message.chatID,
      messageID: message.id
    )
    let body = Self.beeperThreadBody(messages)
    upsertHermesResponseWindow(
      sessionID: responseWindowID,
      source: .beeper,
      title: sender == "Beeper" ? "Beeper" : "Beeper - \(sender)",
      text: body.text,
      isHTML: body.isHTML,
      isError: false,
      supportsReply: false,
      supportsTextReply: true,
      beeperChatID: message.chatID
    )
  }

  private func upsertHermesResponseWindow(sessionID: UUID,
                      source: HermesResponseSource,
                      title: String,
                      text: String,
                      isHTML: Bool = false,
                      isError: Bool,
                      supportsReply: Bool = true,
                      supportsTextReply: Bool? = nil,
                      beeperChatID: String? = nil) {
    let state = HermesResponseWindowState(
      id: sessionID,
      source: source,
      title: title,
      text: text,
      isHTML: isHTML,
      isError: isError,
      supportsReply: supportsReply,
      supportsTextReply: supportsTextReply,
      beeperChatID: beeperChatID
    )
    if let index = responseWindowStates.firstIndex(where: { $0.id == sessionID }) {
      responseWindowStates[index] = state
    } else {
      responseWindowStates.append(state)
    }
    focusedResponseSessionID = sessionID
  }

  /// True when `sessionID` still has a panel on screen, so a burst can be folded into it
  /// instead of opening a second one. `responseWindowStates` is the record of that: the
  /// controller creates a panel for every state it publishes and every teardown path
  /// (Close, Escape, `windowWillClose`) removes the state before the panel goes.
  // A minimized panel counts as attending, so a burst folds into it rather than opening a second
  // panel for the same chat — one panel, one reply target. It does not stay hidden: the fold
  // bumps `burstArrivals`, and the controller restores and fronts that panel on the change
  // (`HermesResponseWindowLifecycle.burstRestoreSessionIDs`). The bubble carries no count, so
  // absorbing without restoring would mutate the body and the reply target behind an unchanged
  // bubble — the mis-target class this contract exists to prevent.
  func isAttending(sessionID: UUID) -> Bool {
    responseWindowStates.contains { $0.id == sessionID }
  }

  /// True while this panel holds a voice reply that is still recording. The one reader for the
  /// two guards that protect the locked reply target — Mute and dismissal — so they cannot
  /// drift apart. Deliberately not `isSendingReply`: by send time the target is committed, and
  /// muting or closing during send is required behaviour.
  private func isRecordingReplyPanel(sessionID: UUID) -> Bool {
    responseWindowStates.first { $0.id == sessionID }?.isRecordingReply ?? false
  }

  /// True while this panel's text composer holds something the user typed. The draft itself lives in
  /// `HermesResponseWindowController`; only this bit crosses over, pushed on the
  /// empty↔non-empty transition. Read it before overwriting a displayed body — replacing the
  /// message someone is halfway through answering is the one burst update that is never safe.
  func hasResponseWindowDraft(sessionID: UUID) -> Bool {
    responseWindowDraftSessionIDs.contains(sessionID)
  }

  /// Controller → view model. Not `@Published`: nothing renders off this, and republishing on a
  /// composer edit would re-render every open panel.
  func setResponseWindowHasDraft(sessionID: UUID, hasDraft: Bool) {
    let hadDraft = responseWindowDraftSessionIDs.contains(sessionID)
    if hasDraft {
      responseWindowDraftSessionIDs.insert(sessionID)
    } else {
      responseWindowDraftSessionIDs.remove(sessionID)
    }
    if hadDraft,
       !hasDraft,
       let chatID = responseWindowTargets[sessionID]?.chatID {
      flushBeeperResponses(chatID: chatID)
    }
  }

  private func removeHermesResponseWindow(for sessionID: UUID) {
    responseWindowStates.removeAll { $0.id == sessionID }
    responseWindowTargets[sessionID] = nil
    responseWindowDraftSessionIDs.remove(sessionID)
    if responseWindowIDForActiveRecording == sessionID {
      responseWindowIDForActiveRecording = nil
    }
    if focusedResponseSessionID == sessionID {
      focusedResponseSessionID = responseWindowStates.last?.id
    }
  }

  private func dismissBeeperResponseWindow(_ windowID: UUID?) {
    guard let windowID else {
      AppLog.dictation.log("Beeper response window dismiss skipped: no window id")
      return
    }
    AppLog.dictation.log(
      "Beeper response window dismiss id=\(windowID.uuidString, privacy: .public)"
    )
    removeHermesResponseWindow(for: windowID)
  }

  /// Beeper takes clipboard context when enabled, so the pasteboard is watched; otherwise
  /// nothing polls it.
  private var clipboardContextNeeded: Bool {
    isEnabled && clipboardContextEnabled
  }

  private func updateClipboardMonitorEnabled() {
    let enabled = clipboardContextNeeded
    Task { await clipboardMonitor.setMonitoringEnabled(enabled) }
  }

  private func prepareBeeperContextCapture() {
    cancelBeeperContextCapture()
    guard clipboardContextEnabled else { return }
    let recordingStartedAt = Date()
    let clipboardMonitor = clipboardMonitor
    let pasteboardChangeCount = Self.currentPasteboardChangeCount()
    let retentionWindow = HermesClipboardContextPolicy.clampedRetentionWindow(
      clipboardTimeoutSeconds
    )
    clipboardTask = Task.detached(priority: .userInitiated) {
      await BeeperController.captureHermesClipboardContext(
        recordingStartedAt: recordingStartedAt,
        pasteboardChangeCount: pasteboardChangeCount,
        retentionWindow: retentionWindow,
        clipboardMonitor: clipboardMonitor
      )
    }
  }

  private func consumeBeeperClipboardContext() async -> String? {
    let task = clipboardTask
    clipboardTask = nil
    return await task?.value
  }

  private func cancelBeeperContextCapture() {
    clipboardTask?.cancel()
    clipboardTask = nil
  }

  /// Ends the voice message's recording state without sending it: the reply panel stops showing
  /// the recording, and responses held back for its chat surface.
  func clearActiveRecording(cancelContext: Bool = false) {
    activeRecordingPromptID = nil
    let responseWindowID = responseWindowIDForActiveRecording
    let chatID = responseWindowID.flatMap { responseWindowTargets[$0]?.chatID }
    responseWindowIDForActiveRecording = nil
    if let responseWindowID {
      responseWindowStates = HermesResponseWindowLifecycle.replyRecordingCancelled(
        responseWindowStates,
        sessionID: responseWindowID
      )
    }
    if cancelContext {
      cancelBeeperContextCapture()
    }
    if let chatID,
       beeperMutedUntil(chatID: chatID).map({ $0 > Date() }) != true {
      flushBeeperResponses(chatID: chatID)
    }
  }

  private nonisolated static func captureHermesClipboardContext(
    recordingStartedAt: Date,
    pasteboardChangeCount: Int,
    retentionWindow: TimeInterval,
    clipboardMonitor: ClipboardContextMonitor
  ) async -> String? {
    await clipboardMonitor.refreshSnapshot(
      capturedAt: recordingStartedAt,
      matchingChangeCount: pasteboardChangeCount
    )
    let snapshot = await clipboardMonitor.peekClipboardSnapshotIfRecent(
      referenceDate: recordingStartedAt,
      window: retentionWindow
    )
    let normalized = HermesClipboardContextPolicy.contextText(
      snapshot?.text,
      copiedAt: snapshot?.copiedAt ?? recordingStartedAt,
      recordingStartedAt: recordingStartedAt,
      retentionWindow: retentionWindow
    )
    if normalized != nil {
      AppLog.dictation.log("Beeper clipboard context captured")
    } else {
      AppLog.dictation.log("Beeper clipboard context skipped because copied text was stale or unavailable")
    }
    return normalized
  }

  private static func currentPasteboardChangeCount() -> Int {
    do {
      let result = try ObjCExceptionHandler.catchException {
        NSPasteboard.general.changeCount as NSNumber
      }
      return (result as? NSNumber)?.intValue ?? -1
    } catch {
      AppLog.dictation.warning("Beeper clipboard change count unavailable")
      return -1
    }
  }

  private static func clampedBeeperPollingInterval(_ value: Double) -> Double {
    max(2, min(60, value))
  }

  private static func sortBeeperMessagesAscending(
    _ lhs: BeeperMessage,
    _ rhs: BeeperMessage
  ) -> Bool {
    if let leftDate = lhs.timestamp, let rightDate = rhs.timestamp, leftDate != rightDate {
      return leftDate < rightDate
    }
    if let leftSort = lhs.sortKey, let rightSort = rhs.sortKey, leftSort != rightSort {
      return leftSort < rightSort
    }
    return lhs.id < rhs.id
  }

  static func loadSelection() -> HotkeyManager.Selection? {
    guard let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.beeperSelection) else {
      return nil
    }
    return HotkeyManager.Selection(rawValue: raw)
  }

  private func persistSelection() {
    if let selection {
      AppConfig.defaults.set(selection.rawValue, forKey: SimpleDefaultsKey.beeperSelection)
    } else {
      AppConfig.defaults.removeObject(forKey: SimpleDefaultsKey.beeperSelection)
    }
  }
}
