import Foundation
import AppKit
import Combine

/// Streams one Ask answer. Production uses the meeting-notes model through OpenRouter or the
/// Vercel AI Gateway; tests use a stub.
protocol MeetingAskStreamingClient: Sendable {
  func streamAnswer(_ request: MeetingAskRequest) -> AsyncThrowingStream<String, Error>
}

/// The app's existing LLM route: same model setting, endpoint and Keychain key as meeting notes.
struct MeetingAskOpenRouterClient: MeetingAskStreamingClient {
  static let timeout: TimeInterval = 90
  static let temperature = 0.2

  func streamAnswer(_ request: MeetingAskRequest) -> AsyncThrowingStream<String, Error> {
    let route = AppConfig.llmRoute(for: request.model)
    let client = OpenRouterHTTPClient(apiKeyProvider: {
      KeychainService().getSecret(forKey: route.keyAlias)
    })
    let options = OpenRouterLLMProvider.gatewayRequestOptions(
      endpoint: route.endpoint,
      routingPref: AppConfig.defaults.string(forKey: "llm.openrouter.routing") ?? "latency",
      reasoningMode: .omit
    )
    let body = OpenRouterHTTPClient.ChatRequest(
      model: route.requestModel,
      messages: request.messages.map { .init(role: $0.role, text: $0.content, attachment: nil) },
      temperature: Self.temperature,
      provider: options.provider,
      reasoning: options.reasoning
    )
    return client.streamChat(to: route.endpoint, body: body, timeout: Self.timeout)
  }
}

extension Notification.Name {
  /// Posted after an LLM API key (OpenRouter or Vercel AI Gateway) is saved.
  static let llmCredentialsDidChange = Notification.Name("WonderWhisper.llmCredentialsDidChange")
}

/// Everything prepared off the main actor for one question.
struct MeetingAskPreparedQuestion: Sendable {
  let request: MeetingAskRequest
  let notes: [MeetingAskNoteExcerpt]?
  let notesWarning: String?
  let transcript: MeetingAskTranscriptContext
}

enum MeetingAskPreparation {
  static func prepare(
    session: MeetingSession,
    livePreviews: [MeetingAudioSource: String],
    history: [MeetingAskTurn],
    question: String,
    model: String,
    vault: MeetingAskNoteSearching?,
    budget: MeetingAskBudget = .standard
  ) -> MeetingAskPreparedQuestion {
    let context = MeetingAskContextBuilder.meetingContext(
      session: session,
      livePreviews: livePreviews,
      budget: budget
    )
    var notes: [MeetingAskNoteExcerpt]?
    var warning: String?
    if let vault {
      do {
        notes = try vault.search(
          question: question,
          followUpTo: history.last?.question,
          contextTerms: [session.title] + session.attendees
        )
      } catch {
        notes = nil
        warning = "Your Obsidian notes could not be read, so this answer uses the transcript only."
      }
    }
    let request = MeetingAskRequestBuilder.build(
      model: model,
      meetingContext: context.text,
      notes: notes,
      history: history,
      question: question,
      budget: budget
    )
    return MeetingAskPreparedQuestion(
      request: request,
      notes: notes,
      notesWarning: warning,
      transcript: context.transcript
    )
  }
}

/// The Ask tab's chat for the active meeting.
///
/// Deliberately separate from `MeetingCoordinator`: answer text streams into this object only,
/// so the transcript tab (which observes the coordinator) is not redrawn per token, and capture
/// and transcription never wait on it. Context is built and the vault is searched off the main
/// actor. Finished turns are handed to the coordinator to be saved with the meeting.
@MainActor
final class MeetingAskController: ObservableObject {
  enum Phase: Equatable {
    case searchingNotes
    case thinking
    case streaming
    case failed(String)
  }

  struct PendingTurn: Equatable, Identifiable {
    let id: UUID
    let question: String
    var answer: String
    var phase: Phase
    let searchedNotes: Bool
    var notesWarning: String?
  }

  enum ProviderStatus: Equatable {
    case ready(model: String)
    case missing(model: String, keyName: String)
  }

  struct Environment {
    var activeSession: @MainActor () -> MeetingSession?
    var livePreviews: @MainActor () -> [MeetingAudioSource: String]
    var model: @MainActor () -> String
    var hasKey: (String) -> Bool
    var vaultRootPath: @MainActor () -> String?
    var meetingFolderPath: @MainActor () -> String?
    var makeVault: (String, String?) -> MeetingAskNoteSearching?
    var client: MeetingAskStreamingClient
    var recordTurn: @MainActor (MeetingAskTurn, UUID) -> Void
    var defaults: UserDefaults
    var flushInterval: TimeInterval = 0.06
    var notificationCenter: NotificationCenter = .default
  }

  @Published private(set) var sessionID: UUID?
  @Published private(set) var turns: [MeetingAskTurn] = []
  @Published private(set) var pending: PendingTurn?
  @Published var draft = ""
  @Published private(set) var vaultRootPath: String?
  @Published private(set) var providerStatus: ProviderStatus
  @Published var searchNotes: Bool {
    didSet { MeetingAskPreferences.setSearchNotes(searchNotes, defaults: environment.defaults) }
  }

  var isBusy: Bool {
    guard let pending else { return false }
    if case .failed = pending.phase { return false }
    return true
  }

  /// The switch is usable only with a folder configured; with none it shows off.
  var notesAvailable: Bool { vaultRootPath != nil }
  var notesSearchActive: Bool { notesAvailable && searchNotes }

  private let environment: Environment
  private var task: Task<Void, Never>?
  private var cancellables: Set<AnyCancellable> = []

  init(environment: Environment) {
    self.environment = environment
    self.searchNotes = MeetingAskPreferences.searchNotes(defaults: environment.defaults)
    let model = environment.model()
    self.providerStatus = Self.status(model: model, hasKey: environment.hasKey)
    self.vaultRootPath = environment.vaultRootPath()
    // A key saved in Settings makes the tab ready without reopening it.
    environment.notificationCenter.publisher(for: .llmCredentialsDidChange)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.refreshProviderStatus() }
      .store(in: &cancellables)
  }

  convenience init(coordinator: MeetingCoordinator) {
    self.init(environment: Environment(
      activeSession: { [weak coordinator] in coordinator?.activeSession },
      livePreviews: { [weak coordinator] in coordinator?.liveTranscriptPreviews ?? [:] },
      model: { [weak coordinator] in coordinator?.noteModel ?? "" },
      hasKey: { model in
        KeychainService().getSecret(forKey: AppConfig.llmRoute(for: model).keyAlias) != nil
      },
      vaultRootPath: { [weak coordinator] in coordinator?.obsidianVaultPath },
      meetingFolderPath: { [weak coordinator] in coordinator?.effectiveObsidianExportFolderPath },
      makeVault: { root, meetingFolder in
        try? MeetingAskVault(rootPath: root, meetingFolderPath: meetingFolder)
      },
      client: MeetingAskOpenRouterClient(),
      recordTurn: { [weak coordinator] turn, sessionID in
        coordinator?.recordAskTurn(turn, for: sessionID)
      },
      defaults: AppConfig.defaults
    ))
    coordinator.$activeSessionID
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self, weak coordinator] _ in
        self?.load(coordinator?.activeSession)
      }
      .store(in: &cancellables)
    coordinator.$isStopping
      .filter { $0 }
      .sink { [weak self] _ in self?.stop() }
      .store(in: &cancellables)
    coordinator.$obsidianVaultPath
      .receive(on: DispatchQueue.main)
      .sink { [weak self] path in self?.vaultRootPath = path }
      .store(in: &cancellables)
    coordinator.$noteModel
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.refreshProviderStatus() }
      .store(in: &cancellables)
    // Also re-check when the app or a window comes forward (for example after closing
    // Settings), in case a key changed some other way.
    Publishers.Merge(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
      NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
    )
    .receive(on: DispatchQueue.main)
    .sink { [weak self] _ in
      guard let self, case .missing = self.providerStatus else { return }
      self.refreshProviderStatus()
    }
    .store(in: &cancellables)
  }

  private static func status(model: String, hasKey: (String) -> Bool) -> ProviderStatus {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let keyName = trimmed.hasPrefix(AppConfig.vercelModelPrefix)
      ? "Vercel AI Gateway" : "OpenRouter"
    guard !trimmed.isEmpty, hasKey(trimmed) else {
      return .missing(model: trimmed, keyName: keyName)
    }
    return .ready(model: trimmed)
  }

  /// Re-checks the model and key, e.g. when the tab appears after a Settings change.
  func refreshProviderStatus() {
    providerStatus = Self.status(model: environment.model(), hasKey: environment.hasKey)
    vaultRootPath = environment.vaultRootPath()
  }

  /// Shows the chat for `session`, or clears it when the meeting ends.
  func load(_ session: MeetingSession?) {
    guard session?.id != sessionID else { return }
    stop()
    sessionID = session?.id
    turns = session?.askTurns ?? []
    pending = nil
    draft = ""
  }

  func send() {
    let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty, !isBusy else { return }
    draft = ""
    ask(question)
  }

  func retry() {
    guard let pending, case .failed = pending.phase else { return }
    ask(pending.question)
  }

  func dismissFailure() {
    guard let pending, case .failed = pending.phase else { return }
    self.pending = nil
  }

  /// Cancels the answer in flight. A cancelled answer is not kept.
  func stop() {
    task?.cancel()
    task = nil
    if isBusy { pending = nil }
  }

  private func ask(_ question: String) {
    refreshProviderStatus()
    guard let session = environment.activeSession(), session.id == sessionID ?? session.id else {
      return
    }
    if sessionID == nil { sessionID = session.id }
    guard case .ready(let model) = providerStatus else { return }

    // With the switch off, no vault object exists, so nothing in the vault can be read.
    let useNotes = notesSearchActive
    let vault = useNotes
      ? vaultRootPath.flatMap { environment.makeVault($0, environment.meetingFolderPath()) }
      : nil
    let history = turns
    let previews = environment.livePreviews()
    let client = environment.client
    let flushInterval = environment.flushInterval
    let sessionID = session.id
    let turnID = UUID()
    let searched = useNotes
    pending = PendingTurn(
      id: turnID,
      question: question,
      answer: "",
      phase: useNotes ? .searchingNotes : .thinking,
      searchedNotes: searched,
      notesWarning: (useNotes && vault == nil)
        ? "Your Obsidian notes could not be read, so this answer uses the transcript only."
        : nil
    )

    task?.cancel()
    task = Task { [weak self] in
      let prepared = await Task.detached(priority: .utility) {
        MeetingAskPreparation.prepare(
          session: session,
          livePreviews: previews,
          history: history,
          question: question,
          model: model,
          vault: vault
        )
      }.value
      guard let self, !Task.isCancelled, self.pending?.id == turnID else { return }
      if let warning = prepared.notesWarning { self.pending?.notesWarning = warning }
      self.pending?.phase = .thinking

      var answer = ""
      var lastFlush = Date.distantPast
      do {
        for try await delta in client.streamAnswer(prepared.request) {
          guard !Task.isCancelled else { break }
          answer += delta
          let now = Date()
          if now.timeIntervalSince(lastFlush) >= flushInterval {
            lastFlush = now
            self.pending?.answer = answer
            self.pending?.phase = .streaming
          }
        }
        guard !Task.isCancelled, self.pending?.id == turnID else { return }
        let parsed = MeetingAskSourcesParser.split(answer, notes: prepared.notes ?? [])
        guard !parsed.answer.isEmpty else {
          self.pending?.phase = .failed("The AI provider sent back an empty answer.")
          return
        }
        let turn = MeetingAskTurn(
          id: turnID,
          question: question,
          answer: parsed.answer,
          sources: parsed.sources,
          searchedNotes: searched
        )
        self.turns.append(turn)
        self.pending = nil
        self.task = nil
        self.environment.recordTurn(turn, sessionID)
      } catch {
        guard !Task.isCancelled, self.pending?.id == turnID else { return }
        self.pending?.answer = ""
        self.pending?.phase = .failed(Self.message(for: error))
      }
    }
  }

  static func message(for error: Error) -> String {
    if let provider = error as? ProviderError {
      switch provider {
      case .missingAPIKey:
        return "No API key is set for the meeting notes model."
      case .http(let status, let body):
        if status == 401 || status == 403 {
          return "The AI provider refused the API key (HTTP \(status)). Check it in Settings → Models."
        }
        if status == 429 {
          return "The AI provider is rate limiting requests (HTTP 429). Try again in a moment."
        }
        let detail = body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)
        return "The AI provider returned an error (HTTP \(status)): \(detail)"
      default:
        return provider.localizedDescription
      }
    }
    if let urlError = error as? URLError {
      if urlError.code == .timedOut { return "The AI provider took too long to answer." }
      return "Couldn't reach the AI provider: \(urlError.localizedDescription)"
    }
    return error.localizedDescription
  }
}
