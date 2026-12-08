import Foundation
import Combine
import Carbon.HIToolbox
import AppKit
import ApplicationServices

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

@MainActor
final class DictationViewModel: ObservableObject {
    let meetingCoordinator = MeetingCoordinator()

    @Published var status: String = "Idle"
    @Published var settingsNotice: String?
    @Published var isRecording: Bool = false {
        didSet {
            refreshEscapeMonitor()
            // Chimes for recording start/stop. The start chime waits until the mic is really
            // delivering audio (`AudioRecorder.onFirstAudio`); recording itself never waits.
            // With auto-mute on it plays at once, as before: output is muted before the mic
            // starts, so a chime after first audio could not be heard.
            if isRecording {
                if autoMuteEnabled || dictationRecorder?.hasDeliveredFirstAudio == true {
                    SoundFeedback.playStart()
                } else {
                    startChimePending = true
                }
            } else if oldValue {
                // Only play stop sound if we were previously recording
                startChimePending = false
                SoundFeedback.playStop()
            }
        }
    }
    private var startChimePending = false
    /// The dictation recorder; its first-audio state belongs to the capture in progress.
    private var dictationRecorder: AudioRecorder?

    /// The recorder heard real audio: play the start chime if this recording is waiting for it.
    /// When the state catches up later, `isRecording` reads the recorder instead; audio arriving
    /// after the stop (during the release tail) is ignored and never arms the next recording.
    private func recorderDeliveredFirstAudio() {
        guard isRecording, startChimePending else { return }
        startChimePending = false
        SoundFeedback.playStart()
    }

    /// The mic stopped delivering and capture could not restart: end the dictation as if the
    /// user had stopped it, so the audio recorded so far is still transcribed. While a toggle is
    /// still in flight (a start finishing), its re-entry guard would drop the stop, so the loss
    /// is remembered and replayed when that toggle completes.
    private func recorderLostCapture() {
        guard isRecording else { return }
        dictationError = "The microphone stopped responding, so the dictation ended early."
        guard !toggleInFlight else { captureLostDuringToggle = true; return }
        toggle()
    }
    private var captureLostDuringToggle = false
    @Published var audioLevel: Float = 0
    @Published var sonioxPreviewText: String = ""  // Live transcript preview for Soniox streaming
    /// Whether the current dictation captured a Parakeet Unified Live session (controller's capture).
    @Published var parakeetLiveActive = false
    /// Last user-facing dictation failure. The live preview overlay hides on stop, so without
    /// this a dead stream or failed recovery would be indistinguishable from silence.
    @Published var dictationError: String?
    /// Fires when a recording is cancelled (the bar's Cancel button or Escape), so the
    /// recording bar can show the cancel rather than a finished dictation.
    let dictationCancelled = PassthroughSubject<Void, Never>()
    /// Fires when a dictation's text was pasted, so the recording bar can show its tick.
    let dictationInserted = PassthroughSubject<Void, Never>()
    @Published var audioInputSelection: AudioInputSelection = AudioInputSelection.load() {
        didSet {
            guard audioInputSelection != oldValue else { return }
            audioInputSelection.persist()
        }
    }

    // Prompts
    @Published var prompts: [PromptConfiguration] = [] {
        didSet {
            Task { @MainActor [weak self] in
                self?.persistPromptLibrary()
                self?.refreshPromptHotkeys()
            }
        }
    }
    @Published var selectedPromptID: UUID? {
        didSet {
            Task { @MainActor [weak self] in
                self?.applySelection()
            }
        }
    }
    @Published var systemPrompt: String = "" {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateActivePrompt(systemText: systemPrompt)
            }
        }
    }
    @Published var userPrompt: String = "" {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateActivePrompt(userText: userPrompt)
            }
        }
    }


    @Published private var simpleDictationSettings: SimplePromptSettings = DictationViewModel.loadSimpleSettings(for: .dictation) {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleSettingsDidChange(kind: .dictation, oldValue: oldValue)
            }
        }
    }
    @Published private var simpleCommandSettings: SimplePromptSettings = DictationViewModel.loadSimpleSettings(for: .command) {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleSettingsDidChange(kind: .command, oldValue: oldValue)
            }
        }
    }
    @Published var simpleSelectedModel: String = DictationViewModel.loadSimpleSelectedModel() {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleModelDidChange(oldValue: oldValue)
            }
        }
    }
    @Published var simpleCustomModels: [String] = DictationViewModel.loadSimpleCustomModels() {
        didSet {
            Task { @MainActor [weak self] in
                self?.persistSimpleCustomModels()
            }
        }
    }
    @Published var customDictationPromptTemplates: [SimplePromptTemplate] = DictationViewModel.loadCustomDictationPromptTemplates() {
        didSet {
            Task { @MainActor [weak self] in
                self?.persistCustomDictationPromptTemplates()
            }
        }
    }
    @Published var selectedDictationPromptTemplateID: UUID?
    @Published var simpleLLMEnabled: Bool = DictationViewModel.loadSimpleLLMEnabled() {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleLLMEnabledDidChange(oldValue: oldValue)
            }
        }
    }
    @Published var simpleVoiceEngine: SimpleVoiceEngine = DictationViewModel.loadSimpleVoiceEngine() {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleVoiceEngineDidChange(oldValue: oldValue)
            }
        }
    }
    @Published var simpleSidebarSelection: SimpleSidebarItem = DictationViewModel.loadSimpleSidebarSelection() {
        didSet {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.simpleSidebarSelectionDidChange(oldValue: oldValue)
            }
        }
    }

    var simpleDictation: SimplePromptSettings { simpleDictationSettings }
    var simpleCommand: SimplePromptSettings { simpleCommandSettings }
    var dictationPromptTemplates: [SimplePromptTemplate] {
        SimplePromptTemplateLibrary.builtInDictationTemplates + customDictationPromptTemplates
    }

    // Transcription + LLM preferences
    @Published var transcriptionModel: String = AppConfig.defaults.string(forKey: "transcription.model") ?? AppConfig.defaultTranscriptionModel { didSet { persistAndUpdate() } }
    // Groq Whisper options
    @Published var transcriptionLanguage: String = AppConfig.defaults.string(forKey: "transcription.language") ?? "en" {
        didSet {
            AppConfig.defaults.set(transcriptionLanguage, forKey: "transcription.language")
            updateProviders()
        }
    }
    @Published var openRouterTranscriptionModel: String = DictationViewModel.loadOpenRouterTranscriptionModel() {
        didSet {
            let final = OpenRouterVoiceModel.upgraded(openRouterTranscriptionModel)
            if final != openRouterTranscriptionModel {
                openRouterTranscriptionModel = final
                return
            }
            AppConfig.defaults.set(final, forKey: "transcription.openrouter.model")
            if simpleVoiceEngine == .openRouterTranscription {
                transcriptionModel = final
                applySimplePrompts()
            }
            transcriptionProviderCache.removeValue(forKey: oldValue)
            transcriptionProviderCache.removeValue(forKey: final)
        }
    }

    @Published var llmEnabled: Bool = AppConfig.defaults.object(forKey: "llm.enabled") as? Bool ?? true { didSet { persistAndUpdate() } }
    @Published var screenContextEnabled: Bool = AppConfig.defaults.object(forKey: "screenContext.enabled") as? Bool ?? true { didSet { persistAndUpdate() } }
    @Published var screenContextCaptureMode: ScreenContextCaptureMode = {
        if let raw = AppConfig.defaults.string(forKey: "screenContext.captureMode"),
           let mode = ScreenContextCaptureMode(rawValue: raw) {
            return mode
        }
        return .image
    }() { didSet { AppConfig.defaults.set(screenContextCaptureMode.rawValue, forKey: "screenContext.captureMode"); persistAndUpdate() } }
    @Published var clipboardContextEnabled: Bool = AppConfig.defaults.object(forKey: "clipboardContext.enabled") as? Bool ?? true { didSet { persistAndUpdate() } }

    @Published var llmModel: String = AppConfig.defaults.string(forKey: "llm.model") ?? AppConfig.defaultLLMModel { didSet { persistAndUpdate() } }
    // OpenRouter routing preference: "latency" or "throughput"
    @Published var openrouterRouting: String = AppConfig.defaults.string(forKey: "llm.openrouter.routing") ?? "auto" { didSet { persistAndUpdate() } }
    @Published var openrouterReasoning: OpenRouterReasoningMode = {
        let raw = AppConfig.defaults.string(forKey: "llm.openrouter.reasoning") ?? OpenRouterReasoningMode.omit.rawValue
        return OpenRouterReasoningMode(rawValue: raw) ?? .omit
    }() { didSet { persistAndUpdate() } }
    @Published var llmTemperature: Double = AppConfig.defaults.object(forKey: "llm.temperature") as? Double ?? 0.2 {
        didSet {
            AppConfig.defaults.set(llmTemperature, forKey: "llm.temperature")
            updateProviders()
        }
    }
    @Published var favoriteOpenRouterModels: [FavoriteOpenRouterModel] = DictationViewModel.loadFavoriteOpenRouterModels() {
        didSet { persistFavoriteOpenRouterModels() }
    }

    @Published var hermesAgentEnabled: Bool = AppConfig.defaults.object(forKey: "hermes.agent.enabled") as? Bool ?? false {
        didSet {
            AppConfig.defaults.set(hermesAgentEnabled, forKey: "hermes.agent.enabled")
            refreshPromptHotkeys()
            updateClipboardMonitorEnabled()
        }
    }
    @Published var hermesBaseURLString: String = AppConfig.defaults.string(forKey: "hermes.api.baseURL") ?? AppConfig.defaultHermesBaseURLString {
        didSet { AppConfig.defaults.set(hermesBaseURLString, forKey: "hermes.api.baseURL") }
    }
    @Published var hermesConversationName: String = AppConfig.defaults.string(forKey: "hermes.conversation.name") ?? AppConfig.defaultHermesConversationName {
        didSet { AppConfig.defaults.set(hermesConversationName, forKey: "hermes.conversation.name") }
    }
    @Published var hermesModel: String = AppConfig.defaults.string(forKey: "hermes.model") ?? AppConfig.defaultHermesModel {
        didSet { AppConfig.defaults.set(hermesModel, forKey: "hermes.model") }
    }
    @Published var hermesProfileName: String = AppConfig.defaults.string(forKey: "hermes.profile.name") ?? "" {
        didSet { AppConfig.defaults.set(hermesProfileName, forKey: "hermes.profile.name") }
    }
    @Published var hermesTimeoutSeconds: Double = {
        let value = AppConfig.defaults.object(forKey: "hermes.timeout") as? Double
            ?? HermesAgentSettings.defaultTimeout
        return HermesAgentSettings.clampedTimeout(value)
    }() {
        didSet {
            AppConfig.defaults.set(
                HermesAgentSettings.clampedTimeout(hermesTimeoutSeconds),
                forKey: "hermes.timeout"
            )
        }
    }
    @Published var hermesSelection: HotkeyManager.Selection? = DictationViewModel.loadHermesSelection() {
        didSet {
            persistHermesSelection()
            refreshPromptHotkeys()
        }
    }
    @Published var hermesScreenContextEnabled: Bool = {
        let key = SimpleDefaultsKey.hermesScreenContextEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                hermesScreenContextEnabled,
                forKey: SimpleDefaultsKey.hermesScreenContextEnabled
            )
        }
    }
    @Published var hermesScreenshotEnabled: Bool = {
        let key = SimpleDefaultsKey.hermesScreenshotEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                hermesScreenshotEnabled,
                forKey: SimpleDefaultsKey.hermesScreenshotEnabled
            )
        }
    }
    @Published var hermesClipboardContextEnabled: Bool = {
        let key = SimpleDefaultsKey.hermesClipboardContextEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                hermesClipboardContextEnabled,
                forKey: SimpleDefaultsKey.hermesClipboardContextEnabled
            )
            updateClipboardMonitorEnabled()
        }
    }
    @Published var hermesClipboardTimeoutSeconds: Double = {
        let key = SimpleDefaultsKey.hermesClipboardTimeoutSeconds
        let value = AppConfig.defaults.object(forKey: key) as? Double
            ?? HermesClipboardContextPolicy.defaultRetentionWindow
        return HermesClipboardContextPolicy.clampedRetentionWindow(value)
    }() {
        didSet {
            let clamped = HermesClipboardContextPolicy.clampedRetentionWindow(
                hermesClipboardTimeoutSeconds
            )
            AppConfig.defaults.set(clamped, forKey: SimpleDefaultsKey.hermesClipboardTimeoutSeconds)
            if clamped != hermesClipboardTimeoutSeconds {
                hermesClipboardTimeoutSeconds = clamped
            }
        }
    }
    @Published var hermesPostProcessingEnabled: Bool = {
        let key = SimpleDefaultsKey.hermesPostProcessingEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                hermesPostProcessingEnabled,
                forKey: SimpleDefaultsKey.hermesPostProcessingEnabled
            )
        }
    }
    @Published var hermesConnectionStatus: String?
    @Published var hermesConnectionSucceeded: Bool?
    @Published var hermesResponseWindowState: HermesResponseWindowState?
    @Published var hermesResponseWindowStates: [HermesResponseWindowState] = []
    @Published var hermesIsSending: Bool = false
    @Published private(set) var hermesPendingResponseCount: Int = 0
    @Published var hermesChatMessages: [HermesChatMessage] = []
    @Published var hermesSessions: [HermesChatSession] = []
    @Published var selectedHermesSessionID: UUID? {
        didSet { updateHermesChatProjection() }
    }
    @Published var codexEnabled: Bool =
        AppConfig.defaults.object(forKey: SimpleDefaultsKey.codexEnabled) as? Bool ?? false {
        didSet {
            AppConfig.defaults.set(codexEnabled, forKey: SimpleDefaultsKey.codexEnabled)
            refreshPromptHotkeys()
            updateClipboardMonitorEnabled()
            refreshCodexMonitor()
        }
    }
    @Published var codexRootFolder: String =
        AppConfig.defaults.string(forKey: SimpleDefaultsKey.codexRootFolder)
        ?? CodexTaskDirectory.defaultRoot {
        didSet {
            AppConfig.defaults.set(codexRootFolder, forKey: SimpleDefaultsKey.codexRootFolder)
        }
    }
    @Published var codexSelection: HotkeyManager.Selection? =
        DictationViewModel.loadCodexSelection() {
        didSet {
            persistCodexSelection()
            refreshPromptHotkeys()
        }
    }
    @Published var codexPinNewTasks: Bool =
        AppConfig.defaults.object(forKey: SimpleDefaultsKey.codexPinNewTasks) as? Bool ?? true {
        didSet {
            AppConfig.defaults.set(codexPinNewTasks, forKey: SimpleDefaultsKey.codexPinNewTasks)
        }
    }
    @Published var codexMonitorProjectlessTasks: Bool =
        AppConfig.defaults.object(forKey: SimpleDefaultsKey.codexMonitorProjectlessTasks)
        as? Bool ?? true {
        didSet {
            AppConfig.defaults.set(
                codexMonitorProjectlessTasks,
                forKey: SimpleDefaultsKey.codexMonitorProjectlessTasks
            )
            refreshCodexMonitor()
        }
    }
    @Published var codexPostProcessingEnabled: Bool =
        AppConfig.defaults.object(forKey: SimpleDefaultsKey.codexPostProcessingEnabled)
        as? Bool ?? true {
        didSet {
            AppConfig.defaults.set(
                codexPostProcessingEnabled,
                forKey: SimpleDefaultsKey.codexPostProcessingEnabled
            )
        }
    }
    @Published var codexClipboardContextEnabled: Bool =
        AppConfig.defaults.object(forKey: SimpleDefaultsKey.codexClipboardContextEnabled)
        as? Bool ?? true {
        didSet {
            AppConfig.defaults.set(
                codexClipboardContextEnabled,
                forKey: SimpleDefaultsKey.codexClipboardContextEnabled
            )
            updateClipboardMonitorEnabled()
        }
    }
    @Published var codexClipboardTimeoutSeconds: Double = {
        let value = AppConfig.defaults.object(
            forKey: SimpleDefaultsKey.codexClipboardTimeoutSeconds
        ) as? Double ?? HermesClipboardContextPolicy.defaultRetentionWindow
        return HermesClipboardContextPolicy.clampedRetentionWindow(value)
    }() {
        didSet {
            let clamped = HermesClipboardContextPolicy.clampedRetentionWindow(
                codexClipboardTimeoutSeconds
            )
            if clamped != codexClipboardTimeoutSeconds {
                codexClipboardTimeoutSeconds = clamped
                return
            }
            AppConfig.defaults.set(
                clamped,
                forKey: SimpleDefaultsKey.codexClipboardTimeoutSeconds
            )
        }
    }
    @Published var codexConnectionStatus: String?
    @Published var codexConnectionSucceeded: Bool?
    @Published var codexIsSending: Bool = false
    @Published var beeperEnabled: Bool = AppConfig.defaults.object(forKey: "beeper.enabled") as? Bool ?? false {
        didSet {
            AppConfig.defaults.set(beeperEnabled, forKey: "beeper.enabled")
            refreshPromptHotkeys()
            updateClipboardMonitorEnabled()
            refreshBeeperResponseMonitor()
        }
    }
    @Published var beeperBaseURLString: String = AppConfig.defaults.string(forKey: "beeper.api.baseURL") ?? AppConfig.defaultBeeperBaseURLString {
        didSet {
            AppConfig.defaults.set(beeperBaseURLString, forKey: "beeper.api.baseURL")
            refreshBeeperResponseMonitor()
        }
    }
    @Published var beeperChats: [BeeperChatEntry] = DictationViewModel.loadBeeperChats() {
        didSet {
            DictationViewModel.saveBeeperChats(beeperChats)
            // Only disrupt live monitors when the actual chat IDs change, not when
            // the user is just editing an alias label.
            if Self.dedupedChatIDs(beeperChats) != Self.dedupedChatIDs(oldValue) {
                refreshBeeperResponseMonitor()
            }
        }
    }
    /// Base font size (pt) for response-window content. Drives the markdown and
    /// HTML renderers via `HermesMarkdownContent.baseFontSize`.
    @Published var responseWindowFontSize: Double =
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
    @Published var beeperResponseFilterKeywords: String =
        AppConfig.defaults.string(forKey: "beeper.response.filterKeywords") ?? "" {
        didSet {
            AppConfig.defaults.set(beeperResponseFilterKeywords, forKey: "beeper.response.filterKeywords")
        }
    }
    @Published var beeperSelection: HotkeyManager.Selection? = DictationViewModel.loadBeeperSelection() {
        didSet {
            persistBeeperSelection()
            refreshPromptHotkeys()
        }
    }
    @Published var beeperPostProcessingEnabled: Bool = {
        let key = SimpleDefaultsKey.beeperPostProcessingEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                beeperPostProcessingEnabled,
                forKey: SimpleDefaultsKey.beeperPostProcessingEnabled
            )
        }
    }
    @Published var beeperClipboardContextEnabled: Bool = {
        let key = SimpleDefaultsKey.beeperClipboardContextEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                beeperClipboardContextEnabled,
                forKey: SimpleDefaultsKey.beeperClipboardContextEnabled
            )
            updateClipboardMonitorEnabled()
        }
    }
    @Published var beeperClipboardTimeoutSeconds: Double = {
        let key = SimpleDefaultsKey.beeperClipboardTimeoutSeconds
        let value = AppConfig.defaults.object(forKey: key) as? Double
            ?? HermesClipboardContextPolicy.defaultRetentionWindow
        return HermesClipboardContextPolicy.clampedRetentionWindow(value)
    }() {
        didSet {
            let clamped = HermesClipboardContextPolicy.clampedRetentionWindow(
                beeperClipboardTimeoutSeconds
            )
            if clamped != beeperClipboardTimeoutSeconds {
                beeperClipboardTimeoutSeconds = clamped
                return
            }
            AppConfig.defaults.set(clamped, forKey: SimpleDefaultsKey.beeperClipboardTimeoutSeconds)
        }
    }
    @Published var beeperResponseMonitoringEnabled: Bool = {
        let key = SimpleDefaultsKey.beeperResponseMonitoringEnabled
        return AppConfig.defaults.object(forKey: key) as? Bool ?? true
    }() {
        didSet {
            AppConfig.defaults.set(
                beeperResponseMonitoringEnabled,
                forKey: SimpleDefaultsKey.beeperResponseMonitoringEnabled
            )
            refreshBeeperResponseMonitor()
        }
    }
    /// When on, suppress the Beeper response window if Telegram or Beeper is the
    /// frontmost app (you're likely already reading the reply in that chat app).
    @Published var beeperSuppressWhenChatAppFrontmost: Bool = {
        let key = SimpleDefaultsKey.beeperSuppressWhenChatAppFrontmost
        return AppConfig.defaults.object(forKey: key) as? Bool ?? false
    }() {
        didSet {
            AppConfig.defaults.set(
                beeperSuppressWhenChatAppFrontmost,
                forKey: SimpleDefaultsKey.beeperSuppressWhenChatAppFrontmost
            )
        }
    }
    @Published var beeperResponsePollingIntervalSeconds: Double = {
        let key = SimpleDefaultsKey.beeperResponsePollingIntervalSeconds
        let stored = AppConfig.defaults.object(forKey: key) as? Double ?? 10
        return DictationViewModel.clampedBeeperPollingInterval(stored)
    }() {
        didSet {
            let clamped = Self.clampedBeeperPollingInterval(
                beeperResponsePollingIntervalSeconds
            )
            if clamped != beeperResponsePollingIntervalSeconds {
                beeperResponsePollingIntervalSeconds = clamped
                return
            }
            AppConfig.defaults.set(
                clamped,
                forKey: SimpleDefaultsKey.beeperResponsePollingIntervalSeconds
            )
            refreshBeeperResponseMonitor()
        }
    }
    @Published var beeperConnectionStatus: String?
    @Published var beeperConnectionSucceeded: Bool?
    @Published var beeperIsSending: Bool = false
    @Published var beeperIsAwaitingResponse: Bool = false
    @Published var beeperLastSentText: String = ""
    @Published var beeperLastPendingMessageID: String?
    @Published var beeperLastResponseText: String = ""
    @Published var beeperLastResponseSender: String = ""

    // Networking
    @Published var transcriptionTimeoutSeconds: Double = {
        let v = AppConfig.defaults.object(forKey: "transcription.timeout") as? Double ?? 10
        return max(5, min(120, v))
    }() { didSet { AppConfig.defaults.set(transcriptionTimeoutSeconds, forKey: "transcription.timeout"); updateProviders() } }
    // Audio
    @Published var voiceProcessingEnabled: Bool = {
        if AppConfig.defaults.object(forKey: "audio.voiceProcessing.enabled") == nil { return true }
        return AppConfig.defaults.bool(forKey: "audio.voiceProcessing.enabled")
    }() {
        didSet { AppConfig.defaults.set(voiceProcessingEnabled, forKey: "audio.voiceProcessing.enabled") }
    }
    @Published var chimeVolume: Double = Double(SoundFeedback.currentVolumeScale()) {
        didSet {
            // Ensure value is in valid range and update SoundFeedback immediately
            let clamped = max(0.0, min(1.0, chimeVolume))
            // Only clamp if out of range (avoid unnecessary recursion)
            if clamped != chimeVolume {
                chimeVolume = clamped
            } else {
                // Value is already valid, update SoundFeedback
                SoundFeedback.setVolumeScale(clamped)
            }
        }
    }
    @Published var autoMuteEnabled: Bool = AppConfig.defaults.object(forKey: "recording.autoMute.enabled") as? Bool ?? false {
        didSet {
            AppConfig.defaults.set(autoMuteEnabled, forKey: "recording.autoMute.enabled")
        }
    }

    // Vocabulary
    @Published var vocabCustom: String = AppConfig.defaults.string(forKey: "vocab.custom") ?? "" { didSet { persistAndUpdate() } }
    @Published var vocabSpelling: String = AppConfig.defaults.string(forKey: "vocab.spelling") ?? "" { didSet { persistAndUpdate() } }

    private var isApplyingSimplePrompts: Bool = false
    private var isApplyingSyncedSettings: Bool = false
    private var isUpdatingSimpleSidebar: Bool = false
    private var suppressSimpleSidebarSync: Bool = false
    private var recordingStartTimestamp: Date? = nil  // Track optimistic recording start to prevent timer race
    private var recordingStartInProgress: Bool = false
    private var recordingStopInProgress: Bool = false
    private var idleSkipCounter: Int = 0
    private var timer: Timer?
    let history = HistoryStore()
    /// iCloud sync of history and meetings (opt-in; inert unless turned on in Settings › General).
    lazy var recordSync = RecordSyncService(history: history, meetings: meetingCoordinator)
    private let hermesSessionStore = HermesSessionStore()
    private let promptHotkeyManager = PromptHotkeyManager()
    private var controller: DictationController!
    private var isApplyingPromptFromSelection = false
    private var providerUpdateTask: Task<Void, Never>?
    private var selectedTextPromptOverride: PromptConfiguration?
    private var selectedTextFallbackTaskID: UUID?
    private lazy var hermesClient = HermesAgentAPIClient(
        apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.hermesAPIKeyAlias) }
    )
    private let beeperClient: BeeperAPIClient
    private let codexClient = CodexAppServerClient()
    private let codexDesktopClient = CodexDesktopIPCClient()
    private var activeHermesPromptID: UUID?
    private var activeHermesRecordingSessionID: UUID?
    private var activeBeeperPromptID: UUID?
    private var activeCodexPromptID: UUID?
    private var activeCodexThreadID: String?
    private var activeCodexResponseWindowID: UUID?
    private var beeperResponseMonitorTasks: [Task<Void, Never>] = []
    private var codexMonitorTask: Task<Void, Never>?
    private var focusedHermesResponseSessionID: UUID?
    private var hermesInFlightSessionIDs: Set<UUID> = []
    private var hermesActiveRequestIDs: [UUID: UUID] = [:]
    private var hermesTitleRequestIDs: [UUID: UUID] = [:]
    private var hermesScreenshotTask: Task<ScreenCaptureSnapshot?, Never>?
    private var hermesClipboardTask: Task<String?, Never>?
    private var beeperClipboardTask: Task<String?, Never>?
    private var codexClipboardTask: Task<String?, Never>?
    private var codexResponseWindowTargets: [UUID: String] = [:]
    private var codexSeenAgentMessageIDs: Set<String> = []
    private var codexKnownThreadUpdates: [String: Date] = [:]
    private var codexInFlightThreadIDs: Set<String> = []
    private var codexOwnedThreadIDs: Set<String> = DictationViewModel.loadCodexOwnedThreadIDs()
    private struct BeeperReplyTarget {
        let chatID: String
        let messageID: String
    }
    /// Per-window reply target: which chat + message a Beeper response window
    /// replies to (and threads onto) when you reply from it.
    private var beeperResponseWindowTargets: [UUID: BeeperReplyTarget] = [:]
    /// Panels whose text composer currently holds a non-empty draft, pushed over from
    /// `HermesResponseWindowController`. See `hasResponseWindowDraft(sessionID:)`.
    private var responseWindowDraftSessionIDs: Set<UUID> = []
    // ponytail: in-memory only; persist messages only if Beeper stops being the canonical inbox.
    private var beeperResponseAccumulators: [String: BeeperResponseAccumulator] = [:]
    private var beeperResponseWindowIDForActiveRecording: UUID?
    private let hermesClipboardMonitor = ClipboardContextMonitor(
        maximumRetentionWindow: HermesClipboardContextPolicy.maximumRetentionWindow,
        // Turned on in `init` only when an enabled integration takes clipboard context.
        startsEnabled: false
    )

    // Debouncing for provider updates
    private var providerUpdateTimer: Timer?
    private let providerUpdateDebounceInterval: TimeInterval = 0.5 // 500ms debounce

    // Provider cache to avoid unnecessary recreation
    private var transcriptionProviderCache: [String: TranscriptionProvider] = [:]
    /// The one Parakeet instance dictation uses (every Parakeet model id maps to it): resident
    /// while selected, with padded input.
    private var dictationParakeet: ParakeetTranscriptionProvider?
    private var parakeetResidencySelected: Bool?
    private var parakeetResidencyKind: ParakeetModelKind?
    /// The selected Parakeet model the controller's configuration was last built from (nil when
    /// it used another engine or a prompt's explicit model), so a model-only change, here or
    /// from another Mac, refreshes it.
    private var configuredParakeetKind: ParakeetModelKind?
    /// The engine whose side effects (`simpleVoiceEngineDidChange`) last ran, so the deferred
    /// `didSet` hop after `selectTranscriptionChoice` handled it synchronously is a no-op.
    private var handledVoiceEngine: SimpleVoiceEngine?
    /// Download, load and readiness state for the on-device models (Settings → Transcription).
    let modelStatus = TranscriptionModelStatusCenter()
    private var parakeetResidencyTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var parakeetDefaultsObserver: NSObjectProtocol?
    /// Main dictation sessions (dictation and command prompt hotkeys, toggle, finish).
    private var dictationSessions = DictationSessionMachine()
    /// Keeps the Escape monitor alive after release until the release tail has ended.
    private var escapeArmedForStop = false
    private var integrationStopInProgress = false

    // Global Escape key monitor (enabled only while recording)
    private var escapeEventMonitor: Any?
    // Global Escape key interceptor using CGEventTap (can suppress the key)
    private var escapeKeyInterceptor: EscapeKeyInterceptor?

    // Hotkey
    private let hotkeys = HotkeyManager()
    // Paste-last shortcut (default: Control + Command + V)
    @Published var pasteShortcut: HotkeyManager.Shortcut = {
        let defaults = AppConfig.defaults
        if defaults.object(forKey: "pasteShortcut.keyCode") != nil,
           defaults.object(forKey: "pasteShortcut.modifiers") != nil {
            let key = UInt32(defaults.integer(forKey: "pasteShortcut.keyCode"))
            let mod = UInt32(defaults.integer(forKey: "pasteShortcut.modifiers"))
            return HotkeyManager.Shortcut(keyCode: key, modifiers: mod)
        }
        return HotkeyManager.Shortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | controlKey))
    }() { didSet { updatePasteShortcut() } }

    // Insertion
    @Published var useAXInsertion: Bool = AppConfig.defaults.object(forKey: "insertion.useAX") as? Bool ?? false { didSet { updateInsertion() } }
    @Published var pasteFormatted: Bool = AppConfig.defaults.object(forKey: "insertion.pasteFormatted") as? Bool ?? false {
        didSet { AppConfig.defaults.set(pasteFormatted, forKey: "insertion.pasteFormatted") }
    }

    init(beeperClient: BeeperAPIClient? = nil) {
        self.beeperClient = beeperClient ?? BeeperAPIClient(
            accessTokenProvider: {
                KeychainService().getSecret(forKey: AppConfig.beeperAccessTokenAlias)
            }
        )
        // Capture persisted settings locally to avoid referencing self before all properties are initialized
        let persistedVocabCustom = AppConfig.defaults.string(forKey: "vocab.custom") ?? ""
        let persistedVocabSpelling = AppConfig.defaults.string(forKey: "vocab.spelling") ?? ""
        let persistedUseAXInsertion = AppConfig.defaults.object(forKey: "insertion.useAX") as? Bool ?? false
        // Legacy long-form prompt that previously seeded the system message
        let legacyBasePrompt = AppConfig.defaults.string(forKey: "llm.userPrompt") ?? ""

        let keychain = KeychainService()
        let http = MultipartHTTPClient(.groq, apiKeyProvider: { keychain.getSecret(forKey: AppConfig.groqAPIKeyAlias) })

        let activeTranscriptionModel = Self.voiceModel(
            for: simpleVoiceEngine,
            openRouterModel: openRouterTranscriptionModel
        )
        let activeLLMEnabled = simpleLLMEnabled
        let activeScreenContextEnabled = simpleShouldEnableScreenContext()
        let activeClipboardContextEnabled = simpleShouldEnableClipboard()
        let activeLLMModel = simpleSelectedModel
        let initialVoiceVocabularyTerms = VoiceVocabularyKeyterms.terms(
            customVocabulary: persistedVocabCustom,
            spellingCorrections: persistedVocabSpelling
        )

        let transcriptionTimeout = max(5, min(120, AppConfig.defaults.object(forKey: "transcription.timeout") as? Double ?? 10))
        let transcriber: TranscriptionProvider
        let transcriberSettings: TranscriptionSettings
        var initialParakeet: ParakeetTranscriptionProvider?
        if activeTranscriptionModel.lowercased().contains("parakeet") {
            let parakeet = Self.makeDictationParakeet()
            initialParakeet = parakeet
            transcriber = parakeet
            transcriberSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: activeTranscriptionModel,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else if QwenASRManager.isQwenModel(activeTranscriptionModel) {
            transcriber = QwenASRTranscriptionProvider()
            transcriberSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: activeTranscriptionModel,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else if CohereNanoTranscriptionProvider.isCohereNanoModel(activeTranscriptionModel) {
            transcriber = CohereNanoTranscriptionProvider.shared
            transcriberSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: activeTranscriptionModel,
                language: transcriptionLanguage
            )
        } else if Self.isOpenRouterTranscriptionModel(activeTranscriptionModel) {
            transcriber = OpenRouterTranscriptionProvider(
                client: OpenRouterHTTPClient(apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.openrouterAPIKeyAlias)
                })
            )
            transcriberSettings = TranscriptionSettings(
                endpoint: AppConfig.openrouterAudioTranscriptions,
                model: activeTranscriptionModel,
                timeout: transcriptionTimeout,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else if activeTranscriptionModel == AppConfig.defaultXAIStreamingTranscriptionModel {
            transcriber = XAIStreamingTranscriptionProvider(
                apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.xaiAPIKeyAlias)
                }
            )
            transcriberSettings = TranscriptionSettings(
                endpoint: AppConfig.xaiSpeechToTextStreaming,
                model: activeTranscriptionModel,
                timeout: transcriptionTimeout,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else if activeTranscriptionModel == AppConfig.defaultXAITranscriptionModel {
            transcriber = XAITranscriptionProvider(
                client: MultipartHTTPClient(.xai, apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.xaiAPIKeyAlias)
                })
            )
            transcriberSettings = TranscriptionSettings(
                endpoint: AppConfig.xaiSpeechToText,
                model: activeTranscriptionModel,
                timeout: transcriptionTimeout,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else if CohereTranscriptionProvider.isCohereModel(activeTranscriptionModel) {
            transcriber = CohereTranscriptionProvider(
                client: MultipartHTTPClient(.cohere, apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.cohereAPIKeyAlias)
                })
            )
            transcriberSettings = TranscriptionSettings(
                endpoint: AppConfig.cohereAudioTranscriptions,
                model: activeTranscriptionModel,
                timeout: transcriptionTimeout,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        } else {
            transcriber = GroqTranscriptionProvider(client: http)
            transcriberSettings = TranscriptionSettings(
                endpoint: AppConfig.groqAudioTranscriptions,
                model: activeTranscriptionModel,
                timeout: transcriptionTimeout,
                language: transcriptionLanguage,
                vocabularyTerms: initialVoiceVocabularyTerms
            )
        }

        // Choose initial LLM provider/endpoints based on persisted settings
        let storedSystem = SimpleModeDefaults.migratingLegacyScreenContextTag(
            in: AppConfig.defaults.string(forKey: "llm.systemPrompt")
                ?? AppConfig.defaultSystemPromptTemplate
        )
        let storedUser = AppConfig.defaults.string(forKey: "llm.userMessage") ?? ""
        let promptBootstrap = DictationViewModel.bootstrapPromptLibrary(initialSystem: storedSystem, initialUser: storedUser, legacyBasePrompt: legacyBasePrompt)

        let renderedInitial = promptBootstrap.activeSystem

        let canonicalPersistedModel = activeLLMModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let llm = OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.llmRoute(for: canonicalPersistedModel).keyAlias) }))
        let llmSettings = LLMSettings(
            endpoint: AppConfig.openrouterChatCompletions,
            model: canonicalPersistedModel,
            systemPrompt: renderedInitial,
            timeout: 60,
            temperature: AppConfig.defaults.object(forKey: "llm.temperature") as? Double ?? 0.2,
            openRouterReasoning: Self.loadOpenRouterReasoning()
        )
        let recorder = AudioRecorder()
        let inserter = InsertionService()
        inserter.useAXInsertion = persistedUseAXInsertion
        // File-capable fallback so an empty streaming result (esp. Soniox, which can't
        // transcribe files) recovers from the always-on backup recording instead of
        // silently dropping the utterance. Degrades gracefully if no Groq key is set.
        let fileFallbackTranscriber = GroqTranscriptionProvider(
            client: MultipartHTTPClient(.groq, apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.groqAPIKeyAlias) })
        )
        controller = DictationController(
            recorder: recorder,
            transcriber: transcriber,
            transcriberSettings: transcriberSettings,
            llm: llm,
            llmSettings: llmSettings,
            inserter: inserter,
            history: history,
            fileFallbackTranscriber: fileFallbackTranscriber
        )
        // The controller's initial transcriber is the instance the provider cache keeps, so the
        // launch warm-up and every later dictation use the same loaded model.
        if let initialParakeet {
            dictationParakeet = initialParakeet
            transcriptionProviderCache[activeTranscriptionModel] = initialParakeet
        }
        isApplyingPromptFromSelection = true
        prompts = promptBootstrap.prompts
        selectedPromptID = promptBootstrap.selectedID
        systemPrompt = promptBootstrap.activeSystem
        userPrompt = promptBootstrap.activeUser
        isApplyingPromptFromSelection = false
        persistPromptLibrary()
        // Now that self is fully initialized, hook up level monitoring
        recorder.onLevel = { [weak self] level in
            guard let self = self else { return }
            Task { @MainActor in self.audioLevel = level }
        }
        dictationRecorder = recorder
        recorder.onFirstAudio = { [weak self] in
            Task { @MainActor in self?.recorderDeliveredFirstAudio() }
        }
        recorder.onCaptureLost = { [weak self] in
            Task { @MainActor in self?.recorderLostCapture() }
        }
        Task {
            await hermesClipboardMonitor.setMonitoringEnabled(integrationClipboardContextNeeded)
            await controller.updateLLMEnabled(activeLLMEnabled)
            await controller.updateScreenContextEnabled(activeScreenContextEnabled)
            await controller.updateScreenContextCaptureMode(screenContextCaptureMode)
            await controller.updateClipboardContextEnabled(activeClipboardContextEnabled)
            await controller.updateActiveTextFieldEnabled(resolvedActiveTextField(for: nil))
            await controller.setOnUserFacingError { [weak self] message in
                await MainActor.run { self?.dictationError = message }
            }
            await controller.setOnParakeetLiveChange { [weak self] live in
                Task { @MainActor in self?.parakeetLiveActive = live }
            }
            await controller.setOnInserted { [weak self] in
                await MainActor.run { self?.dictationInserted.send() }
            }
        }
        if let initialParakeet { wireParakeetObservers(initialParakeet) }
        wireLocalModelBusyChecks()
        modelStatus.onDownloadFinished = { [weak self] model in
            self?.modelFilesDidDownload(model)
        }

        promptHotkeyManager.onPromptEvent = { [weak self] id, phase, eventTime in
            let trigger = DictationTriggerTimes(keyEvent: eventTime)
            Task { await self?.handlePromptHotkey(id: id, phase: phase, trigger: trigger) }
        }
        refreshPromptHotkeys()
        refreshBeeperResponseMonitor()
        refreshCodexMonitor()

        configureSimpleModeState()
        let loadedHermesSessions = hermesSessionStore.loadSessions()
        hermesSessions = HermesSessionRecovery.recoverAfterAppLaunch(loadedHermesSessions)
        if hermesSessions != loadedHermesSessions {
            hermesSessions = hermesSessionStore.save(hermesSessions)
        }
        selectedHermesSessionID = hermesSessions.first?.id
        updateHermesChatProjection()

        // Hotkey callbacks
        hotkeys.onPaste = { [weak self] in self?.pasteLastTranscription() }

        updateProviders()
        updatePasteShortcut()
        startParakeetResidencyMonitoring()

        // Poll state periodically for a simple UI reflection
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Throttle controller polling when idle to reduce wakeups.
                let isActive = self.isDictationBusy
                    || self.hermesIsSending
                    || self.beeperIsSending
                    || self.beeperIsAwaitingResponse
                    || self.codexIsSending
                if !isActive {
                    self.idleSkipCounter = (self.idleSkipCounter + 1) % 5 // ~1 Hz when idle
                    if self.idleSkipCounter != 0 { return }
                } else {
                    self.idleSkipCounter = 0
                }
                let s = await self.controllerState()
                if self.hermesIsSending, s != "Recording", s != "Transcribing" {
                    if self.status != "Waiting for Hermes" { self.status = "Waiting for Hermes" }
                    return
                }
                if self.beeperIsSending, s != "Recording", s != "Transcribing" {
                    if self.status != "Sending to Beeper" { self.status = "Sending to Beeper" }
                    return
                }
                if self.beeperIsAwaitingResponse, s != "Recording", s != "Transcribing" {
                    if self.status != "Waiting for Beeper response" {
                        self.status = "Waiting for Beeper response"
                    }
                    return
                }
                if self.codexIsSending, s != "Recording", s != "Transcribing" {
                    if self.status != "Waiting for Codex" { self.status = "Waiting for Codex" }
                    return
                }
                if self.status != s { self.status = s }
                let rec = (s == "Recording")

                // Prevent race condition: Don't reset isRecording to false while startup is still in progress
                if !rec && self.isRecording {
                    if self.recordingStartInProgress {
                        return
                    }
                    if let startTime = self.recordingStartTimestamp,
                       Date().timeIntervalSince(startTime) < 1.5 {
                        // Within grace period after optimistic start - don't reset yet
                        return
                    }
                }
                if rec && !self.isRecording && self.recordingStopInProgress {
                    return
                }
                if !rec {
                    self.recordingStopInProgress = false
                }

                if self.isRecording != rec {
                    self.isRecording = rec
                    if rec {
                        self.recordingStartInProgress = false
                        self.recordingStopInProgress = false
                    } else {
                        self.recordingStartTimestamp = nil
                        self.recordingStartInProgress = false
                        self.recordingStopInProgress = false
                    }
                }
            }
        }
    }

    deinit {
        timer?.invalidate()
        memoryPressureSource?.cancel()
        if let parakeetDefaultsObserver { NotificationCenter.default.removeObserver(parakeetDefaultsObserver) }
        if let m = escapeEventMonitor { NSEvent.removeMonitor(m) }
        escapeEventMonitor = nil
        escapeKeyInterceptor?.stop()
        escapeKeyInterceptor = nil
        providerUpdateTask?.cancel()  // Cancel any pending provider update
        providerUpdateTask = nil
        providerUpdateTimer?.invalidate()  // Clean up debounce timer
        providerUpdateTimer = nil
        beeperResponseMonitorTasks.forEach { $0.cancel() }
        beeperResponseMonitorTasks = []
        beeperClipboardTask?.cancel()
        beeperClipboardTask = nil
        codexClipboardTask?.cancel()
        codexClipboardTask = nil
        codexMonitorTask?.cancel()
        codexMonitorTask = nil
        let client = codexClient
        Task { await client.stop() }
        // Provider cache will be cleaned up automatically when object is deallocated
    }

    private func controllerState() async -> String {
        let s = await controller.currentState()
        switch s {
        case .idle: return "Idle"
        case .recording: return "Recording"
        case .transcribing: return "Transcribing"
        case .processing: return "Processing"
        case .inserting: return "Inserting"
        case .error(let message): return "Error: \(message)"
        }
    }

    private var toggleInFlight = false

    func toggle() {
        let trigger = DictationTriggerTimes()
        Task {
            // Guard against rapid re-entry. The start path has a >100ms async preamble during which
            // the controller is still .idle; without this, a second press reads .idle too and spins
            // up a duplicate session that lands as a near-empty stop -> "Transcription empty".
            let proceed = await MainActor.run { () -> Bool in
                if self.toggleInFlight { return false }
                self.toggleInFlight = true
                return true
            }
            guard proceed else {
                AppLog.dictation.log("toggle() ignored: a toggle transition is already in flight")
                return
            }
            defer {
                Task { @MainActor in
                    self.toggleInFlight = false
                    if self.captureLostDuringToggle {
                        self.captureLostDuringToggle = false
                        self.recorderLostCapture()
                    }
                }
            }

            let currentState = await controller.currentState()
            if case .recording = currentState,
               let hermesPromptID = activeHermesPromptID,
               let sessionID = activeHermesRecordingSessionID {
                await finishHermesRecording(promptID: hermesPromptID, sessionID: sessionID, trigger: trigger)
                return
            }
            if case .recording = currentState,
               let beeperPromptID = activeBeeperPromptID {
                await finishBeeperRecording(promptID: beeperPromptID, trigger: trigger)
                return
            }
            if case .recording = currentState,
               let codexPromptID = activeCodexPromptID {
                await finishCodexRecording(promptID: codexPromptID, trigger: trigger)
                return
            }

            if dictationSessions.isActive {
                await stopDictationSession(trigger: trigger)
                return
            }
            switch currentState {
            case .idle, .error:
                // Hotkey prompt, not the UI tab selection; the visible tab does not change.
                await startDictationSession(promptID: SimplePromptKind.dictation.promptID, trigger: trigger)

            case .recording:
                await MainActor.run { 
                    self.recordingStopInProgress = true
                    self.isRecording = false
                    self.recordingStartTimestamp = nil
                    self.recordingStartInProgress = false
                }
                await MainActor.run { self.persistPromptLibrary() }
                let prompt = await MainActor.run { self.userPrompt }
                let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == self.selectedPromptID }) }
                await controller.toggle(userPrompt: prompt, activePrompt: activePrompt, trigger: trigger)

            default:
                break
            }
        }
    }

    func finish() {
        persistPromptLibrary()
        let trigger = DictationTriggerTimes()
        Task {
            if dictationSessions.isActive, activeHermesPromptID == nil,
               activeBeeperPromptID == nil, activeCodexPromptID == nil {
                await stopDictationSession(trigger: trigger)
                return
            }
            if let hermesPromptID = activeHermesPromptID,
               let sessionID = activeHermesRecordingSessionID {
                await finishHermesRecording(promptID: hermesPromptID, sessionID: sessionID)
                return
            }
            if let beeperPromptID = activeBeeperPromptID {
                await finishBeeperRecording(promptID: beeperPromptID)
                return
            }
            if let codexPromptID = activeCodexPromptID {
                await finishCodexRecording(promptID: codexPromptID)
                return
            }

            // Optimistically update UI immediately for snappy visual feedback
            await MainActor.run { 
                self.recordingStopInProgress = true
                self.isRecording = false
                self.recordingStartTimestamp = nil
                self.recordingStartInProgress = false
            }

            // If we have a selected text prompt override, ensure providers are updated before LLM processing
            if selectedTextPromptOverride != nil {
                await MainActor.run {
                    // Temporarily apply the selected text prompt to ensure providers use it
                    if let override = self.selectedTextPromptOverride {
                        self.applySelectedTextPromptOverride(override)
                    }
                }
                await updateProvidersWithSelectedTextOverride()
            }

            let prompt = await MainActor.run { self.userPrompt }
            let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == self.selectedPromptID }) }
            await controller.finish(userPrompt: prompt, activePrompt: activePrompt)

            // Restore original prompt if we had a selected text override
            await restoreOriginalPromptIfNeeded()
        }
    }

    func cancel() {
        dictationCancelled.send()
        Task {
            let session = dictationSessions.sessionID
            let wasStopping = dictationSessions.phase == .stopping
            // During startup the cancel is remembered and applied once the recorder runs.
            let cancelNow = dictationSessions.requestCancel()
            // Optimistically update UI immediately for snappy visual feedback
            await MainActor.run { 
                self.recordingStopInProgress = true
                self.isRecording = false
                self.recordingStartTimestamp = nil
                self.recordingStartInProgress = false
                self.clearActiveHermesRecording(cancelContext: true)
                self.clearActiveBeeperRecording(cancelContext: true)
                self.clearActiveCodexRecording(cancelContext: true)
            }
            await controller.cancel()
            disarmEscapeAfterTail()
            // A cancel during the release tail ends that stop's processing, which then finishes
            // the session itself.
            if cancelNow, !wasStopping {
                dictationSessions.finished(session: session)
            }

            // Restore original prompt if we had a selected text override
            await restoreOriginalPromptIfNeeded()
        }
    }

    // MARK: - Dictation sessions

    /// Starts a dictation for `promptID`. Its prompt and ASR/LLM configuration are resolved
    /// synchronously, before any async work, and applied with the recorder start in one
    /// controller step; the recorder starts first and the selected-text check runs while it
    /// records. A release or cancel that arrives during startup is applied once it is running.
    private func startDictationSession(promptID: UUID, trigger: DictationTriggerTimes) async {
        guard let session = dictationSessions.begin(promptID: promptID) else { return }
        isRecording = true
        recordingStartTimestamp = Date()
        recordingStartInProgress = true
        recordingStopInProgress = false

        // Select the hotkey's prompt now, without moving the visible sidebar.
        if selectedPromptID != promptID {
            suppressSimpleSidebarSync = true
            selectedPromptID = promptID
            applySelection()
            // The didSet runs applySelection again on a later main-actor turn; keep the sidebar
            // sync suppressed until then, off the critical path.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                self?.suppressSimpleSidebarSync = false
            }
        }
        let prompt = prompts.prompt(withID: promptID)
        let configuration = makeConfiguration(using: prompt)
        // A pending debounced update must not land mid-session with another prompt's settings.
        providerUpdateTimer?.invalidate()
        providerUpdateTimer = nil
        providerUpdateTask?.cancel()
        providerUpdateTask = nil

        await controller.toggle(
            userPrompt: prompt?.userPrompt ?? userPrompt,
            activePrompt: prompt,
            trigger: trigger,
            configuration: configuration
        )
        let started = await controller.currentState() == .recording
        if started {
            // Fast AX-only selected-text check, while recording.
            await checkAndStoreSelectedTextPromptFast()
        }
        persistPromptLibrary()
        recordingStartInProgress = false

        switch dictationSessions.startFinished(session: session, started: started) {
        case .recording:
            break
        case .stop(let stopTrigger):
            AppLog.dictation.log("Applying a stop that arrived during startup")
            await finishDictationSession(session, trigger: stopTrigger)
        case .cancel:
            AppLog.dictation.log("Applying a cancel that arrived during startup")
            await controller.cancel()
            isRecording = false
            recordingStartTimestamp = nil
            dictationSessions.finished(session: session)
        case .failed:
            // Clear the optimistic recording UI right away instead of waiting on the poll grace.
            isRecording = false
            recordingStartTimestamp = nil
        }
    }

    /// Release, second press, or toggle stop for the active session.
    private func stopDictationSession(trigger: DictationTriggerTimes) async {
        let session = dictationSessions.sessionID
        switch dictationSessions.requestStop(trigger) {
        case .stop:
            await finishDictationSession(session, trigger: trigger)
        case .deferred:
            AppLog.dictation.log("Stop requested during startup; stopping once recording")
        case .ignored:
            break
        }
    }

    private func finishDictationSession(_ session: Int, trigger: DictationTriggerTimes) async {
        let promptID = dictationSessions.promptID
        // Escape keeps cancelling through the release tail.
        escapeArmedForStop = true
        recordingStopInProgress = true
        isRecording = false
        recordingStartTimestamp = nil
        recordingStartInProgress = false

        // A selected-text prompt override applies to this stop.
        if let override = selectedTextPromptOverride {
            applySelectedTextPromptOverride(override)
            await updateProvidersWithSelectedTextOverride()
        }
        let activePrompt = prompts.first { $0.id == promptID }
        await controller.finish(
            userPrompt: userPrompt,
            activePrompt: activePrompt,
            trigger: trigger,
            onCaptureStopped: { [weak self] in
                await MainActor.run { self?.disarmEscapeAfterTail() }
            }
        )
        disarmEscapeAfterTail()
        await restoreOriginalPromptIfNeeded()
        dictationSessions.finished(session: session)
    }

    /// Hermes, Beeper and Codex stops: a repeated stop while one is finishing is dropped before
    /// it touches the UI or the Escape monitor, so it cannot disarm Escape during the first
    /// stop's release tail.
    private func beginIntegrationStop() -> Bool {
        guard !integrationStopInProgress else {
            AppLog.dictation.log("Integration stop ignored: a stop is already finishing")
            return false
        }
        integrationStopInProgress = true
        return true
    }

    /// Stops and transcribes an integration recording. The stop guard is released as soon as
    /// transcription returns (or throws), before the turn is submitted, so the next recording's
    /// stop is never refused while an agent is still answering.
    private func finishIntegrationTranscription(
        activePrompt: PromptConfiguration?,
        trigger: DictationTriggerTimes?
    ) async throws -> DictationController.TranscriptionOnlyResult? {
        defer { endIntegrationStop() }
        return try await controller.finishTranscriptionOnly(
            activePrompt: activePrompt,
            trigger: trigger,
            onCaptureStopped: { [weak self] in
                await MainActor.run { self?.disarmEscapeAfterTail() }
            }
        )
    }

    private func endIntegrationStop() {
        integrationStopInProgress = false
        disarmEscapeAfterTail()
    }

    private func disarmEscapeAfterTail() {
        guard escapeArmedForStop else { return }
        escapeArmedForStop = false
        refreshEscapeMonitor()
    }

    private func refreshEscapeMonitor() {
        let wanted = isRecording || escapeArmedForStop
        let installed = escapeKeyInterceptor != nil || escapeEventMonitor != nil
        if wanted != installed || !wanted {
            updateEscapeMonitor(isRecording: wanted)
        }
    }

    // MARK: - Parakeet residency

    static func makeDictationParakeet() -> ParakeetTranscriptionProvider {
        ParakeetTranscriptionProvider(
            modelsDirectory: AppConfig.testScratchParakeetModels,
            residency: .whileSelected,
            padsInput: true,
            keepResidentSeconds: { ParakeetKeepInMemory.current().idleSeconds }
        )
    }

    private func dictationParakeetProvider() -> ParakeetTranscriptionProvider {
        if let dictationParakeet { return dictationParakeet }
        let provider = Self.makeDictationParakeet()
        dictationParakeet = provider
        wireParakeetObservers(provider)
        return provider
    }

    /// Feeds the provider's load state to `modelStatus`, and says once which downloaded model ran
    /// when Bark Clean is selected but not downloaded.
    private func wireParakeetObservers(_ provider: ParakeetTranscriptionProvider) {
        let status = modelStatus
        Task {
            await provider.setBusyCheck(Self.idleUnloadBusyCheck(
                startupInProgress: { [weak self] in await self?.recordingStartInProgress ?? false },
                controllerState: { [weak self] in
                    guard let controller = await self?.controller else { return .idle }
                    return await controller.currentState()
                },
                meetingActive: { [weak self] in await self?.isMeetingRunning ?? false }
            ))
        }
        Task {
            await provider.setOnLivePreview { [weak self] text in
                Task { @MainActor in self?.sonioxPreviewText = text }
            }
        }
        Task {
            await provider.setRuntimeObserver { snapshot in
                Task { @MainActor in status.apply(snapshot) }
            }
        }
        Task {
            await provider.setOnModelFallback { [weak self] selected, used in
                let message = "\(selected.displayName) isn't downloaded yet, so this dictation used "
                    + "\(used.displayName). Download it in Settings → Transcription."
                await MainActor.run { self?.dictationError = message }
            }
        }
    }

    /// Qwen and Cohere Nano follow the same idle unload rules as the dictation Parakeet model.
    private func wireLocalModelBusyChecks() {
        let check = Self.idleUnloadBusyCheck(
            startupInProgress: { [weak self] in await self?.recordingStartInProgress ?? false },
            controllerState: { [weak self] in
                guard let controller = await self?.controller else { return .idle }
                return await controller.currentState()
            },
            meetingActive: { [weak self] in await self?.isMeetingRunning ?? false }
        )
        Task { await QwenASRRuntime.shared.setBusyCheck(check) }
        Task { await CohereNanoTranscriptionProvider.shared.setBusyCheck(check) }
    }

    /// Releases Cohere Nano as soon as no dictation engine or prompt override uses it.
    private func refreshCohereNanoResidency() {
        let isNano = CohereNanoTranscriptionProvider.isCohereNanoModel
        if isNano(transcriptionModel) || prompts.contains(where: { isNano($0.voiceModelOverride ?? "") }) {
            return
        }
        Task { await CohereNanoTranscriptionProvider.shared.unload(reason: "deselected") }
    }

    /// The idle unload waits while a dictation is starting (before the controller records),
    /// while the controller itself is recording, transcribing, processing or inserting
    /// (including controller-only work such as History Reprocess), or while a meeting starts
    /// or runs. Reads the controller, never the view model's mirrored status.
    nonisolated static func idleUnloadBusyCheck(
        startupInProgress: @escaping @Sendable () async -> Bool,
        controllerState: @escaping @Sendable () async -> DictationController.State,
        meetingActive: @escaping @Sendable () async -> Bool
    ) -> @Sendable () async -> Bool {
        {
            if await startupInProgress() { return true }
            if await meetingActive() { return true }
            switch await controllerState() {
            case .idle, .error: return false
            case .recording, .transcribing, .processing, .inserting: return true
            }
        }
    }

    private var isMeetingRunning: Bool {
        meetingCoordinator.activeSessionID != nil || meetingCoordinator.isStarting
    }

    /// "Keep model in memory" changed: restart the idle clock under the new duration.
    func keepModelInMemoryDidChange() {
        Task { await QwenASRRuntime.shared.keepInMemoryDidChange() }
        Task { await CohereNanoTranscriptionProvider.shared.scheduleIdleUnload() }
        guard let provider = dictationParakeet else { return }
        Task { await provider.scheduleIdleUnload() }
    }

    /// Parakeet is selected when it is the dictation engine or a prompt's voice override.
    private var parakeetIsSelected: Bool {
        if transcriptionModel.lowercased().contains("parakeet") { return true }
        return prompts.contains { $0.voiceModelOverride?.lowercased().contains("parakeet") == true }
    }

    /// Loads the selected Parakeet backend in the background (and keeps it) while Parakeet is
    /// selected; unloads it when another engine is chosen. Re-runs on a Parakeet model switch.
    private func refreshParakeetResidency() {
        // Unit tests never load the shared models in the background.
        guard !AppConfig.isTestRun || AppConfig.runsModelTests else { return }
        let selected = parakeetIsSelected
        let kind = ParakeetModelKind.selected
        guard selected != parakeetResidencySelected || (selected && kind != parakeetResidencyKind) else {
            return
        }
        parakeetResidencySelected = selected
        parakeetResidencyKind = kind
        guard selected || dictationParakeet != nil else { return }
        let provider = dictationParakeetProvider()
        // Chained so a quick deselect/select pair reaches the provider in order.
        let previous = parakeetResidencyTask
        parakeetResidencyTask = Task {
            await previous?.value
            await provider.setSelected(selected)
        }
    }

    /// `parakeet.version` changed (Settings, or another Mac through sync) while the engine stayed
    /// the same: rebuild the controller's configuration, which names the concrete model.
    private func refreshConfigurationForParakeetModelChange() {
        let kind = ParakeetModelKind.selected
        guard let configured = configuredParakeetKind, configured != kind else { return }
        updateProviders()
    }

    /// A model finished downloading: re-read the files and, if it is the dictation model, load
    /// it in the background now rather than on the next dictation.
    private func modelFilesDidDownload(_ model: LocalTranscriptionModel) {
        if model == .cohereNano {
            guard simpleVoiceEngine == .cohereNanoLocal else { return }
            Task { await CohereNanoTranscriptionProvider.shared.warmUp() }
            return
        }
        if model == .qwen {
            // Fresh Qwen weights: drop any unhealthy engine and verify them now if Qwen is chosen.
            guard simpleVoiceEngine == .qwenLocal else { return }
            Task {
                await QwenASRRuntime.shared.resetForReload(reason: "weights downloaded")
                try? await QwenASRRuntime.shared.warmUp()
            }
            return
        }
        guard parakeetResidencySelected == true, let provider = dictationParakeet else { return }
        let previous = parakeetResidencyTask
        parakeetResidencyTask = Task {
            await previous?.value
            await provider.setSelected(true)
        }
    }

    // MARK: - Transcription choice

    /// The transcription model a dictation with `prompt` starts with. `parakeet-local` names the
    /// selected Parakeet model (`selectedParakeet`) now, so changing it mid-recording applies to the
    /// next dictation; a prompt's explicit model is kept as is.
    func sessionVoiceModel(
        for prompt: PromptConfiguration?
    ) -> (model: String, selectedParakeet: ParakeetModelKind?) {
        let voiceModel = resolvedVoiceModel(for: prompt)
        guard voiceModel.lowercased().contains("parakeet"),
              ParakeetModelKind(modelIdentifier: voiceModel) == nil else { return (voiceModel, nil) }
        let selected = ParakeetModelKind.selected
        return (ParakeetModelKind.sessionModelIdentifier(for: voiceModel, selected: selected), selected)
    }

    /// The choice the Settings picker shows, read from `simple.voiceEngine` and
    /// `parakeet.version` without writing either.
    var transcriptionChoice: TranscriptionChoice {
        TranscriptionChoice.current(
            engine: simpleVoiceEngine,
            storedParakeetVersion: AppConfig.defaults.string(forKey: ParakeetModelKind.defaultsKey)
        )
    }

    /// Applies a picker choice as one synchronous step: the Parakeet model (if any) and the
    /// engine are both stored before providers refresh once, so nothing in between can see one
    /// without the other. A choice of the current selection writes nothing.
    func selectTranscriptionChoice(_ choice: TranscriptionChoice) {
        guard choice != transcriptionChoice else { return }
        let defaults = AppConfig.defaults
        if let kind = choice.parakeetModel {
            if defaults.string(forKey: ParakeetModelKind.defaultsKey) != kind.rawValue {
                defaults.set(kind.rawValue, forKey: ParakeetModelKind.defaultsKey)
            }
            if kind == .barkClean { ParakeetModelDefaults.dismissRecommendation(defaults: defaults) }
        }
        let engine = choice.engine
        if simpleVoiceEngine != engine {
            let previous = simpleVoiceEngine
            simpleVoiceEngine = engine
            // Run the side effects now; the didSet's deferred hop then finds them done.
            simpleVoiceEngineDidChange(oldValue: previous)
        } else {
            // Same engine, another Parakeet model: rebuild the configuration that names it.
            updateProvidersImmediately()
        }
        refreshParakeetResidency()
    }

    private func startParakeetResidencyMonitoring() {
        // The Parakeet model picker writes `parakeet.version` straight to defaults.
        parakeetDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshParakeetResidency()
                self?.refreshConfigurationForParakeetModelChange()
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                await CohereNanoTranscriptionProvider.shared.unload(reason: "memory pressure")
                guard let provider = self?.dictationParakeet else { return }
                AppLog.dictation.log("Memory pressure warning; unloading Parakeet")
                await provider.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
        refreshParakeetResidency()
    }

    private func updateEscapeMonitor(isRecording: Bool) {
        // Remove any existing listeners first
        if let m = escapeEventMonitor { NSEvent.removeMonitor(m) }
        escapeEventMonitor = nil
        escapeKeyInterceptor?.stop()
        escapeKeyInterceptor = nil

        guard isRecording else { return }

        // Prefer a CGEventTap so we can swallow Escape globally while recording
        // Ensure we have Accessibility trust (required to intercept/modify events)
        if requestAccessibilityTrustIfNeeded() {
            let interceptor = EscapeKeyInterceptor()
            interceptor.onEscape = { [weak self] in
                Task { @MainActor in self?.cancel() }
            }
            if interceptor.start() {
                escapeKeyInterceptor = interceptor
                return
            }
        }

        // Fallback: monitor (cannot suppress) if tap could not be installed
        escapeEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] (event: NSEvent) in
            guard let self = self else { return }
            if event.keyCode == 53 { // kVK_Escape
                self.cancel()
            }
        }
    }

    // Request Accessibility permission (AX) so we can install a non-listen-only event tap.
    // Returns true if trusted (either already or after prompting), false otherwise.
    private func requestAccessibilityTrustIfNeeded() -> Bool {
        AccessibilityTrust.requestIfNeeded()
    }

    // MARK: - Global Escape interceptor (CGEventTap)
    // Lives in the same file to avoid Xcode project changes.
    private final class EscapeKeyInterceptor {
        private var eventTap: CFMachPort?
        private var runLoopSource: CFRunLoopSource?
        var onEscape: (() -> Void)?

        func start() -> Bool {
            // Create an event tap at the head so we can intercept before delivery
            let mask = (1 << CGEventType.keyDown.rawValue)
            let callback: CGEventTapCallBack = { proxy, type, event, refcon in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<EscapeKeyInterceptor>.fromOpaque(refcon).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = me.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                guard type == .keyDown else { return Unmanaged.passUnretained(event) }
                let keycode = event.getIntegerValueField(.keyboardEventKeycode)
                if keycode == 53 { // kVK_Escape
                    me.onEscape?()
                    // Swallow Escape so it doesn't reach the focused app
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }

            // Pass self via refcon so callback can reach our closure
            let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

            guard let tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(mask),
                callback: callback,
                userInfo: refcon
            ) else { return false }

            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                CFMachPortInvalidate(tap)
                return false
            }
            eventTap = tap
            runLoopSource = source

            CFRunLoopAddSource(CFRunLoopGetMain(), source, CFRunLoopMode.commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }

        func stop() {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
            }
            eventTap = nil
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, CFRunLoopMode.commonModes)
            }
            runLoopSource = nil
        }
    }

    func saveGroqApiKey(_ value: String) {
        guard KeychainService.isPlausibleGroqAPIKey(value) else {
            settingsNotice = KeychainServiceError.invalidGroqKey.localizedDescription
            return
        }

        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.groqAPIKeyAlias)
            settingsNotice = "Groq API key saved."
            transcriptionProviderCache.removeValue(forKey: "groq-streaming")
            transcriptionProviderCache.removeValue(forKey: AppConfig.defaultTranscriptionModel)
        } catch {
            settingsNotice = "Could not save Groq API key: \(error.localizedDescription)"
        }
    }

    func saveOpenRouterKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.openrouterAPIKeyAlias)
            settingsNotice = "OpenRouter API key saved."
            NotificationCenter.default.post(name: .llmCredentialsDidChange, object: nil)
        } catch {
            settingsNotice = "Could not save OpenRouter API key: \(error.localizedDescription)"
        }
    }

    func saveVercelGatewayKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.vercelGatewayAPIKeyAlias)
            settingsNotice = "Vercel AI Gateway API key saved."
            NotificationCenter.default.post(name: .llmCredentialsDidChange, object: nil)
        } catch {
            settingsNotice = "Could not save Vercel AI Gateway API key: \(error.localizedDescription)"
        }
    }

    func saveSonioxApiKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.sonioxAPIKeyAlias)
            settingsNotice = "Soniox API key saved."
        } catch {
            settingsNotice = "Could not save Soniox API key: \(error.localizedDescription)"
            return
        }
        // Clear the cached provider so it gets recreated with the new key
        transcriptionProviderCache.removeValue(forKey: "soniox-streaming")
    }

    func saveXaiApiKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.xaiAPIKeyAlias)
            settingsNotice = "xAI API key saved."
            transcriptionProviderCache.removeValue(forKey: AppConfig.defaultXAITranscriptionModel)
            transcriptionProviderCache.removeValue(forKey: AppConfig.defaultXAIStreamingTranscriptionModel)
        } catch {
            settingsNotice = "Could not save xAI API key: \(error.localizedDescription)"
        }
    }

    func saveCohereApiKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.cohereAPIKeyAlias)
            settingsNotice = "Cohere API key saved."
            for model in CohereTranscriptionProvider.models {
                transcriptionProviderCache.removeValue(forKey: model)
            }
        } catch {
            settingsNotice = "Could not save Cohere API key: \(error.localizedDescription)"
        }
    }

    private func updatePasteShortcut() {
        AppConfig.defaults.set(pasteShortcut.keyCode, forKey: "pasteShortcut.keyCode")
        AppConfig.defaults.set(pasteShortcut.modifiers, forKey: "pasteShortcut.modifiers")
        hotkeys.pasteShortcut = pasteShortcut
    }

    private func updateInsertion() {
        AppConfig.defaults.set(useAXInsertion, forKey: "insertion.useAX")
        // Propagate to the live InsertionService inside the controller so the toggle takes
        // effect immediately instead of only after the next app launch.
        let enabled = useAXInsertion
        Task { await controller.setUseAXInsertion(enabled) }
    }

    // MARK: - Prompt management

    func addPrompt() {
        let baseName = "Prompt"
        var counter = 1
        var candidate = "\(baseName) \(counter)"
        let existingNames = Set(prompts.map { $0.name.lowercased() })
        while existingNames.contains(candidate.lowercased()) {
            counter += 1
            candidate = "\(baseName) \(counter)"
        }
        let newPrompt = PromptConfiguration(name: candidate, systemPrompt: AppConfig.defaultSystemPromptTemplate, userPrompt: "")
        prompts.append(newPrompt)
        selectedPromptID = newPrompt.id
    }

    func deletePrompt(id: UUID) {
        guard prompts.count > 1 else { return }
        if let idx = prompts.firstIndex(where: { $0.id == id }) {
            prompts.remove(at: idx)
            if selectedPromptID == id {
                selectedPromptID = prompts.first?.id
            }
        }
    }

    func clearConversationHistory(for promptID: UUID) {
        Task {
            await controller.clearConversationHistory(for: promptID)
        }
    }

    func updatePrompt(_ updated: PromptConfiguration) {
        guard let idx = prompts.firstIndex(where: { $0.id == updated.id }) else { return }
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            systemPrompt = updated.systemPrompt
            userPrompt = updated.userPrompt
        }
    }

    func movePrompt(id: UUID, to destinationIndex: Int) {
        guard let currentIndex = prompts.firstIndex(where: { $0.id == id }) else { return }
        let prompt = prompts.remove(at: currentIndex)
        let targetIndex = max(0, min(destinationIndex, prompts.count))
        prompts.insert(prompt, at: targetIndex)
    }

    func renamePrompt(id: UUID, to newName: String) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if prompts[idx].name == trimmed { return }
        var updated = prompts[idx]
        updated.name = trimmed
        prompts[idx] = updated
    }

    func updateShortcut(for id: UUID, to shortcut: HotkeyManager.Shortcut?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        updated.shortcut = shortcut
        if shortcut != nil { updated.selection = nil }
        var newPrompts = prompts
        newPrompts[idx] = updated

        if let shortcut {
            for i in newPrompts.indices where i != idx {
                if newPrompts[i].shortcut == shortcut {
                    newPrompts[i].shortcut = nil
                }
            }
        }

        prompts = newPrompts
    }

    func updateSelection(for id: UUID, to selection: HotkeyManager.Selection?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        updated.selection = selection
        if selection != nil { updated.shortcut = nil }
        var newPrompts = prompts
        newPrompts[idx] = updated

        if let selection {
            for i in newPrompts.indices where i != idx {
                if newPrompts[i].selection == selection {
                    newPrompts[i].selection = nil
                }
            }
        }

        prompts = newPrompts
    }

    func resolvedOpenRouterRouting(for prompt: PromptConfiguration?) -> String {
        if let override = prompt?.openrouterRoutingOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return openrouterRouting
    }

    func updateOpenRouterRoutingOverride(for id: UUID, to routing: String?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        updated.openrouterRoutingOverride = routing
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func resolvedOpenRouterReasoning(for prompt: PromptConfiguration?) -> OpenRouterReasoningMode {
        prompt?.openrouterReasoningOverride ?? openrouterReasoning
    }

    func updateOpenRouterReasoningOverride(for id: UUID, to reasoning: OpenRouterReasoningMode?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        updated.openrouterReasoningOverride = reasoning
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func updateVoiceOverride(for id: UUID, model overrideModel: String?, language overrideLanguage: String?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        let normalizedModel = overrideModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLanguage = overrideLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelValue = (normalizedModel?.isEmpty ?? true) ? nil : normalizedModel
        let languageValue = (normalizedLanguage?.isEmpty ?? true) ? nil : normalizedLanguage
        var updated = prompts[idx]
        if updated.voiceModelOverride == modelValue && updated.voiceLanguageOverride == languageValue {
            return
        }
        updated.voiceModelOverride = modelValue
        updated.voiceLanguageOverride = languageValue
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func updateScreenContextOverride(for id: UUID, to override: Bool?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        if updated.screenContextOverride == override {
            return
        }
        updated.screenContextOverride = override
        if override == false {
            updated.screenContextCaptureOverride = nil
        }
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func updateClipboardContextOverride(for id: UUID, to override: Bool?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        if updated.clipboardContextOverride == override {
            return
        }
        updated.clipboardContextOverride = override
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func updateScreenContextCaptureOverride(for id: UUID, to override: ScreenContextCaptureMode?) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[idx]
        if updated.screenContextCaptureOverride == override {
            return
        }
        updated.screenContextCaptureOverride = override
        prompts[idx] = updated
        if updated.id == selectedPromptID {
            updateProviders()
        }
    }

    func selectPrompt(id: UUID) {
        guard prompts.contains(where: { $0.id == id }) else { return }
        selectedPromptID = id
    }

    func getSelectedTextPrompt() -> PromptConfiguration? {
        return prompts.first(where: { $0.triggerOnSelectedText })
    }

    func updateTriggerOnSelectedText(for id: UUID, to enabled: Bool) {
        guard let idx = prompts.firstIndex(where: { $0.id == id }) else { return }

        var newPrompts = prompts

        if enabled {
            // First, clear the flag from all other prompts to maintain exclusivity
            for i in newPrompts.indices {
                newPrompts[i].triggerOnSelectedText = false
            }
        }

        // Set the flag for the target prompt
        newPrompts[idx].triggerOnSelectedText = enabled

        prompts = newPrompts
    }

    private func restoreOriginalPromptIfNeeded() async {
        if selectedTextPromptOverride != nil {
            selectedTextPromptOverride = nil

            // Restore the originally selected prompt
            await MainActor.run {
                if let originalPrompt = self.prompts.prompt(withID: self.selectedPromptID) ?? self.prompts.first {
                    self.isApplyingPromptFromSelection = true
                    self.systemPrompt = originalPrompt.systemPrompt
                    self.userPrompt = originalPrompt.userPrompt
                    self.isApplyingPromptFromSelection = false
                }
            }
            updateProviders()
        }
    }

    private func applySelectedTextPromptOverride(_ prompt: PromptConfiguration) {
        selectedTextPromptOverride = prompt
        isApplyingPromptFromSelection = true
        systemPrompt = prompt.systemPrompt
        userPrompt = prompt.userPrompt
        isApplyingPromptFromSelection = false
    }

    private func clearSelectedTextFallbackTask(id: UUID) {
        if selectedTextFallbackTaskID == id {
            selectedTextFallbackTaskID = nil
        }
    }

    private func checkAndStoreSelectedTextPromptFast() async {
        let screenContext = ScreenContextService()

        // Fast AX-only check (no 600ms pasteboard fallback)
        let selectedText = screenContext.selectedTextFast()
        let hasSelectedText = !(selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        if hasSelectedText, let selectedTextPrompt = getSelectedTextPrompt() {
            // Store override WITHOUT calling updateProviders() to avoid restart
            applySelectedTextPromptOverride(selectedTextPrompt)
            selectedTextFallbackTaskID = nil
        } else {
            selectedTextPromptOverride = nil

            // Kick off slower fallback without delaying recording start
            let taskID = UUID()
            selectedTextFallbackTaskID = taskID

            Task.detached(priority: .utility) { [weak self] in
                let screenContext = ScreenContextService()
                let fallbackText = screenContext.selectedText()
                let trimmed = fallbackText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                guard !trimmed.isEmpty else {
                    await MainActor.run { self?.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                guard let self else {
                    await MainActor.run { self?.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                // Ensure this result is still relevant for the latest request
                guard await self.selectedTextFallbackTaskID == taskID else {
                    await MainActor.run { self.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                // Don't override if we already have a selected text prompt override from fast detection
                guard await self.selectedTextPromptOverride == nil else {
                    await MainActor.run { self.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                guard let selectedTextPrompt = await self.getSelectedTextPrompt() else {
                    await MainActor.run { self.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                guard await self.isRecording else {
                    await MainActor.run { self.clearSelectedTextFallbackTask(id: taskID) }
                    return
                }

                await self.applySelectedTextPromptOverride(selectedTextPrompt)
                await MainActor.run { self.clearSelectedTextFallbackTask(id: taskID) }
            }
        }
    }

    private func persistAndUpdate() {
        // While iCloud sync applies a received batch, UserDefaults already holds every new
        // value; persisting here would write stale cached siblings over them.
        if isApplyingSyncedSettings { return }
        AppConfig.defaults.set(transcriptionModel, forKey: "transcription.model")
        AppConfig.defaults.set(llmEnabled, forKey: "llm.enabled")
        AppConfig.defaults.set(screenContextEnabled, forKey: "screenContext.enabled")
        AppConfig.defaults.set(screenContextCaptureMode.rawValue, forKey: "screenContext.captureMode")
        AppConfig.defaults.set(clipboardContextEnabled, forKey: "clipboardContext.enabled")

        AppConfig.defaults.set(llmModel, forKey: "llm.model")
        AppConfig.defaults.set(openrouterRouting, forKey: "llm.openrouter.routing")
        AppConfig.defaults.set(openrouterReasoning.rawValue, forKey: "llm.openrouter.reasoning")
        AppConfig.defaults.set(vocabCustom, forKey: "vocab.custom")
        AppConfig.defaults.set(vocabSpelling, forKey: "vocab.spelling")
        updateProviders()
    }

    private func persistPromptLibrary() {
        if isApplyingPromptFromSelection { return }
        persistSimplePromptSelection()
    }

    // MARK: - Simple Mode Helpers

    private func simpleSettings(for kind: SimplePromptKind) -> SimplePromptSettings {
        switch kind {
        case .dictation: return simpleDictationSettings
        case .command: return simpleCommandSettings
        }
    }

    private func withSimpleSidebarSyncSuppressed(_ action: () -> Void) {
        let previous = suppressSimpleSidebarSync
        suppressSimpleSidebarSync = true
        action()
        suppressSimpleSidebarSync = previous
    }

    /// Editable form: an emptied Header, Rules or Footer stays empty (issue #42). Defaults are
    /// applied only when the prompt is composed, in `buildSimplePromptConfigurations()`.
    private func sanitizedSimpleSettings(_ settings: SimplePromptSettings, for kind: SimplePromptKind) -> SimplePromptSettings {
        SimpleModeDefaults.editableSettings(settings, for: kind)
    }

    private func applySimpleSettings(_ settings: SimplePromptSettings, for kind: SimplePromptKind) {
        let sanitized = sanitizedSimpleSettings(settings, for: kind)
        switch kind {
        case .dictation:
            guard simpleDictationSettings != sanitized else { return }
            simpleDictationSettings = sanitized
        case .command:
            guard simpleCommandSettings != sanitized else { return }
            simpleCommandSettings = sanitized
        }
    }

    func setSimpleScreenContext(_ value: Bool, for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        guard settings.enableScreenContext != value else { return }
        settings.enableScreenContext = value
        applySimpleSettings(settings, for: kind)
    }

    func setSimpleClipboard(_ value: Bool, for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        guard settings.enableClipboardContext != value else { return }
        settings.enableClipboardContext = value
        applySimpleSettings(settings, for: kind)
    }

    func setSimpleSelectedText(_ value: Bool, for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        guard settings.enableSelectedText != value else { return }
        settings.enableSelectedText = value
        applySimpleSettings(settings, for: kind)
    }

    func setSimpleActiveTextField(_ value: Bool, for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        guard settings.enableActiveTextField != value else { return }
        settings.enableActiveTextField = value
        applySimpleSettings(settings, for: kind)
    }

    func setSimpleSelection(_ selection: HotkeyManager.Selection?, for kind: SimplePromptKind) {
        if let selection, selection == hermesSelection {
            settingsNotice = "That shortcut is already assigned to Hermes."
            return
        }
        var settings = simpleSettings(for: kind)
        guard settings.selection != selection else { return }
        settings.selection = selection
        applySimpleSettings(settings, for: kind)
    }

    func updateSimpleHeader(kind: SimplePromptKind, text: String) {
        var settings = simpleSettings(for: kind)
        guard settings.header != text else { return }
        settings.header = text
        applySimpleSettings(settings, for: kind)
    }

    func updateSimpleFooter(kind: SimplePromptKind, text: String) {
        var settings = simpleSettings(for: kind)
        guard settings.footer != text else { return }
        settings.footer = text
        applySimpleSettings(settings, for: kind)
    }

    /// iCloud settings sync: runs `apply` (which assigns received values to cached properties)
    /// without `persistAndUpdate()` writing the not-yet-updated siblings back to UserDefaults,
    /// then rebuilds providers once for the whole batch.
    func withSyncedSettingsBatch(_ apply: () -> Void) {
        isApplyingSyncedSettings = true
        apply()
        isApplyingSyncedSettings = false
        updateProviders()
    }

    /// iCloud settings sync: re-reads the synced settings whose loaders are private to this
    /// file. The rest are handled in `SettingsSyncLiveApply.swift`.
    func reloadFileScopedSyncedSettings(changedKeys keys: Set<String>) {
        if keys.contains(SimpleDefaultsKey.dictationSettings) {
            applySimpleSettings(Self.loadSimpleSettings(for: .dictation), for: .dictation)
        }
        if keys.contains(SimpleDefaultsKey.commandSettings) {
            applySimpleSettings(Self.loadSimpleSettings(for: .command), for: .command)
        }
        if keys.contains(SimpleDefaultsKey.dictationPromptTemplates) {
            let templates = Self.loadCustomDictationPromptTemplates()
            if customDictationPromptTemplates != templates { customDictationPromptTemplates = templates }
        }
        if keys.contains(Self.favoriteOpenRouterModelsKey) {
            let favorites = Self.loadFavoriteOpenRouterModels()
            if favoriteOpenRouterModels != favorites { favoriteOpenRouterModels = favorites }
        }
        if keys.contains(SimpleDefaultsKey.customModels) {
            let models = Self.loadSimpleCustomModels()
            if simpleCustomModels != models { simpleCustomModels = models }
        }
        if keys.contains(SimpleDefaultsKey.llmEnabled) {
            let enabled = Self.loadSimpleLLMEnabled()
            if simpleLLMEnabled != enabled { simpleLLMEnabled = enabled }
        }
        if keys.contains("llm.openrouter.reasoning") {
            let reasoning = Self.loadOpenRouterReasoning()
            if openrouterReasoning != reasoning { openrouterReasoning = reasoning }
        }
        if keys.contains(SimpleDefaultsKey.hermesSelection) {
            let selection = Self.loadHermesSelection()
            if hermesSelection != selection { hermesSelection = selection }
        }
        if keys.contains(SimpleDefaultsKey.beeperSelection) {
            let selection = Self.loadBeeperSelection()
            if beeperSelection != selection { beeperSelection = selection }
        }
        if keys.contains(SimpleDefaultsKey.codexSelection) {
            let selection = Self.loadCodexSelection()
            if codexSelection != selection { codexSelection = selection }
        }
    }

    func restoreSimpleHeader(for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        settings.header = SimpleModeDefaults.systemHeader(for: kind)
        applySimpleSettings(settings, for: kind)
    }

    func restoreSimpleFooter(for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        settings.footer = SimpleModeDefaults.systemFooter(for: kind)
        applySimpleSettings(settings, for: kind)
    }

    func updateSimpleRules(kind: SimplePromptKind, text: String) {
        var settings = simpleSettings(for: kind)
        if settings.rules == text { return }
        settings.rules = text
        applySimpleSettings(settings, for: kind)
    }

    func restoreSimpleRules(for kind: SimplePromptKind) {
        var settings = simpleSettings(for: kind)
        settings.rules = SimpleModeDefaults.defaultRules(for: kind)
        applySimpleSettings(settings, for: kind)
    }

    func applyDictationPromptTemplate(id: UUID) {
        guard let template = dictationPromptTemplates.first(where: { $0.id == id }) else { return }
        selectedDictationPromptTemplateID = id
        var settings = simpleSettings(for: .dictation)
        settings.rules = template.rules
        settings.footer = template.footer
        applySimpleSettings(settings, for: .dictation)
    }

    func saveCurrentDictationPromptTemplate(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let template = SimplePromptTemplate(
            name: trimmed,
            rules: simpleDictationSettings.rules,
            footer: simpleDictationSettings.footer
        )
        customDictationPromptTemplates.append(template)
        selectedDictationPromptTemplateID = template.id
    }

    func updateDictationPromptTemplate(id: UUID, name: String, rules: String, footer: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = customDictationPromptTemplates.firstIndex(where: { $0.id == id }) else { return }
        customDictationPromptTemplates[index].name = trimmed
        customDictationPromptTemplates[index].rules = rules
        customDictationPromptTemplates[index].footer = footer

        if selectedDictationPromptTemplateID == id {
            applyDictationPromptTemplate(id: id)
        }
    }

    func deleteDictationPromptTemplate(id: UUID) {
        guard customDictationPromptTemplates.contains(where: { $0.id == id }) else { return }
        customDictationPromptTemplates.removeAll { $0.id == id }
        if selectedDictationPromptTemplateID == id {
            selectedDictationPromptTemplateID = nil
        }
    }

    func addCustomSimpleModel(id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if simpleCustomModels.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return }
        simpleCustomModels.append(trimmed)
        simpleSelectedModel = trimmed
    }

    func removeCustomSimpleModel(id: String) {
        simpleCustomModels.removeAll { $0.caseInsensitiveCompare(id) == .orderedSame }
        if simpleSelectedModel.caseInsensitiveCompare(id) == .orderedSame {
            simpleSelectedModel = SimpleModeDefaults.defaultModelID
        }
    }
    
    func addFavoriteOpenRouterModel(id: String, name: String) {
        guard !favoriteOpenRouterModels.contains(where: { $0.id.lowercased() == id.lowercased() }) else { return }
        let favorite = FavoriteOpenRouterModel(id: id, name: name)
        favoriteOpenRouterModels.append(favorite)
    }
    
    func removeFavoriteOpenRouterModel(id: String) {
        favoriteOpenRouterModels.removeAll { $0.id.lowercased() == id.lowercased() }
        if simpleSelectedModel.lowercased() == id.lowercased(), let first = favoriteOpenRouterModels.first {
            simpleSelectedModel = first.id
        } else if favoriteOpenRouterModels.isEmpty {
            simpleSelectedModel = SimpleModeDefaults.defaultModelID
        }
    }
    
    func setActiveOpenRouterModel(id: String) {
        simpleSelectedModel = id
    }

    func compareRawTextAcrossModels(_ rawText: String,
                                    models: [FavoriteOpenRouterModel],
                                    reasoningByModel: [String: OpenRouterReasoningMode],
                                    runConcurrently: Bool) async -> [ModelComparisonResult] {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !models.isEmpty else { return [] }

        let prompt = prompts.first(where: { $0.id == SimplePromptKind.dictation.promptID })
        let systemTemplate = prompt?.systemPrompt
            ?? SimplePromptComposer.systemPrompt(
                settings: SimpleModeDefaults.effectiveSettings(simpleDictationSettings, for: .dictation)
            )
        let renderedSystem = systemTemplate
        let userMessage = PromptBuilder.buildUserMessage(
            transcription: trimmed,
            selectedText: nil,
            activeTextField: nil,
            appName: nil,
            screenContents: nil,
            customVocabulary: vocabCustom
        )
        let comparisonPrompt = prompt?.userPrompt ?? userPrompt
        let timeout = max(5, min(120, transcriptionTimeoutSeconds))
        let temperature = llmTemperature
        let spellingRules = vocabSpelling
        let routing = resolvedOpenRouterRouting(for: prompt)

        let requests = models.map { favorite in
            ModelComparisonRequest(
                model: favorite,
                reasoning: reasoningByModel[favorite.id] ?? .off
            )
        }

        if runConcurrently {
            return await withTaskGroup(of: ModelComparisonResult.self) { group in
                for request in requests {
                    group.addTask {
                        await Self.runModelComparison(
                            request: request,
                            userMessage: userMessage,
                            userPrompt: comparisonPrompt,
                            systemPrompt: renderedSystem,
                            timeout: timeout,
                            temperature: temperature,
                            spellingRules: spellingRules,
                            routing: routing
                        )
                    }
                }

                var results: [ModelComparisonResult] = []
                for await result in group {
                    results.append(result)
                }
                return results.sorted { lhs, rhs in
                    guard let lhsIndex = requests.firstIndex(where: { $0.model.id == lhs.modelID }),
                          let rhsIndex = requests.firstIndex(where: { $0.model.id == rhs.modelID }) else {
                        return lhs.modelName < rhs.modelName
                    }
                    return lhsIndex < rhsIndex
                }
            }
        }

        var results: [ModelComparisonResult] = []
        for request in requests {
            let result = await Self.runModelComparison(
                request: request,
                userMessage: userMessage,
                userPrompt: comparisonPrompt,
                systemPrompt: renderedSystem,
                timeout: timeout,
                temperature: temperature,
                spellingRules: spellingRules,
                routing: routing
            )
            results.append(result)
        }
        return results
    }
    
    private func persistFavoriteOpenRouterModels() {
        if let data = try? JSONEncoder().encode(favoriteOpenRouterModels) {
            AppConfig.defaults.set(data, forKey: Self.favoriteOpenRouterModelsKey)
        }
    }

    private func persistSimpleSettings(kind: SimplePromptKind, settings: SimplePromptSettings) {
        let sanitized = sanitizedSimpleSettings(settings, for: kind)
        let key = (kind == .dictation) ? SimpleDefaultsKey.dictationSettings : SimpleDefaultsKey.commandSettings
        if let data = try? JSONEncoder().encode(sanitized) {
            AppConfig.defaults.set(data, forKey: key)
        }
    }

    private func persistSimpleCustomModels() {
        var seen: Set<String> = []
        let cleaned = simpleCustomModels.compactMap { entry -> String? in
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return nil }
            seen.insert(key)
            return trimmed
        }
        if cleaned != simpleCustomModels {
            simpleCustomModels = cleaned
            return
        }
        AppConfig.defaults.set(cleaned, forKey: SimpleDefaultsKey.customModels)
        applySimplePrompts()
    }

    private func persistCustomDictationPromptTemplates() {
        if let data = try? JSONEncoder().encode(customDictationPromptTemplates) {
            AppConfig.defaults.set(data, forKey: SimpleDefaultsKey.dictationPromptTemplates)
        }
    }

    private func simpleVoiceEngineDidChange(oldValue: SimpleVoiceEngine) {
        if simpleVoiceEngine == oldValue { return }
        // Already handled synchronously (`selectTranscriptionChoice`) and stored.
        if simpleVoiceEngine == handledVoiceEngine,
           AppConfig.defaults.string(forKey: SimpleDefaultsKey.voiceEngine) == simpleVoiceEngine.rawValue {
            return
        }
        handledVoiceEngine = simpleVoiceEngine
        AppConfig.defaults.set(simpleVoiceEngine.rawValue, forKey: SimpleDefaultsKey.voiceEngine)
        transcriptionModel = Self.voiceModel(
            for: simpleVoiceEngine,
            openRouterModel: openRouterTranscriptionModel
        )
        applySimplePrompts()
    }

    private func simpleModelDidChange(oldValue: String) {
        let trimmed = simpleSelectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let final = trimmed.isEmpty ? SimpleModeDefaults.defaultModelID : trimmed
        if final != simpleSelectedModel {
            simpleSelectedModel = final
            return
        }
        if final == oldValue { return }
        AppConfig.defaults.set(final, forKey: SimpleDefaultsKey.selectedModel)
        llmModel = final
        suppressSimpleSidebarSync = true
        applySimplePrompts()
        suppressSimpleSidebarSync = false
    }

    private func simpleLLMEnabledDidChange(oldValue: Bool) {
        if simpleLLMEnabled == oldValue { return }
        AppConfig.defaults.set(simpleLLMEnabled, forKey: SimpleDefaultsKey.llmEnabled)
        llmEnabled = simpleLLMEnabled
        updateProviders()
    }

    private func simpleSidebarSelectionDidChange(oldValue: SimpleSidebarItem) {
        if simpleSidebarSelection == oldValue { return }
        if !isUpdatingSimpleSidebar {
            persistSimpleSidebarSelection()
        }
        guard let kind = promptKind(forSidebar: simpleSidebarSelection) else { return }
        let targetID = kind.promptID
        guard selectedPromptID != targetID else { return }
        isApplyingPromptFromSelection = true
        selectedPromptID = targetID
        if let prompt = prompts.first(where: { $0.id == targetID }) {
            systemPrompt = prompt.systemPrompt
            userPrompt = prompt.userPrompt
        }
        isApplyingPromptFromSelection = false
    }

    private func persistSimpleSidebarSelection() {
        AppConfig.defaults.set(simpleSidebarSelection.rawValue, forKey: SimpleDefaultsKey.sidebar)
    }

    private func simpleSettingsDidChange(kind: SimplePromptKind, oldValue: SimplePromptSettings) {
        let current = simpleSettings(for: kind)
        if current == oldValue { return }
        persistSimpleSettings(kind: kind, settings: current)
        screenContextEnabled = simpleShouldEnableScreenContext()
        clipboardContextEnabled = simpleShouldEnableClipboard()
        if screenContextCaptureMode != .text {
            screenContextCaptureMode = .text
        }
        applySimplePrompts()
    }

    private func persistSimplePromptSelection() {
        if shouldSyncSidebar(),
           !suppressSimpleSidebarSync,
           let sidebar = sidebarItem(forPromptID: selectedPromptID),
           simpleSidebarSelection != sidebar {
            isUpdatingSimpleSidebar = true
            simpleSidebarSelection = sidebar
            isUpdatingSimpleSidebar = false
        }
        persistSimpleSidebarSelection()
    }

    private func shouldSyncSidebar() -> Bool {
        return simpleSidebarSelection == .dictation || simpleSidebarSelection == .command
    }
    
    private func sidebarItem(forPromptID id: UUID?) -> SimpleSidebarItem? {
        guard let id else { return nil }
        if id == SimplePromptKind.dictation.promptID { return .dictation }
        if id == SimplePromptKind.command.promptID { return .command }
        return nil
    }

    private func promptKind(forSidebar item: SimpleSidebarItem) -> SimplePromptKind? {
        switch item {
        case .dictation: return .dictation
        case .command: return .command
        case .vocabulary, .history, .comparison, .hermes, .meetings:
            return nil
        }
    }

    private func buildSimplePromptConfigurations() -> [PromptConfiguration] {
        let dictation = SimpleModeDefaults.effectiveSettings(simpleDictationSettings, for: .dictation)
        let command = SimpleModeDefaults.effectiveSettings(simpleCommandSettings, for: .command)
        let voiceModel = Self.voiceModel(
            for: simpleVoiceEngine,
            openRouterModel: openRouterTranscriptionModel
        )
        return [
            SimplePromptComposer.configuration(
                for: .dictation,
                settings: dictation,
                llmModel: simpleSelectedModel,
                voiceModel: voiceModel
            ),
            SimplePromptComposer.configuration(
                for: .command,
                settings: command,
                llmModel: simpleSelectedModel,
                voiceModel: voiceModel
            )
        ]
    }

    private func simpleShouldEnableScreenContext() -> Bool {
        simpleDictationSettings.enableScreenContext || simpleCommandSettings.enableScreenContext
    }

    private func simpleShouldEnableClipboard() -> Bool {
        simpleDictationSettings.enableClipboardContext || simpleCommandSettings.enableClipboardContext
    }

    private func applySimplePrompts(preferredKind: SimplePromptKind? = nil) {
        if isApplyingSimplePrompts { return }
        let configs = buildSimplePromptConfigurations()
        guard !configs.isEmpty else { return }
        isApplyingSimplePrompts = true
        let currentKind = preferredKind ?? promptKind(forSidebar: simpleSidebarSelection) ?? .dictation
        let targetID = configs.contains(where: { $0.id == currentKind.promptID }) ? currentKind.promptID : configs[0].id
        isApplyingPromptFromSelection = true
        prompts = configs
        selectedPromptID = targetID
        if let active = configs.first(where: { $0.id == targetID }) ?? configs.first {
            systemPrompt = active.systemPrompt
            userPrompt = active.userPrompt
        }
        isApplyingPromptFromSelection = false
        if let sidebar = sidebarItem(forPromptID: targetID), shouldSyncSidebar(), !isUpdatingSimpleSidebar, !suppressSimpleSidebarSync, simpleSidebarSelection != sidebar {
            isUpdatingSimpleSidebar = true
            simpleSidebarSelection = sidebar
            isUpdatingSimpleSidebar = false
        }
        isApplyingSimplePrompts = false
        refreshPromptHotkeys()
        updateProvidersImmediately()
    }

    private func configureSimpleModeState(preferredKind: SimplePromptKind? = nil) {
        simpleDictationSettings = sanitizedSimpleSettings(simpleDictationSettings, for: .dictation)
        simpleCommandSettings = sanitizedSimpleSettings(simpleCommandSettings, for: .command)
        llmEnabled = simpleLLMEnabled
        llmModel = simpleSelectedModel
        transcriptionModel = Self.voiceModel(
            for: simpleVoiceEngine,
            openRouterModel: openRouterTranscriptionModel
        )
        screenContextEnabled = simpleShouldEnableScreenContext()
        clipboardContextEnabled = simpleShouldEnableClipboard()
        screenContextCaptureMode = .text
        applySimplePrompts(preferredKind: preferredKind)
    }

    private func applySelection() {
        guard !isApplyingPromptFromSelection else { return }
        guard let prompt = prompts.prompt(withID: selectedPromptID) ?? prompts.first else { return }
        isApplyingPromptFromSelection = true
        systemPrompt = prompt.systemPrompt
        userPrompt = prompt.userPrompt
        isApplyingPromptFromSelection = false
        if !isUpdatingSimpleSidebar,
           !suppressSimpleSidebarSync,
           shouldSyncSidebar(),
           let sidebar = sidebarItem(forPromptID: prompt.id),
           simpleSidebarSelection != sidebar {
            isUpdatingSimpleSidebar = true
            simpleSidebarSelection = sidebar
            isUpdatingSimpleSidebar = false
        }
        persistPromptLibrary()
        updateProviders()
    }

    private func updateActivePrompt(systemText: String? = nil, userText: String? = nil) {
        guard !isApplyingPromptFromSelection else { return }
        guard let id = selectedPromptID, let index = prompts.firstIndex(where: { $0.id == id }) else { return }
        var updated = prompts[index]
        if let systemText { updated.systemPrompt = systemText }
        if let userText { updated.userPrompt = userText }
        if updated != prompts[index] {
            prompts[index] = updated
            updateProviders()
        }
    }

    private func refreshPromptHotkeys() {
        promptHotkeyManager.unregisterAll()
        for prompt in prompts {
            if let selection = prompt.selection {
                guard !(beeperEnabled && beeperSelection == selection),
                      !(hermesAgentEnabled && hermesSelection == selection),
                      !(codexEnabled && codexSelection == selection) else { continue }
                promptHotkeyManager.register(selection: selection, for: prompt.id)
            } else if let shortcut = prompt.shortcut {
                promptHotkeyManager.register(shortcut: shortcut, for: prompt.id)
            }
        }
        if hermesAgentEnabled,
           let hermesSelection,
           !(beeperEnabled && beeperSelection == hermesSelection),
           !(codexEnabled && codexSelection == hermesSelection) {
            promptHotkeyManager.register(selection: hermesSelection, for: HermesAgentHotkey.promptID)
        }
        if beeperEnabled,
           let beeperSelection,
           !(codexEnabled && codexSelection == beeperSelection) {
            promptHotkeyManager.register(selection: beeperSelection, for: BeeperHotkey.promptID)
        }
        if codexEnabled, let codexSelection {
            promptHotkeyManager.register(selection: codexSelection, for: CodexHotkey.promptID)
        }
    }

    private var promptPressTimes: [UUID: Date] = [:]
    private let promptPressThreshold: TimeInterval = 0.8

    func startHermesReply() {
        startHermesReply(to: focusedHermesResponseSessionID ?? selectedHermesSessionID)
    }

    func startHermesReply(to sessionID: UUID?) {
        Task {
            let state = await controller.currentState()
            if case .recording = state {
                guard let recordingSessionID = activeHermesRecordingSessionID else { return }
                if sessionID == nil || sessionID == recordingSessionID {
                    await finishHermesRecording(
                        promptID: activeHermesPromptID ?? SimplePromptKind.command.promptID,
                        sessionID: recordingSessionID
                    )
                }
                return
            }

            guard isIdleOrError(state) else { return }
            let targetSessionID = ensureHermesSessionID(sessionID)
            await beginHermesRecording(
                promptID: SimplePromptKind.command.promptID,
                sessionID: targetSessionID
            )
        }
    }

    func startResponseWindowVoiceReply(to sessionID: UUID) {
        if codexResponseWindowTargets[sessionID] != nil {
            startCodexReply(to: sessionID)
            return
        }
        startHermesReply(to: sessionID)
    }

    func startNewHermesSessionRecording() {
        Task {
            let state = await controller.currentState()
            guard isIdleOrError(state) else { return }
            let sessionID = createHermesSession().id
            await beginHermesRecording(
                promptID: SimplePromptKind.command.promptID,
                sessionID: sessionID
            )
        }
    }

    /// Returns whether the reply was accepted for sending. It reports the three *synchronous*
    /// rejections below and nothing more — the Task's own failures happen after this returns, so a
    /// caller must not read `true` as "delivered". Additive: the `settingsNotice` strings stay
    /// exactly where they are and remain the user-facing signal. This exists so a caller that
    /// clears its composer on send can stop destroying text against a rejection the app already
    /// knew about before any network call.
    ///
    /// Deliberately not `@discardableResult`: ignoring it is exactly how the bug it fixes happened,
    /// so a caller that wants to ignore it says so.
    func sendHermesTextReply(_ text: String,
                             to sessionID: UUID?,
                             dismissResponseWindow: Bool = false) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Both guards report against the *response-window* id, which is `sessionID` before
        // `ensureHermesSessionID` remaps it. Neither has reached the teardown below, so the panel
        // is still on screen and the failure lands in the slot Dane is already looking at.
        guard hermesAgentEnabled else {
            settingsNotice = "Enable Hermes agent before sending a text reply."
            reportHermesReplyFailure(HermesReplyFailureCopy.hermesDisabled, sessionID: sessionID)
            return false
        }
        let targetSessionID = ensureHermesSessionID(sessionID)
        guard let targetSession = hermesSessions.first(where: { $0.id == targetSessionID }),
              canUseHermesTextReply(for: targetSession) else {
            settingsNotice = "Hermes session is not ready for a text reply."
            reportHermesReplyFailure(
                HermesReplyFailureCopy.hermesSessionNotReady,
                sessionID: sessionID
            )
            return false
        }
        if dismissResponseWindow {
            removeHermesResponseWindow(for: targetSessionID)
        }
        Task {
            await submitHermesTextTurn(trimmed, sessionID: targetSessionID)
        }
        return true
    }

    func sendResponseWindowTextReply(_ text: String, sessionID: UUID) {
        // ponytail: a response-window state and its Beeper reply target are created and destroyed
        // together, and that pairing is the only reason branching on the target alone is safe.
        // Branch on the target and guard the snapshot *inside* — never fold both into one
        // condition. A missing snapshot would make the condition false, fall through to the Hermes
        // branch, and send Dane's private reply to Sam into an LLM as a prompt. The snapshot is
        // display context; the target is the address. Losing the former is not a reason to change
        // transport.
        if let target = beeperResponseWindowTargets[sessionID] {
            guard let snapshot = hermesResponseWindowStates.first(where: { $0.id == sessionID })
            else {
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
            return
        }
        if let threadID = codexResponseWindowTargets[sessionID] {
            removeHermesResponseWindow(for: sessionID)
            Task {
                await submitCodexTextTurn(text, threadID: threadID)
            }
            return
        }
        // Discarded deliberately, and this is the only site that discards it. Propagating it would
        // produce a Bool that is truthful on this branch and hardcoded-success on the Beeper and
        // Codex branches above, which fire their Tasks unconditionally — a worse defect than the
        // one it would report, and one no test would catch. The panel does not need it either: its
        // composer stays open regardless of outcome and the failure arrives via `replyFailure`.
        _ = sendHermesTextReply(text, to: sessionID, dismissResponseWindow: true)
    }

    var selectedHermesSession: HermesChatSession? {
        guard let selectedHermesSessionID else { return nil }
        return hermesSessions.first(where: { $0.id == selectedHermesSessionID })
    }

    var activeHermesSessions: [HermesChatSession] {
        HermesSessionLifecycle.activeSessions(hermesSessions)
    }

    var archivedHermesSessions: [HermesChatSession] {
        HermesSessionLifecycle.archivedSessions(hermesSessions)
    }

    func selectHermesSession(_ sessionID: UUID?) {
        selectedHermesSessionID = sessionID
    }

    func activateHermesSession(_ sessionID: UUID) {
        focusedHermesResponseSessionID = sessionID
        if hermesSessions.contains(where: { $0.id == sessionID }) {
            selectedHermesSessionID = sessionID
        }
    }

    func dismissHermesResponse(sessionID: UUID) {
        // Every explicit dismissal — header Close, ⌘W, Escape's dismiss branch, `windowWillClose`
        // — funnels here, so this is where the invariant belongs: while a voice reply is
        // recording, only cancelling that recording may release the panel. Teardown deletes
        // `beeperResponseWindowTargets[sessionID]` and the active-recording window ID, and the
        // transcription arriving a moment later resolves both as nil — sending with no
        // `replyToMessageID`, and with several chats configured possibly to the wrong chat.
        // Escape still cancels the recording first (`HermesEscapeResolver`), which is the exit.
        guard !isRecordingReplyPanel(sessionID: sessionID) else { return }
        if let target = beeperResponseWindowTargets[sessionID] {
            _ = takeBeeperResponses(chatID: target.chatID)
        }
        removeHermesResponseWindow(for: sessionID)
    }

    func archiveHermesSession(_ sessionID: UUID) {
        releaseHermesRequest(for: sessionID)
        updateHermesSession(sessionID) { session in
            session = HermesSessionLifecycle.archive(session)
        }
        removeHermesResponseWindow(for: sessionID)
        if selectedHermesSessionID == sessionID {
            selectedHermesSessionID = activeHermesSessions.first?.id
        }
        settingsNotice = "Hermes session archived."
    }

    func restoreHermesSession(_ sessionID: UUID) {
        updateHermesSession(sessionID) { session in
            session = HermesSessionLifecycle.restore(session)
        }
        selectedHermesSessionID = sessionID
        settingsNotice = "Hermes session restored."
    }

    func deleteHermesSession(_ sessionID: UUID) {
        releaseHermesRequest(for: sessionID)
        removeHermesResponseWindow(for: sessionID)
        hermesSessions.removeAll { $0.id == sessionID }
        hermesSessions = hermesSessionStore.save(hermesSessions)
        if selectedHermesSessionID == sessionID {
            selectedHermesSessionID = activeHermesSessions.first?.id ?? archivedHermesSessions.first?.id
        } else {
            updateHermesChatProjection()
        }
        settingsNotice = "Hermes session deleted locally."
    }

    func showHermesResponseWindow(for sessionID: UUID) {
        guard let session = hermesSessions.first(where: { $0.id == sessionID }),
              let message = session.latestAssistantMessage else {
            return
        }
        upsertHermesResponseWindow(
            sessionID: sessionID,
            source: .hermes,
            title: session.title,
            text: message.text,
            isError: message.role == .error
        )
    }

    func clearHermesChat() {
        archiveActiveHermesSessions()
    }

    func archiveActiveHermesSessions() {
        let activeIDs = Set(activeHermesSessions.map(\.id))
        guard !activeIDs.isEmpty else { return }
        for sessionID in activeIDs {
            releaseHermesRequest(for: sessionID)
            removeHermesResponseWindow(for: sessionID)
        }
        hermesSessions = hermesSessions.map { session in
            activeIDs.contains(session.id) ? HermesSessionLifecycle.archive(session) : session
        }
        hermesSessions = hermesSessionStore.save(hermesSessions)
        if let selectedHermesSessionID, activeIDs.contains(selectedHermesSessionID) {
            self.selectedHermesSessionID = activeHermesSessions.first?.id
        } else {
            updateHermesChatProjection()
        }
        settingsNotice = "Active Hermes sessions archived."
    }

    func canReplyToHermesSession(_ session: HermesChatSession) -> Bool {
        !session.isArchived && !hermesInFlightSessionIDs.contains(session.id)
    }

    func isHermesRecordingReply(to sessionID: UUID) -> Bool {
        activeHermesRecordingSessionID == sessionID
    }

    func canUseHermesReplyButton(for session: HermesChatSession) -> Bool {
        guard !session.isArchived, !hermesInFlightSessionIDs.contains(session.id) else {
            return false
        }
        if let activeHermesRecordingSessionID {
            return activeHermesRecordingSessionID == session.id
        }
        return true
    }

    func canUseHermesTextReply(for session: HermesChatSession) -> Bool {
        hermesAgentEnabled
            && !session.isArchived
            && !hermesInFlightSessionIDs.contains(session.id)
            && activeHermesRecordingSessionID == nil
    }

    func canInterruptHermesSession(_ session: HermesChatSession) -> Bool {
        !session.isArchived && (session.status == .waiting || hermesInFlightSessionIDs.contains(session.id))
    }

    func isHermesSessionActivelyWaiting(_ session: HermesChatSession) -> Bool {
        !session.isArchived && session.status == .waiting && hermesInFlightSessionIDs.contains(session.id)
    }

    func interruptHermesSession(_ sessionID: UUID) {
        releaseHermesRequest(for: sessionID)
        updateHermesSession(sessionID) { session in
            session = HermesSessionRecovery.interrupt(session)
        }
        settingsNotice = "Hermes session interrupted. You can reply to continue it."
    }

    func saveHermesApiKey(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.hermesAPIKeyAlias)
            hermesConnectionStatus = "Hermes API key saved."
            hermesConnectionSucceeded = nil
            settingsNotice = "Hermes API key saved."
        } catch {
            let message = "Could not save Hermes API key: \(error.localizedDescription)"
            hermesConnectionStatus = message
            hermesConnectionSucceeded = false
            settingsNotice = message
        }
    }

    func testHermesConnection() async {
        hermesConnectionStatus = "Testing Hermes connection..."
        hermesConnectionSucceeded = nil
        do {
            try await hermesClient.checkHealth(settings: currentHermesSettings())
            hermesConnectionStatus = "Hermes API server reachable and bearer key accepted."
            hermesConnectionSucceeded = true
            settingsNotice = hermesConnectionStatus
        } catch {
            hermesConnectionStatus = "Hermes connection failed: \(error.localizedDescription)"
            hermesConnectionSucceeded = false
            settingsNotice = hermesConnectionStatus
        }
    }

    func setHermesSelection(_ selection: HotkeyManager.Selection?) {
        if let selection,
           selection == simpleDictationSettings.selection
            || selection == simpleCommandSettings.selection
            || selection == beeperSelection
            || selection == codexSelection {
            hermesConnectionStatus = "That shortcut is already assigned to another voice flow."
            hermesConnectionSucceeded = false
            return
        }
        guard hermesSelection != selection else { return }
        hermesSelection = selection
    }

    var isCodexRecording: Bool {
        activeCodexPromptID != nil
    }

    func startCodexRecording() {
        Task {
            let state = await controller.currentState()
            if case .recording = state, let promptID = activeCodexPromptID {
                await finishCodexRecording(promptID: promptID)
                return
            }
            guard isIdleOrError(state) else { return }
            await beginCodexRecording(promptID: SimplePromptKind.command.promptID)
        }
    }

    private func startCodexReply(to responseWindowID: UUID) {
        Task {
            let state = await controller.currentState()
            if case .recording = state, let promptID = activeCodexPromptID {
                await finishCodexRecording(promptID: promptID)
                return
            }
            guard isIdleOrError(state),
                  codexResponseWindowTargets[responseWindowID] != nil else { return }
            await beginCodexRecording(
                promptID: SimplePromptKind.command.promptID,
                responseWindowID: responseWindowID
            )
        }
    }

    func setCodexSelection(_ selection: HotkeyManager.Selection?) {
        if let selection,
           selection == simpleDictationSettings.selection
            || selection == simpleCommandSettings.selection
            || selection == hermesSelection
            || selection == beeperSelection {
            codexConnectionStatus = "That shortcut is already assigned to another voice flow."
            codexConnectionSucceeded = false
            return
        }
        guard codexSelection != selection else { return }
        codexSelection = selection
    }

    func testCodexConnection() async {
        codexConnectionStatus = "Testing Codex App Server..."
        codexConnectionSucceeded = nil
        do {
            try await codexClient.checkConnection()
            codexConnectionStatus = "Codex App Server is ready."
            codexConnectionSucceeded = true
        } catch {
            codexConnectionStatus = "Codex connection failed: \(error.localizedDescription)"
            codexConnectionSucceeded = false
        }
        settingsNotice = codexConnectionStatus
    }

    var isBeeperRecording: Bool {
        activeBeeperPromptID != nil
    }

    func startBeeperRecording() {
        Task {
            let state = await controller.currentState()
            if case .recording = state, let beeperPromptID = activeBeeperPromptID {
                await finishBeeperRecording(promptID: beeperPromptID)
                return
            }
            guard isIdleOrError(state) else { return }
            await beginBeeperRecording(promptID: SimplePromptKind.dictation.promptID)
        }
    }

    func saveBeeperAccessToken(_ value: String) {
        let kc = KeychainService()
        do {
            try kc.setSecret(value, forKey: AppConfig.beeperAccessTokenAlias)
            beeperConnectionStatus = "Beeper access token saved."
            beeperConnectionSucceeded = nil
            settingsNotice = "Beeper access token saved."
        } catch {
            let message = "Could not save Beeper access token: \(error.localizedDescription)"
            beeperConnectionStatus = message
            beeperConnectionSucceeded = false
            settingsNotice = message
        }
    }

    func testBeeperConnection() async {
        beeperConnectionStatus = "Testing Beeper connection..."
        beeperConnectionSucceeded = nil
        do {
            try await beeperClient.checkConnection(settings: currentBeeperSettings())
            beeperConnectionStatus = "Beeper Desktop API reachable and token accepted."
            beeperConnectionSucceeded = true
            settingsNotice = beeperConnectionStatus
        } catch {
            beeperConnectionStatus = "Beeper connection failed: \(error.localizedDescription)"
            beeperConnectionSucceeded = false
            settingsNotice = beeperConnectionStatus
        }
    }

    func setBeeperSelection(_ selection: HotkeyManager.Selection?) {
        if let selection,
           selection == simpleDictationSettings.selection
            || selection == simpleCommandSettings.selection
            || selection == hermesSelection
            || selection == codexSelection {
            beeperConnectionStatus = "That shortcut is already assigned to another voice flow."
            beeperConnectionSucceeded = false
            return
        }
        guard beeperSelection != selection else { return }
        beeperSelection = selection
    }

    private func isIdleOrError(_ state: DictationController.State) -> Bool {
        if state == .idle { return true }
        if case .error = state { return true }
        return false
    }

    private func currentHermesSettings(conversationName: String? = nil) -> HermesAgentSettings {
        HermesAgentSettings(
            baseURLString: hermesBaseURLString,
            model: hermesModel,
            profileName: hermesProfileName,
            conversationName: conversationName ?? hermesConversationName,
            timeout: HermesAgentSettings.clampedTimeout(hermesTimeoutSeconds)
        )
    }

    private func currentBeeperSettings(chatID: String? = nil) -> BeeperSettings {
        BeeperSettings(
            baseURLString: beeperBaseURLString,
            chatID: chatID ?? defaultBeeperChatID,
            timeout: 20
        )
    }

    /// Ordered, de-duplicated, non-empty chat IDs from the configured chats.
    /// The first entry is the default target for new voice messages.
    var beeperChatIDList: [String] { Self.dedupedChatIDs(beeperChats) }

    static func dedupedChatIDs(_ chats: [BeeperChatEntry]) -> [String] {
        var seen = Set<String>()
        return chats
            .filter { $0.isEnabled }
            .map { $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { seen.insert($0).inserted }
    }

    var defaultBeeperChatID: String { beeperChatIDList.first ?? "" }

    var mutedBeeperChats: [(chatID: String, displayName: String, mutedUntil: Date)] {
        Self.mutedBeeperChats(from: beeperChats, at: Date())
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
        beeperResponseAccumulators[chatID] = nil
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
        guard let target = beeperResponseWindowTargets[sessionID] else { return }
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
        var chats = beeperChats
        var changed = false
        for index in chats.indices where
            chats[index].chatID.trimmingCharacters(in: .whitespacesAndNewlines) == chatID {
            guard chats[index].mutedUntil != deadline else { continue }
            // ponytail: deadline-only edits must not restart monitors; the didSet guard compares IDs.
            chats[index].mutedUntil = deadline
            changed = true
        }
        if changed {
            beeperChats = chats
        }
    }

    private func appendBeeperResponses(_ messages: [BeeperMessage], chatID: String) {
        guard !messages.isEmpty else { return }
        if var accumulator = beeperResponseAccumulators[chatID] {
            accumulator.append(messages)
            beeperResponseAccumulators[chatID] = accumulator
        } else {
            beeperResponseAccumulators[chatID] = BeeperResponseAccumulator(messages: messages)
        }
    }

    private func takeBeeperResponses(chatID: String) -> BeeperResponseAccumulator? {
        beeperResponseAccumulators.removeValue(forKey: chatID)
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
        beeperChats.first {
            $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) == chatID
        }?.mutedUntil
    }

    private func flushBeeperResponses(chatID: String) {
        guard let accumulator = beeperResponseAccumulators[chatID] else { return }
        if let sessionID = newestAttendingBeeperResponseWindowID(chatID: chatID),
           let state = hermesResponseWindowStates.first(where: { $0.id == sessionID }) {
            let isHoldingBody = hasResponseWindowDraft(sessionID: sessionID)
                || state.isRecordingReply
                || state.isSendingReply
            if isHoldingBody {
                hermesResponseWindowStates = HermesResponseWindowLifecycle.burstCoalesced(
                    hermesResponseWindowStates,
                    sessionID: sessionID,
                    newerCount: accumulator.count
                )
                syncCurrentHermesResponseWindowState(sessionID: sessionID)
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
        hermesResponseWindowStates.reversed().first {
            beeperResponseWindowTargets[$0.id]?.chatID == chatID && isAttending(sessionID: $0.id)
        }?.id
    }

    /// Appends a burst into the panel already showing this chat: the displayed body keeps the
    /// message Dane was reading and the new ones join below it, and the reply target moves to
    /// the newest message.
    private func coalesceBeeperResponse(
        _ messages: [BeeperMessage],
        into sessionID: UUID
    ) {
        guard let latest = messages.last,
              let state = hermesResponseWindowStates.first(where: { $0.id == sessionID })
        else { return }
        let sender = latest.displaySender
        beeperResponseWindowTargets[sessionID] = BeeperReplyTarget(
            chatID: latest.chatID,
            messageID: latest.id
        )
        // Appending plain text into an HTML body would corrupt it, so an HTML body is
        // flattened to plain text the moment the window becomes a thread.
        let existing = state.isHTML
            ? BeeperMessageTextFormatter.displayText(from: state.text)
            : state.text
        let appended = messages.map(\.displayText).joined(separator: "\n\n")
        hermesResponseWindowStates = HermesResponseWindowLifecycle.burstCoalesced(
            hermesResponseWindowStates,
            sessionID: sessionID,
            title: sender == "Beeper" ? "Beeper" : "Beeper - \(sender)",
            text: existing.isEmpty ? appended : existing + "\n\n" + appended,
            isHTML: false,
            newerCount: 0
        )
        syncCurrentHermesResponseWindowState(sessionID: sessionID)
        beeperLastResponseText = latest.displayText
        beeperLastResponseSender = sender
        beeperIsAwaitingResponse = false
        beeperConnectionStatus = "Beeper response received."
        beeperConnectionSucceeded = true
        settingsNotice = beeperConnectionStatus
        AppLog.dictation.log(
            "Beeper response coalesced chat=\(latest.chatID, privacy: .public) id=\(latest.id, privacy: .public)"
        )
    }

    private func syncCurrentHermesResponseWindowState(sessionID: UUID) {
        guard hermesResponseWindowState?.id == sessionID else { return }
        hermesResponseWindowState = hermesResponseWindowStates.first { $0.id == sessionID }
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

    private static let beeperChatsKey = "beeper.chats"

    static func loadBeeperChats() -> [BeeperChatEntry] {
        let defaults = AppConfig.defaults
        if let data = defaults.data(forKey: beeperChatsKey),
           let entries = try? JSONDecoder().decode([BeeperChatEntry].self, from: data) {
            return entries
        }
        // Migrate legacy newline/comma-separated chat IDs (no aliases yet).
        let legacy = defaults.string(forKey: "beeper.chat.id") ?? ""
        return parseBeeperChatIDs(legacy).map { BeeperChatEntry(chatID: $0) }
    }

    static func saveBeeperChats(_ chats: [BeeperChatEntry]) {
        guard let data = try? JSONEncoder().encode(chats) else { return }
        AppConfig.defaults.set(data, forKey: beeperChatsKey)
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
        guard let id = focusedHermesResponseSessionID,
              beeperResponseWindowTargets[id] != nil else { return nil }
        return id
    }

    private func focusedCodexResponseWindowID() -> UUID? {
        guard let id = focusedHermesResponseSessionID,
              codexResponseWindowTargets[id] != nil else { return nil }
        return id
    }

    private func handleHermesPromptHotkey(id: UUID,
                                          phase: PromptHotkeyManager.TriggerPhase,
                                          currentState: DictationController.State,
                                          trigger: DictationTriggerTimes? = nil) async {
        switch phase {
        case .down:
            promptPressTimes[id] = Date()
            switch currentState {
            case .idle, .error:
                let sessionID = hermesSessionIDForHotkey()
                await beginHermesRecording(promptID: id, sessionID: sessionID, trigger: trigger)
            case .recording:
                if let sessionID = activeHermesRecordingSessionID {
                    await finishHermesRecording(
                        promptID: activeHermesPromptID ?? id,
                        sessionID: sessionID,
                        trigger: trigger
                    )
                }
            default:
                break
            }
        case .up:
            guard let start = promptPressTimes.removeValue(forKey: id) else { return }
            let duration = Date().timeIntervalSince(start)
            guard duration >= promptPressThreshold else { return }
            let state = await controller.currentState()
            if case .recording = state, let sessionID = activeHermesRecordingSessionID {
                await finishHermesRecording(
                    promptID: activeHermesPromptID ?? id,
                    sessionID: sessionID,
                    trigger: trigger
                )
            }
        }
    }

    private func handleBeeperPromptHotkey(id: UUID,
                                          phase: PromptHotkeyManager.TriggerPhase,
                                          currentState: DictationController.State,
                                          trigger: DictationTriggerTimes? = nil) async {
        switch phase {
        case .down:
            promptPressTimes[id] = Date()
            if let beeperPromptID = activeBeeperPromptID {
                AppLog.dictation.log("Beeper hotkey down finishing active recording")
                await finishBeeperRecording(promptID: beeperPromptID, trigger: trigger)
                return
            }
            switch currentState {
            case .idle, .error:
                AppLog.dictation.log("Beeper hotkey down beginning recording")
                await beginBeeperRecording(promptID: id, trigger: trigger)
            case .recording:
                AppLog.dictation.log("Beeper hotkey down ignored recording state without active prompt")
            default:
                break
            }
        case .up:
            guard let start = promptPressTimes.removeValue(forKey: id) else { return }
            let duration = Date().timeIntervalSince(start)
            guard duration >= promptPressThreshold else { return }
            let state = await controller.currentState()
            if case .recording = state, activeBeeperPromptID != nil {
                await finishBeeperRecording(promptID: activeBeeperPromptID ?? id, trigger: trigger)
            }
        }
    }

    private func handleCodexPromptHotkey(id: UUID,
                                         phase: PromptHotkeyManager.TriggerPhase,
                                         currentState: DictationController.State,
                                         trigger: DictationTriggerTimes? = nil) async {
        switch phase {
        case .down:
            promptPressTimes[id] = Date()
            if let codexPromptID = activeCodexPromptID {
                await finishCodexRecording(promptID: codexPromptID, trigger: trigger)
                return
            }
            switch currentState {
            case .idle, .error:
                await beginCodexRecording(promptID: id, trigger: trigger)
            default:
                break
            }
        case .up:
            guard let start = promptPressTimes.removeValue(forKey: id) else { return }
            guard Date().timeIntervalSince(start) >= promptPressThreshold else { return }
            let state = await controller.currentState()
            if case .recording = state, activeCodexPromptID != nil {
                await finishCodexRecording(promptID: activeCodexPromptID ?? id, trigger: trigger)
            }
        }
    }

    private func beginHermesRecording(
        promptID: UUID,
        sessionID: UUID,
        trigger: DictationTriggerTimes? = nil
    ) async {
        guard let session = hermesSessions.first(where: { $0.id == sessionID }) else { return }
        guard canReplyToHermesSession(session) else {
            settingsNotice = "Hermes session is \(session.status.rawValue)."
            return
        }
        prepareHermesContextCapture()

        await MainActor.run {
            self.hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingStarted(
                self.hermesResponseWindowStates,
                sessionID: sessionID
            )
            self.hermesResponseWindowState = self.hermesResponseWindowStates.first {
                $0.id == sessionID
            } ?? self.hermesResponseWindowState
            self.isRecording = true
            self.recordingStartTimestamp = Date()
            self.recordingStartInProgress = true
            self.recordingStopInProgress = false
            self.activeHermesPromptID = promptID
            self.activeHermesRecordingSessionID = sessionID
            self.focusedHermesResponseSessionID = sessionID
            self.selectedHermesSessionID = sessionID
        }

        await MainActor.run {
            if self.selectedPromptID != promptID {
                self.suppressSimpleSidebarSync = true
                self.selectedPromptID = promptID
            }
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        await MainActor.run {
            self.suppressSimpleSidebarSync = false
            self.updateProvidersImmediately()
        }
        await waitForLatestProviderUpdate()
        await controller.updateLLMEnabled(true)
        await controller.updateScreenContextEnabled(hermesScreenContextEnabled)
        await controller.updateClipboardContextEnabled(false)
        await checkAndStoreSelectedTextPromptFast()

        let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == promptID }) }
        await controller.toggle(userPrompt: "", activePrompt: activePrompt, trigger: trigger)
        let state = await controller.currentState()
        await MainActor.run {
            self.recordingStartInProgress = false
            if case .error = state {
                self.clearActiveHermesRecording(cancelContext: true)
                self.isRecording = false
            }
        }
    }

    private func finishHermesRecording(
        promptID: UUID,
        sessionID: UUID,
        trigger: DictationTriggerTimes? = nil
    ) async {
        guard beginIntegrationStop() else { return }
        await MainActor.run {
            self.hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingFinished(
                self.hermesResponseWindowStates,
                sessionID: sessionID
            )
            self.hermesResponseWindowState = self.hermesResponseWindowStates.first
            self.recordingStopInProgress = true
            // Escape keeps cancelling through the release tail.
            self.escapeArmedForStop = true
            self.isRecording = false
            self.recordingStartTimestamp = nil
            self.recordingStartInProgress = false
        }

        let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == promptID }) }
        do {
            guard let result = try await finishIntegrationTranscription(
                activePrompt: activePrompt,
                trigger: trigger
            ) else {
                await MainActor.run {
                    self.activeHermesPromptID = nil
                    self.activeHermesRecordingSessionID = nil
                    self.clearHermesContextCapture(cancel: true)
                }
                return
            }
            await MainActor.run {
                self.activeHermesPromptID = nil
                self.activeHermesRecordingSessionID = nil
            }
            await restoreOriginalPromptIfNeeded()
            await submitHermesTurn(result, sessionID: sessionID)
        } catch {
            await MainActor.run {
                self.activeHermesPromptID = nil
                self.activeHermesRecordingSessionID = nil
                self.clearHermesContextCapture(cancel: true)
                self.appendHermesChatMessage(
                    sessionID: sessionID,
                    role: .error,
                    text: error.localizedDescription,
                    status: .error
                )
                self.upsertHermesResponseWindow(
                    sessionID: sessionID,
                    source: .hermes,
                    title: "Hermes Error",
                    text: error.localizedDescription,
                    isError: true
                )
            }
            await restoreOriginalPromptIfNeeded()
        }
    }

    private func beginCodexRecording(promptID: UUID,
                                     responseWindowID explicitResponseWindowID: UUID? = nil,
                                     trigger: DictationTriggerTimes? = nil) async {
        guard codexEnabled else { return }
        let responseWindowID = explicitResponseWindowID ?? focusedCodexResponseWindowID()
        let threadID = responseWindowID.flatMap { codexResponseWindowTargets[$0] }
        prepareCodexContextCapture()

        await MainActor.run {
            if let responseWindowID {
                self.hermesResponseWindowStates = HermesResponseWindowLifecycle
                    .replyRecordingStarted(
                        self.hermesResponseWindowStates,
                        sessionID: responseWindowID
                    )
            }
            self.isRecording = true
            self.recordingStartTimestamp = Date()
            self.recordingStartInProgress = true
            self.recordingStopInProgress = false
            self.activeCodexPromptID = promptID
            self.activeCodexThreadID = threadID
            self.activeCodexResponseWindowID = responseWindowID
        }

        await MainActor.run {
            if self.selectedPromptID != promptID {
                self.suppressSimpleSidebarSync = true
                self.selectedPromptID = promptID
            }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await MainActor.run {
            self.suppressSimpleSidebarSync = false
            self.updateProvidersImmediately()
        }
        await waitForLatestProviderUpdate()
        await controller.updateLLMEnabled(false)
        await controller.updateScreenContextEnabled(false)
        await controller.updateClipboardContextEnabled(false)

        let activePrompt = await MainActor.run {
            self.prompts.first(where: { $0.id == promptID })
        }
        await controller.toggle(userPrompt: "", activePrompt: activePrompt, trigger: trigger)
        let state = await controller.currentState()
        await MainActor.run {
            self.recordingStartInProgress = false
            if case .error = state {
                self.clearActiveCodexRecording(cancelContext: true)
                self.isRecording = false
            }
        }
    }

    private func finishCodexRecording(promptID: UUID, trigger: DictationTriggerTimes? = nil) async {
        guard beginIntegrationStop() else { return }
        let threadID = activeCodexThreadID
        let responseWindowID = activeCodexResponseWindowID
        await MainActor.run {
            if let responseWindowID {
                self.hermesResponseWindowStates = HermesResponseWindowLifecycle
                    .replyRecordingFinished(
                        self.hermesResponseWindowStates,
                        sessionID: responseWindowID
                    )
            }
            self.recordingStopInProgress = true
            // Escape keeps cancelling through the release tail.
            self.escapeArmedForStop = true
            self.isRecording = false
            self.recordingStartTimestamp = nil
            self.recordingStartInProgress = false
        }

        let activePrompt = await MainActor.run {
            self.prompts.first(where: { $0.id == promptID })
        }
        do {
            guard let result = try await finishIntegrationTranscription(
                activePrompt: activePrompt,
                trigger: trigger
            ) else {
                await MainActor.run {
                    self.clearActiveCodexRecording(cancelContext: true)
                }
                return
            }
            await MainActor.run {
                self.activeCodexPromptID = nil
                self.activeCodexThreadID = nil
                self.activeCodexResponseWindowID = nil
            }
            await restoreOriginalPromptIfNeeded()
            await submitCodexTurn(
                result,
                threadID: threadID,
                responseWindowID: responseWindowID
            )
        } catch {
            await MainActor.run {
                self.clearActiveCodexRecording(cancelContext: true)
                self.codexConnectionStatus = "Codex transcription failed: \(error.localizedDescription)"
                self.codexConnectionSucceeded = false
                self.settingsNotice = self.codexConnectionStatus
            }
            await restoreOriginalPromptIfNeeded()
        }
    }

    private func submitCodexTurn(_ turn: DictationController.TranscriptionOnlyResult,
                                 threadID: String?,
                                 responseWindowID: UUID?) async {
        let rawTranscript = turn.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTranscript.isEmpty else {
            clearCodexContextCapture(cancel: true)
            codexConnectionStatus = "No speech was detected for Codex."
            codexConnectionSucceeded = false
            return
        }

        codexIsSending = true
        codexConnectionStatus = "Sending to Codex..."
        codexConnectionSucceeded = nil
        defer { codexIsSending = false }

        do {
            let clipboardText = await consumeCodexClipboardContext()
            let transcript = await postProcessCodexTranscriptIfNeeded(rawTranscript, turn: turn)
            let outboundText = HermesAgentAPIClient.enrichedInputText(
                input: transcript,
                imageAttachment: nil,
                clipboardText: clipboardText
            )

            let target: CodexThreadSummary
            var shouldPin = false
            if let threadID {
                target = try await codexClient.readThread(threadID).thread
            } else {
                let directory = try CodexTaskDirectory.create(
                    root: codexRootFolder,
                    prompt: transcript
                )
                target = try await codexClient.startThread(
                    cwd: directory,
                    title: HermesSessionNaming.title(for: transcript)
                )
                codexOwnedThreadIDs.insert(target.id)
                Self.saveCodexOwnedThreadIDs(codexOwnedThreadIDs)
                shouldPin = codexPinNewTasks
            }

            codexInFlightThreadIDs.insert(target.id)
            defer { codexInFlightThreadIDs.remove(target.id) }
            if threadID != nil, let responseWindowID {
                removeHermesResponseWindow(for: responseWindowID)
            }

            let start = Date()
            let result: CodexTurnResult
            if threadID == nil {
                result = try await codexClient.send(text: outboundText, to: target.id)
            } else {
                result = try await codexDesktopClient.send(text: outboundText, to: target.id)
            }
            let codexSeconds = Date().timeIntervalSince(start)
            if shouldPin {
                let pinned = await CodexTaskPinner.pin(threadID: target.id)
                if !pinned {
                    codexConnectionStatus =
                        "Codex replied, but automatic pinning needs Accessibility permission."
                }
            }
            codexSeenAgentMessageIDs.insert(result.message.id)
            if threadID == nil, let responseWindowID {
                removeHermesResponseWindow(for: responseWindowID)
            }
            showCodexResponse(
                threadID: target.id,
                title: target.displayTitle,
                text: result.message.text
            )
            codexConnectionStatus = "Codex response received."
            codexConnectionSucceeded = true
            settingsNotice = codexConnectionStatus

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
                llmModel: "Codex App Server",
                transcriptionSeconds: turn.transcriptionSeconds,
                llmSeconds: codexSeconds,
                totalSeconds: turn.totalSeconds + codexSeconds
            )
        } catch {
            codexConnectionStatus = "Codex task failed: \(error.localizedDescription)"
            codexConnectionSucceeded = false
            settingsNotice = codexConnectionStatus
            let errorID = responseWindowID ?? UUID()
            upsertHermesResponseWindow(
                sessionID: errorID,
                source: .codex,
                title: "Codex Error",
                text: error.localizedDescription,
                isError: true,
                supportsReply: threadID != nil
            )
            if let threadID {
                codexResponseWindowTargets[errorID] = threadID
            }
        }
    }

    private func submitCodexTextTurn(_ text: String, threadID: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        codexIsSending = true
        defer { codexIsSending = false }

        do {
            let snapshot = try await codexClient.readThread(threadID)
            codexInFlightThreadIDs.insert(threadID)
            defer { codexInFlightThreadIDs.remove(threadID) }
            let result = try await codexDesktopClient.send(text: trimmed, to: threadID)
            codexSeenAgentMessageIDs.insert(result.message.id)
            showCodexResponse(
                threadID: threadID,
                title: snapshot.thread.displayTitle,
                text: result.message.text
            )
            codexConnectionStatus = "Codex response received."
            codexConnectionSucceeded = true
        } catch {
            codexConnectionStatus = "Codex reply failed: \(error.localizedDescription)"
            codexConnectionSucceeded = false
            showCodexResponse(
                threadID: threadID,
                title: "Codex Error",
                text: error.localizedDescription,
                isError: true
            )
        }
        settingsNotice = codexConnectionStatus
    }

    /// Claims the focused Beeper panel as the reply target for the recording that is starting, and
    /// marks it recording so the burst hold and Mute both see it.
    ///
    /// Split out of `beginBeeperRecording` unchanged so the regression can drive the real
    /// resolution — `focusedBeeperResponseWindowID` and this field — without audio hardware. The
    /// stranded-target bug lived in the seam between this and `submitBeeperTurn`, so a test that
    /// sets the state by hand cannot see it.
    func beginBeeperReplyRecordingLock() {
        beeperResponseWindowIDForActiveRecording = focusedBeeperResponseWindowID()
        guard let responseWindowID = beeperResponseWindowIDForActiveRecording else { return }
        hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingStarted(
            hermesResponseWindowStates,
            sessionID: responseWindowID
        )
        syncCurrentHermesResponseWindowState(sessionID: responseWindowID)
    }

    private func beginBeeperRecording(promptID: UUID, trigger: DictationTriggerTimes? = nil) async {
        guard beeperEnabled else { return }
        beeperIsAwaitingResponse = false
        beginBeeperReplyRecordingLock()
        AppLog.dictation.log(
            "Beeper recording begin prompt=\(promptID.uuidString, privacy: .public) replyWindow=\(self.beeperResponseWindowIDForActiveRecording?.uuidString ?? "none", privacy: .public)"
        )
        prepareBeeperContextCapture()
        await MainActor.run {
            self.isRecording = true
            self.recordingStartTimestamp = Date()
            self.recordingStartInProgress = true
            self.recordingStopInProgress = false
            self.activeBeeperPromptID = promptID
            self.beeperConnectionStatus = "Recording Beeper message..."
            self.beeperConnectionSucceeded = nil
        }

        await MainActor.run {
            if self.selectedPromptID != promptID {
                self.suppressSimpleSidebarSync = true
                self.selectedPromptID = promptID
            }
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        await MainActor.run {
            self.suppressSimpleSidebarSync = false
            self.updateProvidersImmediately()
        }
        await waitForLatestProviderUpdate()
        await controller.updateLLMEnabled(false)
        await controller.updateScreenContextEnabled(false)
        await controller.updateClipboardContextEnabled(false)

        let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == promptID }) }
        await controller.toggle(userPrompt: "", activePrompt: activePrompt, trigger: trigger)
        let state = await controller.currentState()
        await MainActor.run {
            self.recordingStartInProgress = false
            if case .error = state {
                AppLog.dictation.error("Beeper recording start ended in controller error")
                self.clearActiveBeeperRecording(cancelContext: true)
                self.isRecording = false
            }
        }
    }

    private func finishBeeperRecording(promptID: UUID, trigger: DictationTriggerTimes? = nil) async {
        AppLog.dictation.log(
            "Beeper recording finish prompt=\(promptID.uuidString, privacy: .public) replyWindow=\(self.beeperResponseWindowIDForActiveRecording?.uuidString ?? "none", privacy: .public)"
        )
        guard beginIntegrationStop() else { return }
        await MainActor.run {
            self.recordingStopInProgress = true
            // Escape keeps cancelling through the release tail.
            self.escapeArmedForStop = true
            self.isRecording = false
            self.recordingStartTimestamp = nil
            self.recordingStartInProgress = false
            self.beeperConnectionStatus = "Transcribing Beeper message..."
            self.beeperConnectionSucceeded = nil
        }

        let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == promptID }) }
        do {
            guard let result = try await finishIntegrationTranscription(
                activePrompt: activePrompt,
                trigger: trigger
            ) else {
                AppLog.dictation.warning("Beeper finish produced no transcription result")
                await MainActor.run {
                    self.clearActiveBeeperRecording(cancelContext: true)
                }
                return
            }
            await MainActor.run {
                self.activeBeeperPromptID = nil
            }
            await restoreOriginalPromptIfNeeded()
            await submitBeeperTurn(result)
        } catch {
            AppLog.dictation.error("Beeper finish failed: \(error.localizedDescription, privacy: .public)")
            await MainActor.run {
                self.clearActiveBeeperRecording(cancelContext: true)
                self.beeperConnectionStatus = "Beeper send failed: \(error.localizedDescription)"
                self.beeperConnectionSucceeded = false
                self.settingsNotice = self.beeperConnectionStatus
            }
            await restoreOriginalPromptIfNeeded()
        }
    }

    func submitBeeperTurn(
        _ turn: DictationController.TranscriptionOnlyResult,
        responseWindowID: UUID? = nil,
        recordHistory: Bool = true
    ) async {
        let rawTranscript = turn.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTranscript.isEmpty else {
            clearActiveBeeperRecording(cancelContext: true)
            beeperConnectionStatus = BeeperClientError.emptyInput.localizedDescription
            beeperConnectionSucceeded = false
            settingsNotice = beeperConnectionStatus
            return
        }

        let responseWindowIDToDismiss = responseWindowID
            ?? beeperResponseWindowIDForActiveRecording
        let replyTarget = responseWindowIDToDismiss.flatMap { beeperResponseWindowTargets[$0] }
        if let responseWindowIDToDismiss {
            hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendStarted(
                hermesResponseWindowStates,
                sessionID: responseWindowIDToDismiss
            )
            hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingCancelled(
                hermesResponseWindowStates,
                sessionID: responseWindowIDToDismiss
            )
            syncCurrentHermesResponseWindowState(sessionID: responseWindowIDToDismiss)
        }

        beeperIsSending = true
        beeperConnectionStatus = "Sending to Beeper..."
        beeperConnectionSucceeded = nil
        defer {
            beeperIsSending = false
            if let responseWindowIDToDismiss {
                hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendFinished(
                    hermesResponseWindowStates,
                    sessionID: responseWindowIDToDismiss
                )
            }
        }

        do {
            let clipboardText = await consumeBeeperClipboardContext()
            let transcript = await postProcessBeeperTranscriptIfNeeded(rawTranscript, turn: turn)
            let outboundText = HermesAgentAPIClient.enrichedInputText(
                input: transcript,
                imageAttachment: nil,
                clipboardText: clipboardText
            )
            let settings = currentBeeperSettings(chatID: replyTarget?.chatID)
            if beeperResponseMonitoringEnabled {
                ensureBeeperResponseMonitorRunning()
            }
            let start = Date()
            AppLog.dictation.log(
                "Beeper send starting chars=\(outboundText.count, privacy: .public) chat=\(settings.normalizedChatID, privacy: .public) dismissWindow=\(responseWindowIDToDismiss?.uuidString ?? "none", privacy: .public)"
            )
            let response = try await beeperClient.send(
                text: outboundText,
                replyToMessageID: replyTarget?.messageID,
                settings: settings
            )
            let sendSeconds = Date().timeIntervalSince(start)

            completeSuccessfulBeeperReply(
                responseWindowID: responseWindowIDToDismiss,
                chatID: replyTarget?.chatID
            )
            beeperResponseWindowIDForActiveRecording = nil
            beeperLastSentText = outboundText
            beeperLastPendingMessageID = response.pendingMessageID
            AppLog.dictation.log(
                "Beeper send succeeded pending=\(response.pendingMessageID, privacy: .public)"
            )
            beeperConnectionStatus = beeperResponseMonitoringEnabled
                ? "Sent to Beeper. Watching for response..."
                : "Sent to Beeper."
            beeperConnectionSucceeded = true
            settingsNotice = beeperConnectionStatus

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
            beeperResponseWindowIDForActiveRecording = nil
            beeperConnectionStatus = "Beeper send failed: \(error.localizedDescription)"
            beeperConnectionSucceeded = false
            settingsNotice = beeperConnectionStatus
        }
    }

    private func submitBeeperTextReply(_ text: String,
                                       responseWindowID: UUID,
                                       target: BeeperReplyTarget,
                                       snapshot: HermesResponseWindowState) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard beeperEnabled else {
            beeperConnectionStatus = "Enable Beeper before sending a text reply."
            beeperConnectionSucceeded = false
            settingsNotice = beeperConnectionStatus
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
        // sees `true`. Not `beeperIsSending` — that one is app-global, so with two concurrent sends
        // the first `defer` clears it while the second is still in flight.
        guard hermesResponseWindowStates.first(where: { $0.id == responseWindowID })?
            .isSendingReply != true else { return }
        hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendStarted(
            hermesResponseWindowStates,
            sessionID: responseWindowID
        )

        beeperIsSending = true
        beeperConnectionStatus = "Sending to Beeper..."
        beeperConnectionSucceeded = nil
        defer {
            beeperIsSending = false
            hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendFinished(
                hermesResponseWindowStates,
                sessionID: responseWindowID
            )
        }

        do {
            let settings = currentBeeperSettings(chatID: target.chatID)
            if beeperResponseMonitoringEnabled {
                ensureBeeperResponseMonitorRunning()
            }

            let response = try await beeperClient.send(
                text: trimmed,
                replyToMessageID: target.messageID,
                settings: settings
            )

            completeSuccessfulBeeperReply(
                responseWindowID: responseWindowID,
                chatID: target.chatID
            )
            beeperLastSentText = trimmed
            beeperLastPendingMessageID = response.pendingMessageID
            beeperConnectionStatus = beeperResponseMonitoringEnabled
                ? "Sent to Beeper. Watching for response..."
                : "Sent to Beeper."
            beeperConnectionSucceeded = true
            settingsNotice = beeperConnectionStatus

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
            beeperConnectionStatus = "Beeper text reply failed: \(error.localizedDescription)"
            beeperConnectionSucceeded = false
            settingsNotice = beeperConnectionStatus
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
    /// place. If Dane dismissed it mid-flight the state is gone, and the snapshot is the only thing
    /// that can rebuild it — `BeeperReplyTarget` is two IDs, with no title, body or `isHTML`.
    ///
    /// Restoring the target is not bookkeeping. Without it, Retry finds no Beeper target, no Codex
    /// target, and falls through to `sendHermesTextReply`, which creates a fresh Hermes session and
    /// sends Dane's private reply to Sam into it as a prompt — no visible trace, triggered by the
    /// recovery gesture. Same operation as the append, always.
    ///
    /// `isSendingReply` goes false explicitly on both paths: a snapshot taken after the flag was
    /// set would re-present a panel with its editor, Send and Cancel disabled forever.
    private func reportBeeperReplyFailure(_ copy: String,
                                          responseWindowID: UUID,
                                          target: BeeperReplyTarget,
                                          snapshot: HermesResponseWindowState,
                                          preservedText: String) {
        if hermesResponseWindowStates.contains(where: { $0.id == responseWindowID }) {
            hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendFailed(
                hermesResponseWindowStates,
                sessionID: responseWindowID,
                failure: copy
            )
            return
        }
        beeperResponseWindowTargets[responseWindowID] = target
        hermesResponseWindowStates.append(
            HermesResponseWindowLifecycle.replyRepresented(
                snapshot,
                failure: copy,
                preservedText: preservedText
            )
        )
    }

    /// The two synchronous Hermes guards return *before* the teardown, so their panel is alive and
    /// this mutate-in-place is the whole fix. It is deliberately not paired with an `isSendingReply`
    /// write at the call site: nothing is ever in flight on that branch.
    ///
    /// A no-op when the id has no panel — `sendHermesTextReply` also serves the in-app agent view.
    private func reportHermesReplyFailure(_ copy: String, sessionID: UUID?) {
        guard let sessionID else { return }
        hermesResponseWindowStates = HermesResponseWindowLifecycle.replySendFailed(
            hermesResponseWindowStates,
            sessionID: sessionID,
            failure: copy
        )
    }

    /// Cancel discards the draft, so the line describing it goes too. Hide Text does not call this.
    func clearResponseWindowReplyFailure(sessionID: UUID) {
        hermesResponseWindowStates = HermesResponseWindowLifecycle.replyFailureCleared(
            hermesResponseWindowStates,
            sessionID: sessionID
        )
    }

    private func refreshBeeperResponseMonitor() {
        beeperResponseMonitorTasks.forEach { $0.cancel() }
        beeperResponseMonitorTasks = []
        beeperIsAwaitingResponse = false
        let chatIDs = beeperChatIDList
        let monitoredChatIDs = Set(chatIDs)
        beeperResponseAccumulators = beeperResponseAccumulators.filter {
            monitoredChatIDs.contains($0.key)
        }
        guard beeperEnabled, beeperResponseMonitoringEnabled else { return }
        guard !chatIDs.isEmpty else { return }

        // Long-lived: started without iCloud-sync remote-apply provenance, so its own later
        // writes (e.g. clearing an expired mute) count as this Mac's edits.
        beeperResponseMonitorTasks = SettingsSyncProvenance.withoutRemoteApply {
            chatIDs.map { chatID in
                let settings = currentBeeperSettings(chatID: chatID)
                return Task { [weak self] in
                    guard let self else { return }
                    await self.monitorConfiguredBeeperChat(settings: settings)
                }
            }
        }
    }

    private func ensureBeeperResponseMonitorRunning() {
        guard beeperResponseMonitorTasks.isEmpty else { return }
        refreshBeeperResponseMonitor()
    }

    private func monitorConfiguredBeeperChat(settings: BeeperSettings) async {
        let interval = Self.clampedBeeperPollingInterval(beeperResponsePollingIntervalSeconds)
        let baselineDate = Date()
        var cursor: String?
        var seenMessageIDs = Set<String>()

        do {
            let page = try await beeperClient.listMessages(settings: settings)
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

        while !Task.isCancelled {
            let cycleStartedAt = Date()
            let pollResult = await pollConfiguredBeeperChatOnce(
                settings: settings,
                baselineDate: baselineDate,
                cursor: cursor,
                seenMessageIDs: seenMessageIDs
            )
            cursor = pollResult.cursor
            seenMessageIDs = pollResult.seenMessageIDs
            let remainingInterval = interval - Date().timeIntervalSince(cycleStartedAt)
            if remainingInterval > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remainingInterval * 1_000_000_000))
            }
        }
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
            let page = try await beeperClient.listMessages(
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
            keywords: beeperResponseFilterKeywords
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
        guard !Self.beeperResponseIsFiltered(text, keywords: beeperResponseFilterKeywords) else {
            AppLog.dictation.log(
                "Beeper response suppressed by keyword filter id=\(message.id, privacy: .public)"
            )
            return
        }
        let sender = message.displaySender
        if beeperSuppressWhenChatAppFrontmost, Self.isChatAppFrontmost() {
            beeperLastResponseText = text
            beeperLastResponseSender = sender
            beeperIsAwaitingResponse = false
            AppLog.dictation.log(
                "Beeper response window suppressed (chat app frontmost) id=\(message.id, privacy: .public)"
            )
            return
        }
        let responseWindowID = UUID()
        beeperLastResponseText = text
        beeperLastResponseSender = sender
        beeperIsAwaitingResponse = false
        beeperConnectionStatus = "Beeper response received."
        beeperConnectionSucceeded = true
        settingsNotice = beeperConnectionStatus
        beeperResponseWindowTargets[responseWindowID] = BeeperReplyTarget(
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

    private func refreshCodexMonitor() {
        codexMonitorTask?.cancel()
        codexMonitorTask = nil
        codexSeenAgentMessageIDs.removeAll()
        codexKnownThreadUpdates.removeAll()
        guard codexEnabled, codexMonitorProjectlessTasks else { return }
        // Long-lived: started without iCloud-sync remote-apply provenance.
        codexMonitorTask = SettingsSyncProvenance.withoutRemoteApply {
            Task { [weak self] in
                await self?.monitorCodexProjectlessTasks()
            }
        }
    }

    private func monitorCodexProjectlessTasks() async {
        var isBaseline = true
        var cycle = 0
        while !Task.isCancelled {
            do {
                let monitoredIDs = CodexDesktopState.projectlessThreadIDs()
                    .union(codexOwnedThreadIDs)
                let threads = try await codexClient.listThreads()
                    .filter { monitoredIDs.contains($0.id) }
                if codexConnectionSucceeded != true {
                    AppLog.dictation.log(
                        "Codex monitor connected projectlessThreads=\(threads.count, privacy: .public)"
                    )
                    codexConnectionStatus = "Codex monitoring is active."
                    codexConnectionSucceeded = true
                }
                let fullSweep = cycle % 10 == 0

                for thread in threads {
                    let lastUpdate = codexKnownThreadUpdates[thread.id]
                    guard isBaseline || fullSweep || lastUpdate != thread.updatedAt else {
                        continue
                    }
                    let snapshot = try await codexClient.readThread(thread.id)
                    let messages = snapshot.agentMessages
                    if isBaseline {
                        codexSeenAgentMessageIDs.formUnion(messages.map(\.id))
                    } else {
                        let newMessages = messages.filter {
                            !codexSeenAgentMessageIDs.contains($0.id)
                        }
                        codexSeenAgentMessageIDs.formUnion(messages.map(\.id))
                        if !codexInFlightThreadIDs.contains(thread.id),
                           let message = newMessages.last(where: {
                            $0.phase == nil || $0.phase == "final_answer"
                           }) {
                            showCodexResponse(
                                threadID: thread.id,
                                title: snapshot.thread.displayTitle,
                                text: message.text
                            )
                        }
                    }
                    codexKnownThreadUpdates[thread.id] = thread.updatedAt
                }
                isBaseline = false
                cycle += 1
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                AppLog.dictation.error(
                    "Codex monitoring failed: \(error.localizedDescription, privacy: .public)"
                )
                codexConnectionStatus = "Codex monitoring paused: \(error.localizedDescription)"
                codexConnectionSucceeded = false
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func showCodexResponse(threadID: String,
                                   title: String,
                                   text: String,
                                   isError: Bool = false) {
        let windowID = codexResponseWindowTargets.first {
            $0.value == threadID
        }?.key ?? UUID(uuidString: threadID) ?? UUID()
        codexResponseWindowTargets[windowID] = threadID
        upsertHermesResponseWindow(
            sessionID: windowID,
            source: .codex,
            title: title,
            text: text,
            isError: isError
        )
    }

    private func submitHermesTurn(_ turn: DictationController.TranscriptionOnlyResult,
                                  sessionID: UUID) async {
        let rawTranscript = turn.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTranscript.isEmpty else {
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .error,
                text: HermesAgentClientError.emptyInput.localizedDescription,
                status: .error
            )
            upsertHermesResponseWindow(
                sessionID: sessionID,
                source: .hermes,
                title: "Hermes",
                text: HermesAgentClientError.emptyInput.localizedDescription,
                isError: true
            )
            clearHermesContextCapture(cancel: true)
            return
        }

        guard let session = hermesSessions.first(where: { $0.id == sessionID }) else {
            clearHermesContextCapture(cancel: true)
            return
        }

        let settings = currentHermesSettings(conversationName: session.conversationName)
        let requestID = UUID()
        hermesActiveRequestIDs[sessionID] = requestID
        markHermesRequestStarted(for: sessionID)
        defer {
            if hermesActiveRequestIDs[sessionID] == requestID {
                releaseHermesRequest(for: sessionID)
            }
        }

        do {
            let screenshot = await consumeHermesScreenshot()
            let clipboardText = await consumeHermesClipboardContext()
            let normalizedClipboardText = HermesAgentAPIClient.normalizedClipboardText(clipboardText)
            let imageAttachment = screenshot.map(HermesAgentImageAttachment.init(snapshot:))
            let screenContext = hermesScreenContextEnabled ? turn.screenContext : nil
            let screenContextMethod = hermesScreenContextEnabled ? turn.screenContextMethod : nil
            let transcript = await postProcessHermesTranscriptIfNeeded(
                rawTranscript,
                turn: turn,
                screenContext: screenContext,
                clipboardText: clipboardText
            )
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .user,
                text: transcript,
                contextLabels: hermesContextLabels(
                    screenContext: screenContext,
                    screenshot: screenshot,
                    clipboardText: clipboardText
                ),
                clipboardText: normalizedClipboardText,
                status: .waiting
            )
            let userMessageForHistory = HermesAgentAPIClient.enrichedInputText(
                input: transcript,
                imageAttachment: imageAttachment,
                clipboardText: clipboardText
            )
            let start = Date()
            let response = try await hermesClient.send(
                input: transcript,
                settings: settings,
                imageAttachment: imageAttachment,
                clipboardText: clipboardText
            )
            guard hermesActiveRequestIDs[sessionID] == requestID else { return }
            let hermesSeconds = Date().timeIntervalSince(start)

            await history.append(
                fileURL: turn.fileURL,
                appName: turn.appName,
                bundleID: turn.bundleID,
                transcript: transcript,
                output: "",
                screenContext: screenContext,
                screenContextMethod: screenContextMethod,
                screenImage: screenshot,
                selectedText: turn.selectedText,
                activeTextField: turn.activeTextField,
                llmSystemMessage: nil,
                llmUserMessage: userMessageForHistory,
                transcriptionModel: turn.transcriptionModel,
                llmModel: "Hermes \(response.model)",
                transcriptionSeconds: turn.transcriptionSeconds,
                llmSeconds: hermesSeconds,
                totalSeconds: turn.totalSeconds + hermesSeconds
            )

            updateHermesSession(sessionID) { session in
                session.serverSessionID = response.sessionID ?? session.serverSessionID
                session.status = .responded
                session.updatedAt = Date()
            }
            upsertHermesResponseWindow(
                sessionID: sessionID,
                source: .hermes,
                title: HermesSessionNaming.displayTitle(
                    for: hermesSessions,
                    sessionID: sessionID
                ),
                text: response.text,
                isError: false
            )
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .assistant,
                text: response.text,
                status: .responded
            )
        } catch {
            guard hermesActiveRequestIDs[sessionID] == requestID else { return }
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .error,
                text: error.localizedDescription,
                status: .error
            )
            upsertHermesResponseWindow(
                sessionID: sessionID,
                source: .hermes,
                title: "Hermes Error",
                text: error.localizedDescription,
                isError: true
            )
            clearHermesContextCapture(cancel: true)
        }
    }

    private func submitHermesTextTurn(_ text: String, sessionID: UUID) async {
        let rawText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else { return }

        guard let session = hermesSessions.first(where: { $0.id == sessionID }) else {
            return
        }
        guard canReplyToHermesSession(session) else {
            settingsNotice = "Hermes session is \(session.status.rawValue)."
            return
        }

        let settings = currentHermesSettings(conversationName: session.conversationName)
        let requestID = UUID()
        hermesActiveRequestIDs[sessionID] = requestID
        markHermesRequestStarted(for: sessionID)
        appendHermesChatMessage(
            sessionID: sessionID,
            role: .user,
            text: rawText,
            contextLabels: [],
            status: .waiting
        )
        defer {
            if hermesActiveRequestIDs[sessionID] == requestID {
                releaseHermesRequest(for: sessionID)
            }
        }

        do {
            let start = Date()
            let response = try await hermesClient.send(
                input: rawText,
                settings: settings,
                imageAttachment: nil,
                clipboardText: nil
            )
            guard hermesActiveRequestIDs[sessionID] == requestID else { return }
            let hermesSeconds = Date().timeIntervalSince(start)

            await history.append(
                fileURL: nil,
                appName: "WonderWhisper",
                bundleID: Bundle.main.bundleIdentifier,
                transcript: rawText,
                output: "",
                screenContext: nil,
                screenContextMethod: nil,
                screenImage: nil,
                selectedText: nil,
                activeTextField: nil,
                llmSystemMessage: nil,
                llmUserMessage: rawText,
                transcriptionModel: "Typed",
                llmModel: "Hermes \(response.model)",
                transcriptionSeconds: nil,
                llmSeconds: hermesSeconds,
                totalSeconds: hermesSeconds
            )

            updateHermesSession(sessionID) { session in
                session.serverSessionID = response.sessionID ?? session.serverSessionID
                session.status = .responded
                session.updatedAt = Date()
            }
            upsertHermesResponseWindow(
                sessionID: sessionID,
                source: .hermes,
                title: HermesSessionNaming.displayTitle(
                    for: hermesSessions,
                    sessionID: sessionID
                ),
                text: response.text,
                isError: false
            )
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .assistant,
                text: response.text,
                status: .responded
            )
        } catch {
            guard hermesActiveRequestIDs[sessionID] == requestID else { return }
            appendHermesChatMessage(
                sessionID: sessionID,
                role: .error,
                text: error.localizedDescription,
                status: .error
            )
            upsertHermesResponseWindow(
                sessionID: sessionID,
                source: .hermes,
                title: "Hermes Error",
                text: error.localizedDescription,
                isError: true
            )
        }
    }

    private func postProcessHermesTranscriptIfNeeded(
        _ rawTranscript: String,
        turn: DictationController.TranscriptionOnlyResult,
        screenContext: String?,
        clipboardText: String?
    ) async -> String {
        await postProcessTranscriptIfNeeded(
            rawTranscript,
            enabled: hermesPostProcessingEnabled,
            appName: turn.appName,
            selectedText: turn.selectedText,
            activeTextField: turn.activeTextField,
            screenContextTerms: screenContext,
            clipboardText: clipboardText,
            label: "Hermes"
        )
    }

    private func postProcessBeeperTranscriptIfNeeded(
        _ rawTranscript: String,
        turn: DictationController.TranscriptionOnlyResult
    ) async -> String {
        await postProcessTranscriptIfNeeded(
            rawTranscript,
            enabled: beeperPostProcessingEnabled,
            appName: "Beeper",
            selectedText: turn.selectedText,
            activeTextField: turn.activeTextField,
            screenContextTerms: nil,
            clipboardText: nil,
            label: "Beeper"
        )
    }

    private func postProcessCodexTranscriptIfNeeded(
        _ rawTranscript: String,
        turn: DictationController.TranscriptionOnlyResult
    ) async -> String {
        await postProcessTranscriptIfNeeded(
            rawTranscript,
            enabled: codexPostProcessingEnabled,
            appName: "Codex",
            selectedText: turn.selectedText,
            activeTextField: turn.activeTextField,
            screenContextTerms: nil,
            clipboardText: nil,
            label: "Codex"
        )
    }

    private func postProcessTranscriptIfNeeded(
        _ rawTranscript: String,
        enabled: Bool,
        appName: String?,
        selectedText: String?,
        activeTextField: String?,
        screenContextTerms: String?,
        clipboardText: String?,
        label: String
    ) async -> String {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, simpleLLMEnabled else {
            return trimmed
        }

        let prompt = prompts.first(where: { $0.id == SimplePromptKind.dictation.promptID })
        let system = prompt?.systemPrompt
            ?? SimplePromptComposer.systemPrompt(
                settings: SimpleModeDefaults.effectiveSettings(simpleDictationSettings, for: .dictation)
            )
        let userMessage = PromptBuilder.buildUserMessage(
            transcription: trimmed,
            selectedText: selectedText,
            activeTextField: activeTextField,
            appName: appName,
            screenContents: nil,
            screenContextTerms: screenContextTerms,
            customVocabulary: vocabCustom,
            clipboardText: clipboardText
        )

        do {
            let model = resolvedLLMModel(for: prompt).trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = OpenRouterLLMProvider(
                client: OpenRouterHTTPClient(apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.llmRoute(for: model).keyAlias)
                })
            )
            let settings = LLMSettings(
                endpoint: AppConfig.openrouterChatCompletions,
                model: model,
                systemPrompt: system,
                timeout: max(30, min(120, transcriptionTimeoutSeconds)),
                temperature: llmTemperature,
                openRouterReasoning: openrouterReasoning
            )
            var cleaned = try await provider.process(
                text: userMessage,
                userPrompt: prompt?.userPrompt ?? "",
                settings: settings,
                isDictationCleanup: true
            )
            let rules = vocabSpelling.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rules.isEmpty {
                cleaned = TextReplacement.apply(to: cleaned, withRules: rules)
            }
            let final = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            return final.isEmpty ? trimmed : final
        } catch {
            AppLog.dictation.error("\(label) post-processing failed: \(error.localizedDescription)")
            settingsNotice = "\(label) post-processing failed; sent raw transcript."
            return trimmed
        }
    }

    private func generateHermesTitle(for sessionID: UUID, sourceText: String) {
        guard simpleLLMEnabled else { return }

        let requestID = UUID()
        hermesTitleRequestIDs[sessionID] = requestID
        Task { [weak self] in
            guard let self else { return }
            let title = await self.generateHermesTitleText(from: sourceText)
            await MainActor.run {
                guard self.hermesTitleRequestIDs[sessionID] == requestID else { return }
                self.hermesTitleRequestIDs[sessionID] = nil
                guard let title else { return }
                self.updateHermesSession(sessionID) { session in
                    guard session.title == HermesSessionNaming.defaultTitle else { return }
                    session.title = title
                }
            }
        }
    }

    private func generateHermesTitleText(from sourceText: String) async -> String? {
        do {
            let titleModel = simpleSelectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = OpenRouterLLMProvider(
                client: OpenRouterHTTPClient(apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.llmRoute(for: titleModel).keyAlias)
                })
            )
            let settings = LLMSettings(
                endpoint: AppConfig.openrouterChatCompletions,
                model: titleModel,
                systemPrompt: "You create concise titles for task conversations.",
                timeout: 30,
                temperature: 0.1,
                openRouterReasoning: openrouterReasoning
            )
            let output = try await provider.process(
                text: HermesSessionNaming.promptForGeneratedTitle(sessionText: sourceText),
                userPrompt: "",
                settings: settings
            )
            return HermesSessionNaming.normalizedGeneratedTitle(output)
        } catch {
            AppLog.dictation.error("Hermes title generation failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func releaseHermesRequest(for sessionID: UUID) {
        hermesActiveRequestIDs[sessionID] = nil
        hermesInFlightSessionIDs.remove(sessionID)
        syncHermesRequestStatus()
    }

    private func markHermesRequestStarted(for sessionID: UUID) {
        hermesInFlightSessionIDs.insert(sessionID)
        syncHermesRequestStatus()
    }

    private func syncHermesRequestStatus() {
        hermesIsSending = !hermesInFlightSessionIDs.isEmpty
        hermesPendingResponseCount = hermesInFlightSessionIDs.count
    }

    private func appendHermesChatMessage(sessionID: UUID,
                                         role: HermesChatMessage.Role,
                                         text: String,
                                         contextLabels: [String] = [],
                                         clipboardText: String? = nil,
                                         status: HermesChatSession.Status? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let message = HermesChatMessage(
            role: role,
            text: trimmed,
            contextLabels: contextLabels,
            clipboardText: clipboardText
        )
        var shouldGenerateTitle = false
        updateHermesSession(sessionID) { session in
            if session.messages.isEmpty,
               role == .user,
               session.title == HermesSessionNaming.defaultTitle {
                shouldGenerateTitle = true
            }
            session.messages.append(message)
            session.status = status ?? session.status
            session.updatedAt = message.createdAt
        }
        if shouldGenerateTitle {
            generateHermesTitle(for: sessionID, sourceText: trimmed)
        }
    }

    private func hermesSessionIDForHotkey() -> UUID {
        let target = HermesSessionRouting.hotkeyTarget(
            focusedSessionID: focusedHermesResponseSessionID,
            visibleResponseSessionIDs: hermesResponseWindowStates.map(\.id)
        )

        switch target {
        case .newSession:
            return createHermesSession().id
        case .reply(let sessionID):
            return ensureHermesSessionID(sessionID)
        }
    }

    @discardableResult
    private func ensureHermesSessionID(_ sessionID: UUID?) -> UUID {
        if let sessionID, hermesSessions.contains(where: { $0.id == sessionID }) {
            selectedHermesSessionID = sessionID
            return sessionID
        }
        return createHermesSession().id
    }

    @discardableResult
    private func createHermesSession() -> HermesChatSession {
        let id = UUID()
        let settings = currentHermesSettings()
        let session = HermesChatSession(
            id: id,
            title: HermesSessionNaming.defaultTitle,
            conversationName: HermesSessionNaming.conversationName(
                base: settings.normalizedConversationName,
                id: id
            )
        )
        hermesSessions.insert(session, at: 0)
        saveHermesSessions()
        selectedHermesSessionID = id
        return session
    }

    private func updateHermesSession(_ sessionID: UUID,
                                     mutate: (inout HermesChatSession) -> Void) {
        guard let index = hermesSessions.firstIndex(where: { $0.id == sessionID }) else {
            return
        }
        mutate(&hermesSessions[index])
        saveHermesSessions()
        syncHermesResponseWindowTitle(for: sessionID)
    }

    private func saveHermesSessions() {
        hermesSessions = hermesSessionStore.save(hermesSessions)
        if let selectedHermesSessionID,
           !hermesSessions.contains(where: { $0.id == selectedHermesSessionID }) {
            self.selectedHermesSessionID = hermesSessions.first?.id
        } else if selectedHermesSessionID == nil {
            selectedHermesSessionID = hermesSessions.first?.id
        } else {
            updateHermesChatProjection()
        }
    }

    private func updateHermesChatProjection() {
        hermesChatMessages = selectedHermesSession?.messages ?? []
    }

    private func upsertHermesResponseWindow(sessionID: UUID,
                                            source: HermesResponseSource,
                                            title: String,
                                            text: String,
                                            isHTML: Bool = false,
                                            isError: Bool,
                                            supportsReply: Bool = true,
                                            supportsVoiceReply: Bool? = nil,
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
            supportsVoiceReply: supportsVoiceReply,
            supportsTextReply: supportsTextReply,
            beeperChatID: beeperChatID
        )
        if let index = hermesResponseWindowStates.firstIndex(where: { $0.id == sessionID }) {
            hermesResponseWindowStates[index] = state
        } else {
            hermesResponseWindowStates.append(state)
        }
        hermesResponseWindowState = state
        focusedHermesResponseSessionID = sessionID
        if supportsVoiceReply ?? supportsReply,
           hermesSessions.contains(where: { $0.id == sessionID }) {
            selectedHermesSessionID = sessionID
        }
    }

    /// True when `sessionID` still has a panel on screen, so a burst can be folded into it
    /// instead of opening a second one. `hermesResponseWindowStates` is the record of that: the
    /// controller creates a panel for every state it publishes and every teardown path
    /// (Close, Escape, `windowWillClose`) removes the state before the panel goes.
    // A minimized panel counts as attending, so a burst folds into it rather than opening a second
    // panel for the same chat — one panel, one reply target. It does not stay hidden: the fold
    // bumps `burstArrivals`, and the controller restores and fronts that panel on the change
    // (`HermesResponseWindowLifecycle.burstRestoreSessionIDs`). The bubble carries no count, so
    // absorbing without restoring would mutate the body and the reply target behind an unchanged
    // bubble — the mis-target class this contract exists to prevent.
    func isAttending(sessionID: UUID) -> Bool {
        hermesResponseWindowStates.contains { $0.id == sessionID }
    }

    /// True while this panel holds a voice reply that is still recording. The one reader for the
    /// two guards that protect the locked reply target — Mute and dismissal — so they cannot
    /// drift apart. Deliberately not `isSendingReply`: by send time the target is committed, and
    /// muting or closing during send is required behaviour.
    private func isRecordingReplyPanel(sessionID: UUID) -> Bool {
        hermesResponseWindowStates.first { $0.id == sessionID }?.isRecordingReply ?? false
    }

    /// True while this panel's text composer holds something Dane typed. The draft itself lives in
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
           let chatID = beeperResponseWindowTargets[sessionID]?.chatID {
            flushBeeperResponses(chatID: chatID)
        }
    }

    private func syncHermesResponseWindowTitle(for sessionID: UUID) {
        guard let session = hermesSessions.first(where: { $0.id == sessionID }),
              let index = hermesResponseWindowStates.firstIndex(where: { $0.id == sessionID }),
              hermesResponseWindowStates[index].title != session.title else {
            return
        }
        hermesResponseWindowStates[index].title = session.title
        if hermesResponseWindowState?.id == sessionID {
            hermesResponseWindowState = hermesResponseWindowStates[index]
        }
    }

    private func removeHermesResponseWindow(for sessionID: UUID) {
        hermesResponseWindowStates.removeAll { $0.id == sessionID }
        beeperResponseWindowTargets[sessionID] = nil
        responseWindowDraftSessionIDs.remove(sessionID)
        codexResponseWindowTargets[sessionID] = nil
        if beeperResponseWindowIDForActiveRecording == sessionID {
            beeperResponseWindowIDForActiveRecording = nil
        }
        if hermesResponseWindowState?.id == sessionID {
            hermesResponseWindowState = hermesResponseWindowStates.last
        }
        if focusedHermesResponseSessionID == sessionID {
            focusedHermesResponseSessionID = hermesResponseWindowStates.last?.id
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

    private func hermesContextLabels(screenContext: String?,
                                     screenshot: ScreenCaptureSnapshot?,
                                     clipboardText: String?) -> [String] {
        var labels: [String] = []
        if let screenContext,
           !screenContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            labels.append("Screen text")
        }
        if screenshot != nil {
            labels.append("Screenshot")
        }
        if HermesAgentAPIClient.normalizedClipboardText(clipboardText) != nil {
            labels.append("Clipboard")
        }
        return labels
    }

    /// An enabled integration (Hermes, Beeper, Codex) takes clipboard context, so the pasteboard
    /// is watched; otherwise nothing polls it.
    private var integrationClipboardContextNeeded: Bool {
        (hermesAgentEnabled && hermesClipboardContextEnabled)
            || (beeperEnabled && beeperClipboardContextEnabled)
            || (codexEnabled && codexClipboardContextEnabled)
    }

    private func updateClipboardMonitorEnabled() {
        let enabled = integrationClipboardContextNeeded
        Task { await hermesClipboardMonitor.setMonitoringEnabled(enabled) }
    }

    private func prepareCodexContextCapture() {
        clearCodexContextCapture(cancel: true)
        guard codexClipboardContextEnabled else { return }
        let recordingStartedAt = Date()
        let clipboardMonitor = hermesClipboardMonitor
        let pasteboardChangeCount = Self.currentPasteboardChangeCount()
        let retentionWindow = HermesClipboardContextPolicy.clampedRetentionWindow(
            codexClipboardTimeoutSeconds
        )
        codexClipboardTask = Task.detached(priority: .userInitiated) {
            await DictationViewModel.captureHermesClipboardContext(
                recordingStartedAt: recordingStartedAt,
                pasteboardChangeCount: pasteboardChangeCount,
                retentionWindow: retentionWindow,
                clipboardMonitor: clipboardMonitor
            )
        }
    }

    private func consumeCodexClipboardContext() async -> String? {
        let task = codexClipboardTask
        codexClipboardTask = nil
        return await task?.value
    }

    private func clearCodexContextCapture(cancel: Bool) {
        if cancel {
            codexClipboardTask?.cancel()
        }
        codexClipboardTask = nil
    }

    private func prepareBeeperContextCapture() {
        clearBeeperContextCapture(cancel: true)
        guard beeperClipboardContextEnabled else { return }
        let recordingStartedAt = Date()
        let clipboardMonitor = hermesClipboardMonitor
        let pasteboardChangeCount = Self.currentPasteboardChangeCount()
        let retentionWindow = HermesClipboardContextPolicy.clampedRetentionWindow(
            beeperClipboardTimeoutSeconds
        )
        beeperClipboardTask = Task.detached(priority: .userInitiated) {
            await DictationViewModel.captureHermesClipboardContext(
                recordingStartedAt: recordingStartedAt,
                pasteboardChangeCount: pasteboardChangeCount,
                retentionWindow: retentionWindow,
                clipboardMonitor: clipboardMonitor
            )
        }
    }

    private func consumeBeeperClipboardContext() async -> String? {
        let task = beeperClipboardTask
        beeperClipboardTask = nil
        return await task?.value
    }

    private func clearBeeperContextCapture(cancel: Bool) {
        if cancel {
            beeperClipboardTask?.cancel()
        }
        beeperClipboardTask = nil
    }

    private func prepareHermesContextCapture() {
        clearHermesContextCapture(cancel: true)
        let recordingStartedAt = Date()
        if hermesScreenshotEnabled {
            hermesScreenshotTask = Task.detached(priority: .userInitiated) {
                await DictationViewModel.captureHermesContextScreenshot()
            }
        }
        if hermesClipboardContextEnabled {
            let clipboardMonitor = hermesClipboardMonitor
            let pasteboardChangeCount = Self.currentPasteboardChangeCount()
            let retentionWindow = HermesClipboardContextPolicy.clampedRetentionWindow(
                hermesClipboardTimeoutSeconds
            )
            hermesClipboardTask = Task.detached(priority: .userInitiated) {
                await DictationViewModel.captureHermesClipboardContext(
                    recordingStartedAt: recordingStartedAt,
                    pasteboardChangeCount: pasteboardChangeCount,
                    retentionWindow: retentionWindow,
                    clipboardMonitor: clipboardMonitor
                )
            }
        }
    }

    private func consumeHermesScreenshot() async -> ScreenCaptureSnapshot? {
        let task = hermesScreenshotTask
        hermesScreenshotTask = nil
        return await task?.value
    }

    private func consumeHermesClipboardContext() async -> String? {
        let task = hermesClipboardTask
        hermesClipboardTask = nil
        return await task?.value
    }

    private func clearHermesContextCapture(cancel: Bool) {
        clearHermesScreenshotCapture(cancel: cancel)
        clearHermesClipboardCapture(cancel: cancel)
    }

    private func clearActiveHermesRecording(cancelContext: Bool) {
        activeHermesPromptID = nil
        guard let sessionID = activeHermesRecordingSessionID else {
            if cancelContext {
                clearHermesContextCapture(cancel: true)
            }
            return
        }

        activeHermesRecordingSessionID = nil
        hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingCancelled(
            hermesResponseWindowStates,
            sessionID: sessionID
        )
        if hermesResponseWindowState?.id == sessionID {
            hermesResponseWindowState = HermesResponseWindowLifecycle.replyRecordingCancelled(
                hermesResponseWindowState
            )
        }
        if cancelContext {
            clearHermesContextCapture(cancel: true)
        }
    }

    private func clearActiveBeeperRecording(cancelContext: Bool = false) {
        activeBeeperPromptID = nil
        let responseWindowID = beeperResponseWindowIDForActiveRecording
        let chatID = responseWindowID.flatMap { beeperResponseWindowTargets[$0]?.chatID }
        beeperResponseWindowIDForActiveRecording = nil
        if let responseWindowID {
            hermesResponseWindowStates = HermesResponseWindowLifecycle.replyRecordingCancelled(
                hermesResponseWindowStates,
                sessionID: responseWindowID
            )
            syncCurrentHermesResponseWindowState(sessionID: responseWindowID)
        }
        if cancelContext {
            clearBeeperContextCapture(cancel: true)
        }
        if let chatID,
           beeperMutedUntil(chatID: chatID).map({ $0 > Date() }) != true {
            flushBeeperResponses(chatID: chatID)
        }
    }

    private func clearActiveCodexRecording(cancelContext: Bool = false) {
        activeCodexPromptID = nil
        activeCodexThreadID = nil
        if let responseWindowID = activeCodexResponseWindowID {
            hermesResponseWindowStates = HermesResponseWindowLifecycle
                .replyRecordingCancelled(
                    hermesResponseWindowStates,
                    sessionID: responseWindowID
                )
        }
        activeCodexResponseWindowID = nil
        if cancelContext {
            clearCodexContextCapture(cancel: true)
        }
    }

    private func clearHermesScreenshotCapture(cancel: Bool) {
        if cancel {
            hermesScreenshotTask?.cancel()
        }
        hermesScreenshotTask = nil
    }

    private func clearHermesClipboardCapture(cancel: Bool) {
        if cancel {
            hermesClipboardTask?.cancel()
        }
        hermesClipboardTask = nil
    }

    private nonisolated static func captureHermesContextScreenshot() async -> ScreenCaptureSnapshot? {
        let service = ScreenCaptureService()
        let snapshot = await service.captureActiveWindowImage(maxDimension: 1920, lossless: false)
        if let snapshot {
            AppLog.screen.info(
                "Hermes context screenshot captured method=\(snapshot.method.rawValue, privacy: .public) width=\(snapshot.width) height=\(snapshot.height)"
            )
        } else {
            AppLog.screen.warning("Hermes context screenshot unavailable; sending text-only turn")
        }
        return snapshot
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
            AppLog.dictation.log("Hermes clipboard context captured")
        } else {
            AppLog.dictation.log("Hermes clipboard context skipped because copied text was stale or unavailable")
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
            AppLog.dictation.warning("Hermes clipboard change count unavailable")
            return -1
        }
    }

    private func handlePromptHotkey(
        id: UUID,
        phase: PromptHotkeyManager.TriggerPhase,
        trigger: DictationTriggerTimes = DictationTriggerTimes()
    ) async {
        let state = await controller.currentState()
        if id == HermesAgentHotkey.promptID {
            guard hermesAgentEnabled else { return }
            await handleHermesPromptHotkey(
                id: SimplePromptKind.command.promptID,
                phase: phase,
                currentState: state,
                trigger: trigger
            )
            return
        }
        if id == BeeperHotkey.promptID {
            guard beeperEnabled else { return }
            await handleBeeperPromptHotkey(
                id: SimplePromptKind.dictation.promptID,
                phase: phase,
                currentState: state,
                trigger: trigger
            )
            return
        }
        if id == CodexHotkey.promptID {
            guard codexEnabled else { return }
            await handleCodexPromptHotkey(
                id: SimplePromptKind.command.promptID,
                phase: phase,
                currentState: state,
                trigger: trigger
            )
            return
        }
        if activeHermesPromptID != nil
            || activeBeeperPromptID != nil
            || activeCodexPromptID != nil {
            return
        }

        switch phase {
        case .down:
            promptPressTimes[id] = Date()

            if dictationSessions.isActive {
                // Second press of a toggle-mode dictation; a press during startup is remembered.
                await stopDictationSession(trigger: trigger)
                return
            }
            switch state {
            case .idle, .error:
                await startDictationSession(promptID: id, trigger: trigger)

            case .recording:
                await MainActor.run { 
                    self.recordingStopInProgress = true
                    self.isRecording = false
                    self.recordingStartTimestamp = nil
                    self.recordingStartInProgress = false
                }

                // If we have a selected text prompt override, ensure providers are updated before LLM processing
                if selectedTextPromptOverride != nil {
                    await MainActor.run {
                        // Temporarily apply the selected text prompt to ensure providers use it
                        if let override = self.selectedTextPromptOverride {
                            self.applySelectedTextPromptOverride(override)
                        }
                    }
                    await updateProvidersWithSelectedTextOverride()
                }

                let promptText = await MainActor.run { self.userPrompt }
                await controller.finish(userPrompt: promptText, trigger: trigger)
                await restoreOriginalPromptIfNeeded()

            default:
                break
            }

        case .up:
            guard let start = promptPressTimes.removeValue(forKey: id) else { return }
            let duration = Date().timeIntervalSince(start)
            if duration >= promptPressThreshold, dictationSessions.isActive {
                // Push-to-talk release, also while the session is still starting.
                await stopDictationSession(trigger: trigger)
            } else if duration >= promptPressThreshold {
                let state = await controller.currentState()
                if case .recording = state {
                    await MainActor.run { 
                        self.recordingStopInProgress = true
                        self.isRecording = false
                        self.recordingStartTimestamp = nil
                        self.recordingStartInProgress = false
                    }

                    // If we have a selected text prompt override, ensure providers are updated before LLM processing
                    if selectedTextPromptOverride != nil {
                        await MainActor.run {
                            // Temporarily apply the selected text prompt to ensure providers use it
                            if let override = self.selectedTextPromptOverride {
                                self.applySelectedTextPromptOverride(override)
                            }
                        }
                        await updateProvidersWithSelectedTextOverride()
                    }

                    let promptText = await MainActor.run { self.userPrompt }
                    let activePrompt = await MainActor.run { self.prompts.first(where: { $0.id == id }) }
                    await controller.finish(userPrompt: promptText, activePrompt: activePrompt, trigger: trigger)
                    await restoreOriginalPromptIfNeeded()
                }
            }
        }
    }

    private func updateProviders() {
        // Cancel any existing timer and task
        providerUpdateTimer?.invalidate()
        providerUpdateTimer = nil
        providerUpdateTask?.cancel()

        // Debounce provider updates to avoid excessive reinitialization
        providerUpdateTimer = Timer.scheduledTimer(withTimeInterval: providerUpdateDebounceInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }

            let prompt = self.prompts.prompt(withID: self.selectedPromptID) ?? self.prompts.first
            let task = self.applyProviders(using: prompt)
            self.providerUpdateTask = task
        }
    }

    // Immediately apply provider updates without debouncing (for critical operations)
    private func updateProvidersImmediately() {
        // Cancel any existing timer and task
        providerUpdateTimer?.invalidate()
        providerUpdateTimer = nil
        providerUpdateTask?.cancel()

        let prompt = prompts.prompt(withID: selectedPromptID) ?? prompts.first
        let task = applyProviders(using: prompt)
        providerUpdateTask = task
    }

    @discardableResult
    private func applyProviders(using prompt: PromptConfiguration?) -> Task<Void, Never> {
        let configuration = makeConfiguration(using: prompt)
        refreshParakeetResidency()
        refreshCohereNanoResidency()
        return Task {
            // A superseded update never lands: applying is one controller step, all or nothing.
            guard !Task.isCancelled else { return }
            await controller.apply(configuration)
        }
    }

    /// Resolves everything a dictation with `prompt` needs, synchronously, so a hotkey start can
    /// hand it to the controller before any async work.
    private func makeConfiguration(
        using prompt: PromptConfiguration?,
        systemPromptOverride: String? = nil
    ) -> DictationConfiguration {
        // Update settings using the configured system prompt, rendered with current vocabulary/spelling placeholders
        let session = sessionVoiceModel(for: prompt)
        let voiceModel = session.model
        configuredParakeetKind = session.selectedParakeet
        let voiceLanguage = resolvedVoiceLanguage(for: prompt)
        let voiceVocabularyTerms = VoiceVocabularyKeyterms.terms(
            customVocabulary: vocabCustom,
            spellingCorrections: vocabSpelling
        )
        var tSettings = TranscriptionSettings(
            endpoint: AppConfig.groqAudioTranscriptions,
            model: voiceModel,
            timeout: max(5, min(120, transcriptionTimeoutSeconds)),
            language: voiceLanguage,
            vocabularyTerms: voiceVocabularyTerms
        )
        let modelForActivePrompt = resolvedLLMModel(for: prompt)
        let canonicalModelForActivePrompt = modelForActivePrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        // Get cached transcription provider
        let provider = getCachedTranscriptionProvider(for: voiceModel)

        if voiceModel.lowercased().contains("parakeet") {
            tSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: voiceModel,
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if QwenASRManager.isQwenModel(voiceModel) {
            tSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: voiceModel,
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if CohereNanoTranscriptionProvider.isCohereNanoModel(voiceModel) {
            tSettings = TranscriptionSettings(
                endpoint: URL(string: "https://localhost")!,
                model: voiceModel,
                language: voiceLanguage
            )
        } else if voiceModel == "groq-streaming" {
            let actualModel = AppConfig.defaultTranscriptionModel
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.groqAudioTranscriptions,
                model: actualModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if Self.isOpenRouterTranscriptionModel(voiceModel) {
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.openrouterAudioTranscriptions,
                model: voiceModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if voiceModel == AppConfig.defaultXAIStreamingTranscriptionModel {
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.xaiSpeechToTextStreaming,
                model: voiceModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if voiceModel == AppConfig.defaultXAITranscriptionModel {
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.xaiSpeechToText,
                model: voiceModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else if CohereTranscriptionProvider.isCohereModel(voiceModel) {
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.cohereAudioTranscriptions,
                model: voiceModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        } else {
            tSettings = TranscriptionSettings(
                endpoint: AppConfig.groqAudioTranscriptions,
                model: voiceModel,
                timeout: max(5, min(120, transcriptionTimeoutSeconds)),
                language: voiceLanguage,
                vocabularyTerms: voiceVocabularyTerms
            )
        }

        let renderedSystem = systemPromptOverride ?? systemPrompt
        // Align LLM timeout with the user-configured timeout setting
        let llmTimeout = max(5, min(120, transcriptionTimeoutSeconds))
        let routingForActivePrompt = resolvedOpenRouterRouting(for: prompt)
        let reasoningForActivePrompt = resolvedOpenRouterReasoning(for: prompt)
        let llmProviderToApply = OpenRouterLLMProvider(
            client: OpenRouterHTTPClient(apiKeyProvider: {
                KeychainService().getSecret(forKey: AppConfig.llmRoute(for: canonicalModelForActivePrompt).keyAlias)
            }),
            routingPrefProvider: { routingForActivePrompt }
        )
        let lSettings = LLMSettings(
            endpoint: AppConfig.openrouterChatCompletions,
            model: canonicalModelForActivePrompt,
            systemPrompt: renderedSystem,
            timeout: llmTimeout,
            temperature: llmTemperature,
            openRouterReasoning: reasoningForActivePrompt
        )

        return DictationConfiguration(
            transcriber: provider,
            transcriberSettings: tSettings,
            llm: llmProviderToApply,
            llmSettings: lSettings,
            llmEnabled: llmEnabled,
            screenContextEnabled: resolvedScreenContext(for: prompt),
            screenContextCaptureMode: resolvedScreenContextCaptureMode(for: prompt),
            clipboardContextEnabled: resolvedClipboardContext(for: prompt),
            selectedTextEnabled: resolvedSelectedText(for: prompt),
            activeTextFieldEnabled: resolvedActiveTextField(for: prompt),
            screenImageEnabled: resolvedScreenImage(for: prompt),
            autoMuteEnabled: autoMuteEnabled
        )
    }

    // Reprocess a saved history entry with current settings
    var isDictationBusy: Bool {
        isRecording || ["Transcribing", "Processing", "Inserting"].contains(status)
    }

    func reprocessHistoryEntry(_ entry: HistoryEntry) async {
        await waitForLatestProviderUpdate()
        await controller.reprocess(entry: entry, userPrompt: userPrompt)
    }

    // Paste the last transcription output (LLM if present; else raw transcript)
    func pasteLastTranscription() {
        guard let first = history.entries.first else { return }
        let text = first.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? first.transcript : first.output
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        Task { await controller.insert(text) }
    }

    private func updateProvidersWithSelectedTextOverride() async {
        // Cancel any existing timer and task
        providerUpdateTimer?.invalidate()
        providerUpdateTimer = nil
        providerUpdateTask?.cancel()

        // Use the selected text prompt override for this session, and wait for it so the stop
        // that follows processes with the override applied. It replaces the transcriber only
        // when the prompt names its own voice model.
        let prompt = selectedTextPromptOverride
        let configuration = makeConfiguration(using: prompt)
        let replacingTranscriber = prompt?.voiceModelOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        // A language the prompt sets itself still applies when the session keeps its model.
        let hasLanguageOverride = prompt?.voiceLanguageOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let languageOverride = hasLanguageOverride ? configuration.transcriberSettings.language : nil
        let task = Task {
            guard !Task.isCancelled else { return }
            await controller.applySessionOverride(
                configuration,
                replacingTranscriber: replacingTranscriber,
                languageOverride: languageOverride
            )
        }
        providerUpdateTask = task
        await task.value
    }

    // MARK: - Provider Cache Management

    private func getCachedTranscriptionProvider(for model: String) -> TranscriptionProvider? {
        if let cached = transcriptionProviderCache[model] {
            return cached
        }

        let provider: TranscriptionProvider
        if model.lowercased().contains("parakeet") {
            // Every Parakeet model id shares the one resident dictation instance.
            provider = dictationParakeetProvider()
        } else if QwenASRManager.isQwenModel(model) {
            provider = QwenASRTranscriptionProvider()
        } else if CohereNanoTranscriptionProvider.isCohereNanoModel(model) {
            provider = CohereNanoTranscriptionProvider.shared
        } else if model == "groq-streaming" {
            // Keep the existing engine identifier for settings compatibility, but use
            // Groq's stable file upload path. Soniox is the real-time streaming engine.
            provider = GroqTranscriptionProvider(client: MultipartHTTPClient(.groq, apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.groqAPIKeyAlias) }))
        } else if model == "soniox-streaming" {
            let sonioxProvider = SonioxStreamingProvider(
                apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.sonioxAPIKeyAlias) },
                vocabularyProvider: { [weak self] in self?.vocabCustom },
                languageProvider: { [weak self] in self?.transcriptionLanguage },
                realtimeOptions: .dictation
            )
            // Wire up preview callback for live transcript overlay
            Task {
                await sonioxProvider.setOnPreviewUpdate { [weak self] text in
                    Task { @MainActor in
                        self?.sonioxPreviewText = text
                    }
                }
            }
            provider = sonioxProvider
        } else if Self.isOpenRouterTranscriptionModel(model) {
            provider = OpenRouterTranscriptionProvider(
                client: OpenRouterHTTPClient(apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.openrouterAPIKeyAlias)
                })
            )
        } else if model == AppConfig.defaultXAIStreamingTranscriptionModel {
            let xaiStreamingProvider = XAIStreamingTranscriptionProvider(
                apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.xaiAPIKeyAlias) }
            )
            Task {
                await xaiStreamingProvider.setOnPreviewUpdate { [weak self] text in
                    Task { @MainActor in
                        self?.sonioxPreviewText = text
                    }
                }
            }
            provider = xaiStreamingProvider
        } else if model == AppConfig.defaultXAITranscriptionModel {
            provider = XAITranscriptionProvider(
                client: MultipartHTTPClient(.xai, apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.xaiAPIKeyAlias)
                })
            )
        } else if CohereTranscriptionProvider.isCohereModel(model) {
            provider = CohereTranscriptionProvider(
                client: MultipartHTTPClient(.cohere, apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.cohereAPIKeyAlias)
                })
            )
        } else {
            provider = GroqTranscriptionProvider(client: MultipartHTTPClient(.groq, apiKeyProvider: { KeychainService().getSecret(forKey: AppConfig.groqAPIKeyAlias) }))
        }

        transcriptionProviderCache[model] = provider
        return provider
    }

}

private struct PromptBootstrap {
    let prompts: [PromptConfiguration]
    let selectedID: UUID
    let activeSystem: String
    let activeUser: String
}

enum SimpleDefaultsKey {
    static let dictationSettings = "simple.dictation.settings"
    static let commandSettings = "simple.command.settings"
    static let dictationPromptTemplates = "simple.dictation.promptTemplates"
    static let selectedModel = "simple.model.selected"
    static let customModels = "simple.model.custom"
    static let llmEnabled = "simple.llm.enabled"
    static let voiceEngine = "simple.voice.engine"
    static let openRouterTranscriptionModel = "transcription.openrouter.model"
    static let sidebar = "simple.sidebar.selection"
    static let hermesSelection = "hermes.shortcut.selection"
    static let hermesScreenContextEnabled = "hermes.context.screenText.enabled"
    static let hermesScreenshotEnabled = "hermes.context.screenshot.enabled"
    static let hermesClipboardContextEnabled = "hermes.context.clipboard.enabled"
    static let hermesClipboardTimeoutSeconds = "hermes.context.clipboard.timeoutSeconds"
    static let hermesPostProcessingEnabled = "hermes.postProcessing.enabled"
    static let codexEnabled = "codex.enabled"
    static let codexRootFolder = "codex.rootFolder"
    static let codexSelection = "codex.shortcut.selection"
    static let codexPinNewTasks = "codex.pinNewTasks"
    static let codexMonitorProjectlessTasks = "codex.monitorProjectlessTasks"
    static let codexPostProcessingEnabled = "codex.postProcessing.enabled"
    static let codexClipboardContextEnabled = "codex.context.clipboard.enabled"
    static let codexClipboardTimeoutSeconds = "codex.context.clipboard.timeoutSeconds"
    static let codexOwnedThreadIDs = "codex.ownedThreadIDs"
    static let beeperSelection = "beeper.shortcut.selection"
    static let beeperPostProcessingEnabled = "beeper.postProcessing.enabled"
    static let beeperClipboardContextEnabled = "beeper.context.clipboard.enabled"
    static let beeperClipboardTimeoutSeconds = "beeper.context.clipboard.timeoutSeconds"
    static let beeperResponseMonitoringEnabled = "beeper.response.monitoring.enabled"
    static let beeperResponsePollingIntervalSeconds = "beeper.response.polling.intervalSeconds"
    static let beeperSuppressWhenChatAppFrontmost = "beeper.response.suppressWhenChatAppFrontmost"
}

private extension DictationViewModel {
    static func clampedBeeperPollingInterval(_ value: Double) -> Double {
        max(2, min(60, value))
    }

    static func sortBeeperMessagesAscending(_ lhs: BeeperMessage, _ rhs: BeeperMessage) -> Bool {
        if let leftDate = lhs.timestamp, let rightDate = rhs.timestamp, leftDate != rightDate {
            return leftDate < rightDate
        }
        if let leftSort = lhs.sortKey, let rightSort = rhs.sortKey, leftSort != rightSort {
            return leftSort < rightSort
        }
        return lhs.id < rhs.id
    }

    static func runModelComparison(request: ModelComparisonRequest,
                                   userMessage: String,
                                   userPrompt: String,
                                   systemPrompt: String,
                                   timeout: TimeInterval,
                                   temperature: Double,
                                   spellingRules: String,
                                   routing: String) async -> ModelComparisonResult {
        let start = Date()
        do {
            let provider = OpenRouterLLMProvider(
                client: OpenRouterHTTPClient(apiKeyProvider: {
                    KeychainService().getSecret(forKey: AppConfig.llmRoute(for: request.model.id).keyAlias)
                }),
                routingPrefProvider: { routing }
            )
            let settings = LLMSettings(
                endpoint: AppConfig.openrouterChatCompletions,
                model: request.model.id.trimmingCharacters(in: .whitespacesAndNewlines),
                systemPrompt: systemPrompt,
                timeout: timeout,
                temperature: temperature,
                openRouterReasoning: request.reasoning
            )
            var output = try await provider.process(
                text: userMessage,
                userPrompt: userPrompt,
                settings: settings
            )
            let rules = spellingRules.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rules.isEmpty {
                output = TextReplacement.apply(to: output, withRules: rules)
            }
            return ModelComparisonResult(
                modelID: request.model.id,
                modelName: request.model.name,
                reasoning: request.reasoning,
                output: output.trimmingCharacters(in: .whitespacesAndNewlines),
                duration: Date().timeIntervalSince(start),
                errorMessage: nil
            )
        } catch {
            return ModelComparisonResult(
                modelID: request.model.id,
                modelName: request.model.name,
                reasoning: request.reasoning,
                output: "",
                duration: Date().timeIntervalSince(start),
                errorMessage: error.localizedDescription
            )
        }
    }

    static func loadSimpleSelectedModel() -> String {
        let stored = AppConfig.defaults.string(forKey: SimpleDefaultsKey.selectedModel) ?? SimpleModeDefaults.defaultModelID
        return stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? SimpleModeDefaults.defaultModelID : stored
    }

    static func loadSimpleCustomModels() -> [String] {
        AppConfig.defaults.stringArray(forKey: SimpleDefaultsKey.customModels) ?? []
    }

    static func loadCustomDictationPromptTemplates() -> [SimplePromptTemplate] {
        guard let data = AppConfig.defaults.data(forKey: SimpleDefaultsKey.dictationPromptTemplates),
              let decoded = try? JSONDecoder().decode([SimplePromptTemplate].self, from: data) else {
            return []
        }
        var seen: Set<String> = []
        return decoded.compactMap { template in
            let trimmed = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return nil }
            seen.insert(key)

            var sanitized = template
            sanitized.name = trimmed
            sanitized.source = .custom
            return sanitized
        }
    }

    static func loadSimpleLLMEnabled() -> Bool {
        if AppConfig.defaults.object(forKey: SimpleDefaultsKey.llmEnabled) == nil {
            return true
        }
        return AppConfig.defaults.bool(forKey: SimpleDefaultsKey.llmEnabled)
    }

    static func loadSimpleVoiceEngine() -> SimpleVoiceEngine {
        let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.voiceEngine) ?? SimpleVoiceEngine.parakeetLocal.rawValue
        let engine = SimpleVoiceEngine(rawValue: raw) ?? .parakeetLocal
        return engine.isAvailable ? engine : .parakeetLocal
    }

    static func loadOpenRouterTranscriptionModel() -> String {
        OpenRouterVoiceModel.loadSaved(
            defaults: AppConfig.defaults,
            key: SimpleDefaultsKey.openRouterTranscriptionModel
        )
    }

    static func loadOpenRouterReasoning() -> OpenRouterReasoningMode {
        let raw = AppConfig.defaults.string(forKey: "llm.openrouter.reasoning") ?? OpenRouterReasoningMode.omit.rawValue
        return OpenRouterReasoningMode(rawValue: raw) ?? .omit
    }

    static func voiceModel(for engine: SimpleVoiceEngine, openRouterModel: String) -> String {
        if engine == .openRouterTranscription {
            return OpenRouterVoiceModel.upgraded(openRouterModel)
        }
        return engine.transcriptionModel
    }

    static func isOpenRouterTranscriptionModel(_ model: String) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed == SimpleVoiceEngine.openRouterTranscription.transcriptionModel
            || trimmed == AppConfig.defaultOpenRouterTranscriptionModel
            || trimmed.contains("/")
    }

    static func loadSimpleSidebarSelection() -> SimpleSidebarItem {
        let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.sidebar) ?? SimpleSidebarItem.dictation.rawValue
        return SimpleSidebarItem(rawValue: raw) ?? .dictation
    }

    static func loadHermesSelection() -> HotkeyManager.Selection? {
        if let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.hermesSelection) {
            return HotkeyManager.Selection(rawValue: raw)
        }
        let fallback: HotkeyManager.Selection = .backslash
        let dictation = loadSimpleSettings(for: .dictation).selection
        let command = loadSimpleSettings(for: .command).selection
        return fallback == dictation || fallback == command ? nil : fallback
    }

    func persistHermesSelection() {
        if let hermesSelection {
            AppConfig.defaults.set(hermesSelection.rawValue, forKey: SimpleDefaultsKey.hermesSelection)
        } else {
            AppConfig.defaults.removeObject(forKey: SimpleDefaultsKey.hermesSelection)
        }
    }

    static func loadBeeperSelection() -> HotkeyManager.Selection? {
        guard let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.beeperSelection) else {
            return nil
        }
        return HotkeyManager.Selection(rawValue: raw)
    }

    func persistBeeperSelection() {
        if let beeperSelection {
            AppConfig.defaults.set(beeperSelection.rawValue, forKey: SimpleDefaultsKey.beeperSelection)
        } else {
            AppConfig.defaults.removeObject(forKey: SimpleDefaultsKey.beeperSelection)
        }
    }

    static func loadCodexSelection() -> HotkeyManager.Selection? {
        guard let raw = AppConfig.defaults.string(forKey: SimpleDefaultsKey.codexSelection) else {
            return nil
        }
        return HotkeyManager.Selection(rawValue: raw)
    }

    func persistCodexSelection() {
        if let codexSelection {
            AppConfig.defaults.set(codexSelection.rawValue, forKey: SimpleDefaultsKey.codexSelection)
        } else {
            AppConfig.defaults.removeObject(forKey: SimpleDefaultsKey.codexSelection)
        }
    }

    static func loadCodexOwnedThreadIDs() -> Set<String> {
        Set(AppConfig.defaults.stringArray(forKey: SimpleDefaultsKey.codexOwnedThreadIDs) ?? [])
    }

    static func saveCodexOwnedThreadIDs(_ threadIDs: Set<String>) {
        AppConfig.defaults.set(threadIDs.sorted(), forKey: SimpleDefaultsKey.codexOwnedThreadIDs)
    }
}

private extension DictationViewModel {
    static let favoriteOpenRouterModelsKey = "simple.openrouter.favorites"

    static func loadFavoriteOpenRouterModels() -> [FavoriteOpenRouterModel] {
        let defaults = AppConfig.defaults
        if let data = defaults.data(forKey: favoriteOpenRouterModelsKey),
           let decoded = try? JSONDecoder().decode([FavoriteOpenRouterModel].self, from: data) {
            var seen: Set<String> = []
            var result: [FavoriteOpenRouterModel] = []
            for item in decoded {
                if seen.insert(item.id.lowercased()).inserted {
                    result.append(item)
                }
            }
            return result
        }
        return [
            FavoriteOpenRouterModel(id: "anthropic/claude-haiku-latest", name: "Anthropic · Claude Haiku Latest"),
            FavoriteOpenRouterModel(id: "openai/gpt-5.5", name: "OpenAI · GPT-5.5")
        ]
    }

    @MainActor
    func waitForLatestProviderUpdate() async {
        if let task = providerUpdateTask {
            await task.value
        }
    }

    static func bootstrapPromptLibrary(initialSystem: String, initialUser: String, legacyBasePrompt: String) -> PromptBootstrap {
        let defaults = AppConfig.defaults
        var loaded: [PromptConfiguration] = []
        if let data = defaults.data(forKey: "prompts.library"), let decoded = try? JSONDecoder().decode([PromptConfiguration].self, from: data) {
            loaded = decoded.map { prompt in
                var migrated = prompt
                migrated.systemPrompt = SimpleModeDefaults.migratingLegacyScreenContextTag(
                    in: prompt.systemPrompt
                )
                return migrated
            }
        }
        if loaded.isEmpty {
            let defaultPrompt = PromptConfiguration(
                name: "Default",
                systemPrompt: initialSystem.isEmpty ? AppConfig.defaultSystemPromptTemplate : initialSystem,
                userPrompt: initialUser.isEmpty ? legacyBasePrompt : initialUser,
                shortcut: nil
            )
            loaded = [defaultPrompt]
        }
        let selectedID: UUID
        if let idString = defaults.string(forKey: "prompts.selected.id"), let id = UUID(uuidString: idString), loaded.contains(where: { $0.id == id }) {
            selectedID = id
        } else {
            selectedID = loaded.first?.id ?? UUID()
        }
        let active = loaded.first(where: { $0.id == selectedID }) ?? loaded.first ?? PromptConfiguration(name: "Default", systemPrompt: initialSystem, userPrompt: initialUser)
        return PromptBootstrap(prompts: loaded, selectedID: active.id, activeSystem: active.systemPrompt, activeUser: active.userPrompt)
    }

    func resolvedLLMModel(for prompt: PromptConfiguration?) -> String {
        if let override = prompt?.llmModelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        let fallback = llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? AppConfig.defaultLLMModel : fallback
    }

    func resolvedClipboardContext(for prompt: PromptConfiguration?) -> Bool {
        if !clipboardContextEnabled { return false }
        if let override = prompt?.clipboardContextOverride {
            return clipboardContextEnabled && override
        }
        return clipboardContextEnabled
    }

    func resolvedScreenContext(for prompt: PromptConfiguration?) -> Bool {
        if !screenContextEnabled { return false }
        if let override = prompt?.screenContextOverride {
            return screenContextEnabled && override
        }
        return screenContextEnabled
    }

    func resolvedScreenContextCaptureMode(for prompt: PromptConfiguration?) -> ScreenContextCaptureMode {
        if let override = prompt?.screenContextCaptureOverride {
            return override
        }
        return screenContextCaptureMode
    }

    func resolvedSelectedText(for prompt: PromptConfiguration?) -> Bool {
        if let override = prompt?.selectedTextOverride {
            return override
        }
        return true
    }

    func resolvedActiveTextField(for prompt: PromptConfiguration?) -> Bool {
        if let override = prompt?.activeTextFieldOverride {
            return override
        }
        return true
    }

    func resolvedScreenImage(for prompt: PromptConfiguration?) -> Bool {
        guard resolvedScreenContext(for: prompt) else { return false }
        if let override = prompt?.includeScreenImageOverride {
            return override
        }
        return false
    }

    func resolvedVoiceModel(for prompt: PromptConfiguration?) -> String {
        if let override = prompt?.voiceModelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            if override == SimpleVoiceEngine.openRouterTranscription.transcriptionModel {
                return Self.voiceModel(
                    for: .openRouterTranscription,
                    openRouterModel: openRouterTranscriptionModel
                )
            }
            return override
        }
        let fallback = transcriptionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if fallback == SimpleVoiceEngine.openRouterTranscription.transcriptionModel {
            return Self.voiceModel(
                for: .openRouterTranscription,
                openRouterModel: openRouterTranscriptionModel
            )
        }
        return fallback.isEmpty ? AppConfig.defaultTranscriptionModel : fallback
    }

    func resolvedVoiceLanguage(for prompt: PromptConfiguration?) -> String {
        if let override = prompt?.voiceLanguageOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        let fallback = transcriptionLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "en" : fallback
    }
}

extension DictationViewModel {
    static func loadSimpleSettings(
        for kind: SimplePromptKind,
        defaults: UserDefaults = AppConfig.defaults
    ) -> SimplePromptSettings {
        let key: String = (kind == .dictation) ? SimpleDefaultsKey.dictationSettings : SimpleDefaultsKey.commandSettings
        if let data = defaults.data(forKey: key),
           var decoded = try? JSONDecoder().decode(SimplePromptSettings.self, from: data) {
            // An unedited earlier default gains the new default rules once; the upgraded text
            // is saved so it is not re-evaluated. Edited rules and every other field stay.
            var upgradedAny = false
            if kind == .dictation,
               let upgraded = SimpleModeDefaults.upgradedDictationRules(decoded.rules) {
                decoded.rules = upgraded
                upgradedAny = true
                AppLog.dictation.log("SimpleSettings: upgraded unedited default dictation rules")
            }
            // The same for an unedited default footer; an edited footer is never touched.
            if kind == .dictation,
               let upgraded = SimpleModeDefaults.upgradedDictationFooter(decoded.footer) {
                decoded.footer = upgraded
                upgradedAny = true
                AppLog.dictation.log("SimpleSettings: upgraded unedited default dictation footer")
            }
            if upgradedAny, let upgradedData = try? JSONEncoder().encode(decoded) {
                defaults.set(upgradedData, forKey: key)
            }
            // An emptied part loads empty; its default applies when the prompt is composed.
            return SimpleModeDefaults.editableSettings(decoded, for: kind)
        }
        return SimpleModeDefaults.settings(for: kind)
    }
}
