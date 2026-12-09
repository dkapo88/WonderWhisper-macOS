import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import OSLog
import os.signpost

/// Everything a dictation needs from its prompt, resolved before it starts and applied in one
/// step, so a session can never mix the previous prompt's provider or settings with its own.
struct DictationConfiguration {
    var transcriber: TranscriptionProvider?
    var transcriberSettings: TranscriptionSettings
    var llm: OpenRouterLLMProvider
    var llmSettings: LLMSettings
    var llmEnabled: Bool
    var screenContextEnabled: Bool
    var screenContextCaptureMode: ScreenContextCaptureMode
    var clipboardContextEnabled: Bool
    var selectedTextEnabled: Bool
    var activeTextFieldEnabled: Bool
    var screenImageEnabled: Bool
    var autoMuteEnabled: Bool
}

/// What a dictation reads from the frontmost app and the screen. `ScreenContextService` is the
/// live implementation; the replay tests substitute scripted answers.
protocol DictationScreenContextProviding {
    func frontmostAppNameAndBundle() -> (name: String?, bundleId: String?)
    func selectedText() -> String?
    func activeTextField() -> String?
    func captureFullScreenContextTerms(preferAccurate: Bool) async -> ScreenContextPreprocessingResult?
}

extension ScreenContextService: DictationScreenContextProviding {}

actor DictationController {
    private let spLog = OSLog(subsystem: AppConfig.bundleIdentifier, category: "Dictation-SP")
    enum State: Equatable { case idle, recording, transcribing, processing, inserting, error(String) }
    struct TranscriptionOnlyResult: Equatable {
        var fileURL: URL?
        var appName: String?
        var bundleID: String?
        var transcript: String
        var screenContext: String?
        var screenContextMethod: String?
        var selectedText: String?
        var activeTextField: String?
        var transcriptionModel: String
        var transcriptionSeconds: Double
        var totalSeconds: Double
    }
    private(set) var state: State = .idle {
        didSet {
            // A configuration that arrived mid-session lands once the session is over.
            guard deferredConfiguration != nil, !isSessionActive else { return }
            Task { await self.applyDeferredConfigurationIfIdle() }
        }
    }
    /// The newest configuration received while a session was active (see `apply`).
    private var deferredConfiguration: DictationConfiguration?

    private let recorder: DictationAudioCapturing
    private var transcriber: TranscriptionProvider
    private var transcriberSettings: TranscriptionSettings
    private var llm: OpenRouterLLMProvider
    private var llmSettings: LLMSettings
    private let inserter: DictationTextInserting
    private let screenContext: any DictationScreenContextProviding
    private let history: HistoryStore?
    private let conversationHistoryStore: ConversationHistoryStore
    /// Holds `dictation.deterministicFormatting.enabled`; tests pass their own suite.
    private let formattingDefaults: UserDefaults

    private var llmEnabled: Bool = true
    private var screenContextEnabled: Bool = true
    private var screenImageEnabled: Bool = false
    private var clipboardContextEnabled: Bool = false
    private var selectedTextEnabled: Bool = true
    private var activeTextFieldEnabled: Bool = true
    private var currentRecordingURL: URL?
    private var insertionTargetProcessIdentifier: pid_t?
    private var preCapturedScreenText: String?
    private var preCapturedScreenMethod: String?
    private var preCapturedSelectedText: String?
    private var preCapturedActiveTextField: String?
    private var clipboardSnapshotForSession: String?
    private let clipboardMonitor = ClipboardContextMonitor(startsEnabled: false)
    private let clipboardWindowSeconds: TimeInterval = 10
    private var screenContextCaptureGeneration: Int = 0
    private var screenContextCaptureTask: Task<Void, Never>?
    private let screenContextStopWaitSeconds: TimeInterval = 0.5

    private var screenContextCaptureMode: ScreenContextCaptureMode = .image
    private var autoMuteEnabled: Bool = false
    var autoMuteEnabledForTesting: Bool { autoMuteEnabled }

    /// The streaming provider instance captured at session start. Finalizing this exact
    /// instance (instead of re-reading `transcriber`) prevents a mid-session provider swap
    /// from finalizing the wrong object and discarding the audio.
    private var activeStreamingProvider: TranscriptionProvider? {
        didSet { onParakeetLiveChange?(activeStreamingProvider is ParakeetTranscriptionProvider) }
    }
    /// Facts for a Soniox session's `context.general`, read synchronously at start so they
    /// never delay recording. Screen capture is not awaited: it starts after the stream.
    private let sonioxSessionFacts: SonioxSessionFacts
    /// Told when this dictation's captured Parakeet live session starts or ends (overlay).
    private var onParakeetLiveChange: (@Sendable (Bool) -> Void)?
    /// File-capable transcriber used to recover an empty streaming result. Soniox cannot
    /// transcribe files, so without this an empty Soniox stream silently drops the whole
    /// utterance even though a backup recording exists. Typically a Groq provider.
    private let fileFallbackTranscriber: TranscriptionProvider?

    /// Surfaces a dictation failure to the UI. Without this, a dead stream plus a failed
    /// recovery is indistinguishable from silence: the preview overlay hides on stop and
    /// nothing else reports the error.
    private var onUserFacingError: (@Sendable (String) async -> Void)?
    /// Told once a dictation's text has been pasted, before the state returns to idle.
    private var onInserted: (@Sendable () async -> Void)?

    /// Stage timeline of the dictation in progress, logged as one `[Timing]` line when it ends.
    private var stageTimings: DictationStageTimings?
    private var timingSessionCounter = 0
    /// Monotonic clock for every stage time (`DictationClock.now`); tests pass a scripted one.
    private let now: @Sendable () -> TimeInterval
    /// Receives each dictation's finished stage timeline, as it is logged.
    private var onStageTimings: (@Sendable (DictationStageTimings) -> Void)?

    /// Recording keeps running this long after a release or toggle stop, so the last word is not
    /// clipped. Cancel (Escape) during the tail stops at once.
    static let defaultReleaseTail: TimeInterval = 0.2
    /// A clip of exact zeros at least this long tells the user the mic sent nothing.
    static let digitalSilenceNoticeSeconds: TimeInterval = 0.4
    private let releaseTail: TimeInterval
    private var releaseTailTask: Task<Void, Error>?
    /// When the release tail in progress began; nil once its length is recorded.
    private var releaseTailStartedAt: TimeInterval?
    /// Set while a stop is finishing, so repeated stop requests finalise once.
    private var stopInProgress = false
    /// Bumped by every start and cancel; a stop that resumes into a newer epoch does nothing.
    private var sessionEpoch = 0
    /// True when the recorder's finish delegate reported success for the current recording.
    private var recordingFinishedCleanly = false

    init(recorder: DictationAudioCapturing,
         transcriber: TranscriptionProvider,
         transcriberSettings: TranscriptionSettings,
         llm: OpenRouterLLMProvider,
         llmSettings: LLMSettings,
         inserter: DictationTextInserting,
         screenContext: any DictationScreenContextProviding = ScreenContextService(),
         history: HistoryStore? = nil,
         fileFallbackTranscriber: TranscriptionProvider? = nil,
         releaseTail: TimeInterval = DictationController.defaultReleaseTail,
         formattingDefaults: UserDefaults = AppConfig.defaults,
         sonioxSessionFacts: @escaping SonioxSessionFacts =
            DictationController.liveSonioxSessionFacts,
         clock: @escaping @Sendable () -> TimeInterval = DictationClock.now) {
        self.recorder = recorder
        self.now = clock
        self.sonioxSessionFacts = sonioxSessionFacts
        self.releaseTail = releaseTail
        self.transcriber = transcriber
        self.transcriberSettings = transcriberSettings
        self.llm = llm
        self.llmSettings = llmSettings
        self.inserter = inserter
        self.screenContext = screenContext
        self.history = history
        self.fileFallbackTranscriber = fileFallbackTranscriber
        self.conversationHistoryStore = ConversationHistoryStore()
        self.formattingDefaults = formattingDefaults
    }

    private var currentPrompt: PromptConfiguration?

    typealias SonioxSessionFacts = @Sendable () -> [SonioxContext.GeneralEntry]

    /// The user's name and the app in front when dictation starts. Both are in-memory reads.
    static let liveSonioxSessionFacts: SonioxSessionFacts = {
        SonioxContext.dictationGeneral(
            userName: MeetingSpeakerDirectory.currentUserName(),
            activeApp: NSWorkspace.shared.frontmostApplication?.localizedName
        )
    }

    func setOnUserFacingError(_ callback: @escaping @Sendable (String) async -> Void) {
        onUserFacingError = callback
    }

    func setOnParakeetLiveChange(_ callback: @escaping @Sendable (Bool) -> Void) {
        onParakeetLiveChange = callback
    }

    func setOnInserted(_ callback: @escaping @Sendable () async -> Void) {
        onInserted = callback
    }

    func setOnStageTimings(_ callback: @escaping @Sendable (DictationStageTimings) -> Void) {
        onStageTimings = callback
    }

    private func reportRecoveryFailure(_ message: String) async {
        await onUserFacingError?(message)
    }

    func toggle(
        userPrompt: String,
        activePrompt: PromptConfiguration? = nil,
        trigger: DictationTriggerTimes? = nil,
        configuration: DictationConfiguration? = nil
    ) async {
        self.currentPrompt = activePrompt
        switch state {
        case .idle, .error:
            // Apply the session's own configuration before anything else, in one step. It was
            // built from the latest settings, so it supersedes any deferred one.
            if let configuration {
                deferredConfiguration = nil
                await apply(configuration)
            } else if let deferred = deferredConfiguration {
                deferredConfiguration = nil
                await apply(deferred)
            }
            sessionEpoch += 1
            recordingFinishedCleanly = false
            timingSessionCounter += 1
            var timings = DictationStageTimings(session: timingSessionCounter, engine: transcriberSettings.model)
            timings.physicalKeyDown = trigger?.keyEvent
            timings.hotkeyCallback = trigger?.callback ?? now()
            do {
                AppLog.dictation.log("Recording start")
                insertionTargetProcessIdentifier = Self.currentExternalFrontmostProcessIdentifier()

                // Mutes the output on its own queue; recording does not wait for it.
                if autoMuteEnabled {
                    SystemAudioController.shared.beginRecordingHold()
                }

                // Always start file recording as backup for all providers
                recorder.captureProfile = .standard16k

                // Update state IMMEDIATELY after starting recording for instant UI feedback
                let url = try recorder.startRecording()
                state = .recording
                timings.recorderStarted = now()
                stageTimings = timings

                let recordingStart = Date()
                currentRecordingURL = url

                // If Parakeet is active, preload models in the background to hide cold-start latency.
                // Residency is read first, in the same task, so the timing line says whether the
                // model was already loaded when this dictation began (no suspension on this path).
                if let pk = transcriber as? ParakeetTranscriptionProvider {
                    let epoch = sessionEpoch
                    let settingsAtStart = transcriberSettings
                    let requestedAt = DictationClock.now()
                    Task {
                        let resident = await pk.isResident(for: settingsAtStart)
                        await self.noteModelWarmAtStart(resident, epoch: epoch)
                        await pk.warmUp(requestedAt: requestedAt, settings: settingsAtStart)
                    }
                }
                if let qwen = transcriber as? QwenASRTranscriptionProvider {
                    Task { await qwen.warmUp() }
                }
                if let nano = transcriber as? CohereNanoTranscriptionProvider {
                    Task { await nano.warmUp() }
                }

                if let soniox = transcriber as? SonioxStreamingProvider {
                    await soniox.updateSettings(transcriberSettings)
                    await soniox.setSessionGeneralContext(sonioxSessionFacts())
                    await soniox.setInputSampleRate(16_000)
                    try await soniox.beginRealtime()
                    do {
                        try recorder.startStreamingPCM16 { data in
                            soniox.enqueuePCM16(data)
                        }
                    } catch {
                        AppLog.dictation.error("Soniox streaming audio start failed; continuing with file fallback: \(error.localizedDescription)")
                        await soniox.abort()
                    }
                }

                if let xaiStreaming = transcriber as? XAIStreamingTranscriptionProvider {
                    try await xaiStreaming.beginRealtime(settings: transcriberSettings)
                    do {
                        try recorder.startStreamingPCM16 { data in
                            xaiStreaming.enqueuePCM16(data)
                        }
                    } catch {
                        AppLog.dictation.error("xAI streaming audio start failed; continuing with file fallback: \(error.localizedDescription)")
                        await xaiStreaming.abort()
                    }
                }

                // Parakeet Unified Live: the same recorder PCM feed, decoded on device.
                var parakeetLive = false
                if let pk = transcriber as? ParakeetTranscriptionProvider,
                   await pk.beginLiveStream(settings: transcriberSettings) {
                    do {
                        try recorder.startStreamingPCM16 { pk.enqueuePCM16($0) }
                        parakeetLive = true
                    } catch {
                        AppLog.dictation.error("Parakeet live audio start failed; transcribing the file instead: \(error.localizedDescription)")
                        await pk.endLiveDictation()
                    }
                }

                // Capture the streaming instance we just started so finalization targets *this*
                // object even if the active provider is swapped mid-session (settings change, etc.).
                if transcriber is SonioxStreamingProvider
                    || transcriber is XAIStreamingTranscriptionProvider
                    || parakeetLive {
                    activeStreamingProvider = transcriber
                } else {
                    activeStreamingProvider = nil
                }

                // Pre-capture screen context early so it is ready once recording stops
                preCapturedScreenText = nil
                preCapturedScreenMethod = nil
                preCapturedSelectedText = nil
                preCapturedActiveTextField = nil
                clipboardSnapshotForSession = nil
                screenContextCaptureGeneration += 1
                let contextGeneration = screenContextCaptureGeneration

                if llmEnabled && screenContextEnabled {
                    screenContextCaptureTask?.cancel()
                    screenContextCaptureTask = Task {
                        await self.preCaptureScreenContext(generation: contextGeneration)
                    }
                }
                if clipboardContextEnabled {
                    await clipboardMonitor.refreshSnapshot()
                    clipboardSnapshotForSession = await clipboardMonitor.consumeClipboardIfRecent(referenceDate: recordingStart, window: clipboardWindowSeconds)
                }
            } catch {
                AppLog.dictation.error("Recording start failed: \(error.localizedDescription)")
                recorder.stopStreamingPCM16()
                if let soniox = transcriber as? SonioxStreamingProvider {
                    await soniox.abort()
                }
                if let xaiStreaming = transcriber as? XAIStreamingTranscriptionProvider {
                    await xaiStreaming.abort()
                }
                await (transcriber as? ParakeetTranscriptionProvider)?.endLiveDictation()
                _ = recorder.stopRecording()
                if autoMuteEnabled {
                    SystemAudioController.shared.endRecordingHold()
                }
                resetTransientSessionState()
                stageTimings = stageTimings ?? timings
                logStageTimings(outcome: "startFailed", recordingURL: nil)
                state = .error("Recording start failed: \(error.localizedDescription)")
            }
        case .recording:
            guard !stopInProgress else { return }
            markStopRequested(trigger)
            await stopAndProcess(userPrompt: userPrompt)
        default:
            break
        }
    }

    // Helper to detect effectively empty transcripts (empty or punctuation-only)
    private func looksEmptyOrPunctuation(_ s: String) -> Bool {
        // Empty/whitespace and punctuation-only ("...", "—", "…") both have no alphanumerics.
        return s.trimmingCharacters(in: .whitespacesAndNewlines).rangeOfCharacter(from: .alphanumerics) == nil
    }

    /// Finalizes the active streaming provider (or transcribes the file for non-streaming
    /// providers) and ALWAYS attempts a file-based recovery when streaming yields nothing
    /// usable. This is the single safety net that guarantees a recorded utterance is never
    /// silently dropped — covering Soniox (which can't transcribe files), websocket drops,
    /// thrown finalizers, and mid-session provider swaps.
    private func finalizeTranscript(recordingFileURL: URL?, settings: TranscriptionSettings) async throws -> String {
        let streamer = activeStreamingProvider ?? transcriber

        // Parakeet streams only when its live session started (`activeStreamingProvider`).
        let isStreamingProvider = streamer is SonioxStreamingProvider
            || streamer is XAIStreamingTranscriptionProvider
            || activeStreamingProvider is ParakeetTranscriptionProvider

        // Audio prep: make sure the recording is complete, then the silence gate. A silent clip
        // is never transcribed: no ASR, no fallback, no LLM, no insertion. The backup recording is
        // kept (it goes to history) so it can still be recovered.
        if let fileURL = recordingFileURL {
            let prepStart = now()
            await waitForCompleteRecording(fileURL)
            let analysis = DictationSilenceGate.analyze(fileURL: fileURL)
            stageTimings?.audioPrep = now() - prepStart
            if let duration = analysis?.durationSeconds, duration > 0 { stageTimings?.audioSeconds = duration }
            if let analysis, !analysis.isSilent {
                let level = analysis.loudestWindowDBFS
                AppLog.dictation.log("Silence gate: loudest window \(level, format: .fixed(precision: 1), privacy: .public) dBFS; transcribing")
            }
            if let analysis, analysis.isSilent {
                let level = analysis.loudestWindowDBFS
                let floor = analysis.noiseFloorDBFS ?? DictationSilenceGate.floorDBFS
                AppLog.dictation.log("Silence gate: loudest window \(level, format: .fixed(precision: 1), privacy: .public) dBFS, floor \(floor, format: .fixed(precision: 1), privacy: .public) dBFS, sustained \(analysis.sustainedWindows, privacy: .public) windows, digital silence \(analysis.isDigitalSilence, privacy: .public), \(analysis.durationSeconds, format: .fixed(precision: 2), privacy: .public) s; skipping transcription")
                stageTimings?.outcome = "silent"
                // Exact zeros for longer than a tap: the mic delivered no signal at all (muted in
                // hardware, a closed lid, a stuck device), which a quiet room never does.
                if analysis.isDigitalSilence, analysis.durationSeconds >= Self.digitalSilenceNoticeSeconds {
                    await reportRecoveryFailure("The microphone sent no sound. Check that it is connected and not muted, or choose another in Settings → Audio.")
                }
                if isStreamingProvider {
                    // Close the stream (normal closure) and discard whatever it had.
                    await abortStreamer(streamer)
                }
                return ""
            }
        }

        // Non-streaming providers transcribe the recorded file directly. Errors here propagate
        // to the caller's error handler exactly as before (there is nothing to recover from).
        guard isStreamingProvider else {
            guard let fileURL = recordingFileURL else {
                throw NSError(domain: "DictationController", code: -1, userInfo: [NSLocalizedDescriptionKey: "No recording file"])
            }
            AppLog.dictation.log("Transcription start (file) provider=\(String(describing: type(of: self.transcriber)), privacy: .public) model=\(settings.model, privacy: .public) file=\(fileURL.lastPathComponent, privacy: .public)")
            stageTimings?.modelWarmAtASR = await modelResidency(settings: settings)
            let asrStart = now()
            defer { stageTimings?.asr = now() - asrStart }
            do {
                return try await transcriber.transcribe(fileURL: fileURL, settings: settings)
            } catch let qwenError as QwenASRError where qwenError.shouldFallBack {
                // Qwen failed its load check or decoded garbage. Never paste that: re-transcribe
                // the same recording with Parakeet (if downloaded) or the injected Groq fallback.
                return try await recoverFromUnusableQwen(qwenError, fileURL: fileURL, settings: settings)
            }
        }

        // Streaming providers: finalize, but never let a thrown finalizer lose the utterance —
        // fall through to the file fallback instead.
        let asrStart = now()
        defer { stageTimings?.asr = now() - asrStart }
        var transcript = ""
        do {
            if let soniox = streamer as? SonioxStreamingProvider {
                transcript = try await soniox.endRealtime()
            } else if let xaiStreaming = streamer as? XAIStreamingTranscriptionProvider {
                transcript = try await xaiStreaming.endRealtime()
            } else if let pk = streamer as? ParakeetTranscriptionProvider {
                transcript = try await pk.endLiveStream()
            }
        } catch {
            AppLog.dictation.error("Streaming finalize failed: \(error.localizedDescription, privacy: .public); attempting file fallback")
            await abortStreamer(streamer)
            transcript = ""
        }

        // Safety net: streaming produced nothing usable -> transcribe the backup recording.
        if looksEmptyOrPunctuation(transcript) {
            guard let fileURL = recordingFileURL else {
                AppLog.dictation.warning("Streaming empty and no backup recording available")
                return transcript
            }
            guard let fallback = fileCapableFallback(for: streamer) else {
                AppLog.dictation.warning("Streaming empty and no file-capable fallback (set a Groq API key to recover Soniox failures)")
                return transcript
            }
            let recoverySettings = Self.fileRecoverySettings(from: settings)
            AppLog.dictation.log("Streaming empty/punctuation-only; recovering via file transcription model=\(recoverySettings.model, privacy: .public)")
            await waitForCompleteRecording(fileURL)
            let recovered: String?
            do {
                recovered = try await fallback.transcribe(fileURL: fileURL, settings: recoverySettings)
            } catch {
                // Previously `try?` swallowed this. A 404/auth failure here means the utterance is
                // lost, so it must at least reach the log and the user-facing error surface.
                AppLog.dictation.error("File fallback failed: \(error.localizedDescription, privacy: .public)")
                await reportRecoveryFailure("Transcription recovery failed: \(error.localizedDescription)")
                recovered = nil
            }
            if let recovered, !looksEmptyOrPunctuation(recovered) {
                AppLog.dictation.log("Recovered \(recovered.count) chars via file fallback")
                transcript = recovered
            } else {
                AppLog.dictation.warning("File fallback produced empty/failed result")
            }
        }

        return transcript
    }

    /// Qwen leg of the finalize safety net. Picks Parakeet when a model is downloaded, else the
    /// injected Groq `fileFallbackTranscriber`, and tells the user which engine ran. Throws the
    /// recovery error when no fallback can produce text, so garbage is never inserted.
    private func recoverFromUnusableQwen(
        _ qwenError: QwenASRError,
        fileURL: URL,
        settings: TranscriptionSettings
    ) async throws -> String {
        let choice = QwenASRFallback.choice(language: settings.language)
        AppLog.dictation.error("Qwen unusable (\(qwenError.localizedDescription, privacy: .public)); falling back to \(choice.label, privacy: .public)")
        let recovered: String
        do {
            recovered = try await QwenASRFallback.transcribe(
                fileURL: fileURL,
                choice: choice,
                settings: settings,
                groq: fileFallbackTranscriber
            )
        } catch {
            AppLog.dictation.error("Qwen fallback (\(choice.label, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
            await reportRecoveryFailure(error.localizedDescription)
            throw error
        }
        AppLog.dictation.log("Recovered \(recovered.count) chars via Qwen fallback \(choice.label, privacy: .public)")
        await reportRecoveryFailure(QwenASRFallback.userNotice(for: qwenError, choice: choice))
        return recovered
    }

    /// A file-capable transcriber used to recover an empty streaming result. Soniox cannot
    /// transcribe files, so it uses the injected fallback (Groq). xAI streaming can transcribe
    /// its own backup recording directly.
    private func fileCapableFallback(for streamer: TranscriptionProvider) -> TranscriptionProvider? {
        if streamer is SonioxStreamingProvider { return fileFallbackTranscriber }
        return streamer
    }

    /// Streaming engines advertise model ids that the file-upload APIs reject — Groq answers
    /// `soniox-streaming` with 404 `model_not_found`, which `try?` then swallows, silently
    /// dropping the whole utterance. Recovery must therefore rewrite the endpoint AND the model
    /// to the file-capable equivalent before re-transcribing the backup recording.
    static func fileRecoverySettings(from settings: TranscriptionSettings) -> TranscriptionSettings {
        switch settings.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "soniox-streaming":
            return rewritten(settings,
                             endpoint: AppConfig.groqAudioTranscriptions,
                             model: AppConfig.defaultTranscriptionModel)
        case AppConfig.defaultXAIStreamingTranscriptionModel:
            return rewritten(settings,
                             endpoint: AppConfig.xaiSpeechToText,
                             model: AppConfig.defaultXAITranscriptionModel)
        default:
            return settings // already a file-capable engine
        }
    }

    private static func rewritten(_ settings: TranscriptionSettings,
                                  endpoint: URL,
                                  model: String) -> TranscriptionSettings {
        TranscriptionSettings(
            endpoint: endpoint,
            model: model,
            timeout: settings.timeout,
            language: settings.language,
            vocabularyTerms: settings.vocabularyTerms,
            context: settings.context
        )
    }

    /// Provider + settings that can actually transcribe a saved recording. Used by both the
    /// live empty-stream safety net and history reprocessing, so the two can never disagree.
    private func fileRecovery(
        for provider: TranscriptionProvider,
        settings: TranscriptionSettings
    ) -> (provider: TranscriptionProvider, settings: TranscriptionSettings)? {
        guard let fallback = fileCapableFallback(for: provider) else { return nil }
        return (fallback, Self.fileRecoverySettings(from: settings))
    }

    /// Best-effort abort of whichever streaming provider is active (used when finalize throws).
    private func abortStreamer(_ streamer: TranscriptionProvider) async {
        if let soniox = streamer as? SonioxStreamingProvider { await soniox.abort() }
        else if let xaiStreaming = streamer as? XAIStreamingTranscriptionProvider { await xaiStreaming.abort() }
        else if let pk = streamer as? ParakeetTranscriptionProvider { await pk.abortLiveStream() }
    }

    private func stopAndProcess(
        userPrompt: String,
        onCaptureStopped: (@Sendable () async -> Void)? = nil
    ) async {
        guard state == .recording, !stopInProgress else { return }
        stopInProgress = true
        defer { stopInProgress = false }
        // Keep recording through the release tail; a cancel during it ends the session here.
        guard await recordReleaseTail() else { return }
        let captureStopStart = now()
        // Past the tail a cancel can no longer discard this recording.
        state = .transcribing
        AppLog.dictation.log("Stop requested provider=\(String(describing: type(of: self.transcriber)), privacy: .public) model=\(self.transcriberSettings.model, privacy: .public)")
        // Stop live streaming if active
        AppLog.dictation.log("Stopping streaming recorder")
        recorder.stopStreamingPCM16()
        // Do NOT abort streaming providers here; we want them to finalize
        // and provide a fast, low-latency final transcript.

        AppLog.dictation.log("Stopping file recorder")
        let capture = await recorder.stopRecordingAndWaitForFinish() // Always have file as backup
        let recordingFileURL = capture.url
        recordingFinishedCleanly = capture.finishedSuccessfully
        await noteCaptureStopped(since: captureStopStart, then: onCaptureStopped)
        if let recordingFileURL {
            AppLog.dictation.log("File recorder finalized file=\(recordingFileURL.lastPathComponent, privacy: .public)")
        } else {
            AppLog.dictation.warning("File recorder returned nil URL")
        }
        
        if autoMuteEnabled {
            SystemAudioController.shared.endRecordingHold()
        }

        let pipeId = OSSignpostID(log: spLog)
        os_signpost(.begin, log: spLog, name: "HW.pipeline.total", signpostID: pipeId)
        defer {
            logStageTimings(outcome: nil, recordingURL: recordingFileURL)
            resetTransientSessionState()
            os_signpost(.end, log: spLog, name: "HW.pipeline.total", signpostID: pipeId)
        }

        let captureModeForSession: ScreenContextCaptureMode = {
            if preCapturedScreenText != nil { return .text }
            return screenContextCaptureMode
        }()
        var activeTextFieldForHistory: String? = nil

        do {
            let overallStart = Date()
            state = .transcribing
            let t0 = Date()
            var transcript: String = ""
            let hotkeySettings = TranscriptionSettings(
                endpoint: transcriberSettings.endpoint,
                model: transcriberSettings.model,
                timeout: transcriberSettings.timeout,
                language: transcriberSettings.language,
                vocabularyTerms: transcriberSettings.vocabularyTerms,
                context: "hotkey"
            )

            os_signpost(.begin, log: spLog, name: "HW.file.transcribe", signpostID: pipeId)
            transcript = try await finalizeTranscript(recordingFileURL: recordingFileURL, settings: hotkeySettings)
            await (activeStreamingProvider as? ParakeetTranscriptionProvider)?.endLiveDictation()
            let transcribeDT = Date().timeIntervalSince(t0)
            AppLog.dictation.log("Transcription done in \(transcribeDT, format: .fixed(precision: 3))s")
            os_signpost(.end, log: spLog, name: "HW.file.transcribe", signpostID: pipeId)
            let vocabularyStart = now()
            transcript = applyVocabularyCorrections(to: transcript)
            let contextStart = now()
            stageTimings?.vocabulary = contextStart - vocabularyStart

            let selected = resolveSelectedTextForSession()
            let activeTextField = resolveActiveTextFieldForSession()
            activeTextFieldForHistory = activeTextField
            stageTimings?.contextGather = now() - contextStart

            // Skip LLM and insertion if transcript is still empty after all fallbacks
            if looksEmptyOrPunctuation(transcript) {
                AppLog.dictation.warning("Transcript empty or punctuation-only; skipping LLM and insertion")
                if stageTimings?.outcome != "silent" { stageTimings?.outcome = "empty" }
                state = .idle
                // Record history entry with empty transcript
                var appNameHist: String? = nil
                var bundleIDHist: String? = nil
                let pair = screenContext.frontmostAppNameAndBundle()
                appNameHist = pair.0
                bundleIDHist = screenContextEnabled ? pair.1 : nil
                await history?.append(
                    fileURL: recordingFileURL ?? currentRecordingURL,
                    appName: appNameHist,
                    bundleID: bundleIDHist,
                    transcript: transcript,
                    output: "",
                    screenContext: nil,
                    screenContextMethod: nil,
                    screenImage: nil,
                    selectedText: selected,
                    activeTextField: activeTextFieldForHistory,
                    llmSystemMessage: nil,
                    llmUserMessage: nil,
                    transcriptionModel: transcriberSettings.model,
                    llmModel: nil,
                    transcriptionSeconds: transcribeDT,
                    llmSeconds: nil,
                    totalSeconds: Date().timeIntervalSince(overallStart),
                    promptID: currentPrompt?.id
                )
                return
            }

            if llmEnabled && screenContextEnabled {
                let waitStart = now()
                let screenState = await waitForScreenContextAfterTranscription()
                stageTimings?.screenContextWait = now() - waitStart
                stageTimings?.screenContextState = screenState
                stageTimings?.screenContextTier = preCapturedScreenMethod
            } else {
                stageTimings?.screenContextState = .disabled
            }

            var output = transcript
            var llmDT: TimeInterval = 0
            
            var screenContentsForPrompt: String? = nil
            var screenMethod: String? = nil
            var userMsgForHistory: String? = nil
            let systemForHistory = llmEnabled ? llmSettings.systemPrompt : nil
            if llmEnabled {
                state = .processing
                let promptStart = now()
                var appNameForPrompt: String? = nil
                let (name, _) = screenContext.frontmostAppNameAndBundle()
                appNameForPrompt = name
                if screenContextEnabled {
                    if let text = preCapturedScreenText?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines), !text.isEmpty {
                        screenContentsForPrompt = text
                        screenMethod = preCapturedScreenMethod
                    }
                }
                let userMsg = PromptBuilder.buildUserMessage(
                    transcription: transcript,
                    selectedText: selected,
                    activeTextField: activeTextField,
                    appName: appNameForPrompt,
                    screenContents: nil,
                    screenContextTerms: screenContentsForPrompt,
                    customVocabulary: AppConfig.defaults.string(forKey: "vocab.custom"),
                    clipboardText: clipboardSnapshotForSession
                )
                AppLog.dictation.log("Prompt context lengths: transcript=\(transcript.count) selected=\(selected?.count ?? 0) activeField=\(activeTextField?.count ?? 0) screen=\(screenContentsForPrompt?.count ?? 0) clipboard=\(self.clipboardSnapshotForSession?.count ?? 0)")
                // Capture full user message for history
                userMsgForHistory = userMsg
                AppLog.dictation.log("LLM processing start")
                os_signpost(.begin, log: spLog, name: "HW.llm.process", signpostID: pipeId)
                // Monotonic, so a wall-clock adjustment mid-request cannot skew the duration.
                let llmStart = now()
                let gatheredBeforePrompt = stageTimings?.contextGather ?? 0
                stageTimings?.contextGather = gatheredBeforePrompt + (llmStart - promptStart)
                do {
                    // Handle conversation mode if enabled for this prompt
                    if let prompt = currentPrompt, prompt.conversationModeEnabled {
                        // Check if provider changed and clear history if so
                        _ = await conversationHistoryStore.checkProviderChange(for: prompt.id, currentProvider: llmSettings.model, currentEndpoint: llmSettings.endpoint)

                        // Build context with prior messages
                        let contextMessages = await conversationHistoryStore.getContextMessages(for: prompt.id, count: prompt.conversationContextMessages)

                        // Build full message list with conversation context
                        var fullPrompt = userMsg
                        if !contextMessages.isEmpty {
                            let contextStr = contextMessages.map { msg in
                                let roleLabel = msg.role.uppercased()
                                return "\(roleLabel): \(msg.content)"
                            }.joined(separator: "\n\n")
                            fullPrompt = contextStr + "\n\nUSER: " + userMsg
                        }

                        // Send to LLM with full context
                        output = try await llm.process(text: fullPrompt, userPrompt: userPrompt, settings: llmSettings, imageAttachment: nil)

                        // Store both user and assistant messages
                        await conversationHistoryStore.addMessages(to: prompt.id, messages: [
                            PromptConversationMessage(role: "user", content: transcript),
                            PromptConversationMessage(role: "assistant", content: output)
                        ])

                        // Update provider info
                        await conversationHistoryStore.updateProvider(for: prompt.id, provider: llmSettings.model, endpoint: llmSettings.endpoint)

                        AppLog.dictation.log("Conversation mode: stored \(contextMessages.count) context messages")
                    } else {
                        // Standard non-conversation mode
                        output = try await llm.process(
                            text: userMsg, userPrompt: userPrompt, settings: llmSettings, imageAttachment: nil,
                            isDictationCleanup: Self.isDictationCleanup(currentPrompt)
                        )
                    }

                    llmDT = now() - llmStart
                    stageTimings?.llm = llmDT
                    AppLog.dictation.log("LLM processing done in \(llmDT, format: .fixed(precision: 3))s")
                    os_signpost(.end, log: spLog, name: "HW.llm.process", signpostID: pipeId)
                } catch {
                    let ns = error as NSError
                    llmDT = now() - llmStart
                    stageTimings?.llm = llmDT
                    AppLog.dictation.error("LLM error after \(llmDT, format: .fixed(precision: 3))s: \(ns.localizedDescription) domain=\(ns.domain) code=\(ns.code)")
                    // Fallback to raw transcript on LLM failure
                    output = transcript
                }
            }

            // Spoken command sentences without cleanup, before the user's spelling rules.
            var formattedLocally = false
            if !llmEnabled,
               formattingDefaults.bool(forKey: DeterministicDictationFormatter.enabledKey),
               let formatted = DeterministicDictationFormatter.format(output) {
                output = formatted
                formattedLocally = true
            }
            // Apply deterministic text replacements on final output
            let rules = AppConfig.defaults.string(forKey: "vocab.spelling") ?? ""
            if !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output = TextReplacement.apply(to: output, withRules: rules)
            }
            if formattedLocally {
                // Keeps a spoken line break at either end.
                output = DeterministicDictationFormatter.finishForInsertion(output)
            } else {
                // Ensure a single trailing space to facilitate continued dictation
                output = output.trimmingCharacters(in: .whitespacesAndNewlines) + " "
            }

            state = .inserting
            os_signpost(.begin, log: spLog, name: "HW.insert.total", signpostID: pipeId)
            let pasteStart = now()
            var pasteMethod = DictationPasteMethod.none
            // Empty only when "scratch that" removed everything.
            if !output.isEmpty {
                pasteMethod = inserter.insert(
                    output, targetProcessIdentifier: insertionTargetProcessIdentifier
                )
            }
            let pasteEnd = now()
            stageTimings?.paste = pasteEnd - pasteStart
            stageTimings?.pasteMethod = pasteMethod
            // A blocked, untrusted or skipped insertion is not a paste: it gets its own outcome
            // and no paste-issued time, so it never counts as a stop-to-paste measurement.
            stageTimings?.outcome = pasteMethod.outcome
            if pasteMethod.issuedPaste { stageTimings?.pasteIssued = pasteEnd }
            os_signpost(.end, log: spLog, name: "HW.insert.total", signpostID: pipeId)
            // Not awaited: Idle reaches the bar only via a later status poll, so this lands first.
            if let onInserted, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { @MainActor in await onInserted() }
            }

            state = .idle

            // Record history entry
            var appNameHist: String? = nil
            var bundleIDHist: String? = nil
            let pair = screenContext.frontmostAppNameAndBundle()
            appNameHist = pair.0
            bundleIDHist = screenContextEnabled ? pair.1 : nil
            let totalDT = Date().timeIntervalSince(overallStart)
            let imageForHistory: ScreenCaptureSnapshot? = nil
            await history?.append(
                fileURL: recordingFileURL ?? currentRecordingURL,
                appName: appNameHist,
                bundleID: bundleIDHist,
                transcript: transcript,
                output: output,
                screenContext: screenContentsForPrompt,
                screenContextMethod: screenMethod,
                screenImage: imageForHistory,
                selectedText: selected,
                activeTextField: activeTextFieldForHistory,
                llmSystemMessage: systemForHistory,
                llmUserMessage: userMsgForHistory,
                transcriptionModel: transcriberSettings.model,
                llmModel: llmEnabled ? llmSettings.model : nil,
                transcriptionSeconds: transcribeDT,
                llmSeconds: llmEnabled ? llmDT : nil,
                totalSeconds: totalDT,
                promptID: currentPrompt?.id
            )
        } catch {
            let ns = error as NSError
            let diagnostic = (error as? ProviderError)?.diagnosticDescription ?? "\(ns.domain) code=\(ns.code) \(ns.localizedDescription)"
            AppLog.dictation.error("Pipeline error: \(diagnostic, privacy: .public) userInfo=\(String(describing: ns.userInfo), privacy: .public)")
            stageTimings?.outcome = "error"
            // Persist audio so the user can reprocess later even on failure
            var appNameHist: String? = nil
            var bundleIDHist: String? = nil
            let pair = screenContext.frontmostAppNameAndBundle()
            appNameHist = pair.0
            bundleIDHist = screenContextEnabled ? pair.1 : nil
            let imageForHistory: ScreenCaptureSnapshot? = nil
            let textForHistory = (captureModeForSession == .text) ? preCapturedScreenText : nil
            // Capture selected text dynamically for error case (preCapturedSelectedText may not be set)
            let selectedTextForHistory = resolveSelectedTextForSession()
            await history?.append(
                fileURL: recordingFileURL,
                appName: appNameHist,
                bundleID: bundleIDHist,
                transcript: "",
                output: "",
                screenContext: textForHistory,
                screenContextMethod: (captureModeForSession == .text) ? preCapturedScreenMethod : imageForHistory?.method.rawValue,
                screenImage: imageForHistory,
                selectedText: selectedTextForHistory,
                activeTextField: activeTextFieldForHistory ?? resolveActiveTextFieldForSession(),
                llmSystemMessage: llmEnabled ? llmSettings.systemPrompt : nil,
                llmUserMessage: nil,
                transcriptionModel: transcriberSettings.model,
                llmModel: llmEnabled ? llmSettings.model : nil,
                transcriptionSeconds: nil,
                llmSeconds: nil,
                totalSeconds: nil,
                promptID: currentPrompt?.id
            )
            state = .error(error.localizedDescription)
        }
    }

    func currentState() -> State { state }

    func updateLLMEnabled(_ enabled: Bool) { self.llmEnabled = enabled }
    func updateScreenContextEnabled(_ enabled: Bool) { self.screenContextEnabled = enabled }
    func updateScreenContextCaptureMode(_ mode: ScreenContextCaptureMode) { self.screenContextCaptureMode = mode }
    func updateClipboardContextEnabled(_ enabled: Bool) {
        clipboardContextEnabled = enabled
        Task { await clipboardMonitor.setMonitoringEnabled(enabled) }
        if !enabled {
            clipboardSnapshotForSession = nil
            Task { await clipboardMonitor.clear() }
        }
    }

    func setUseAXInsertion(_ enabled: Bool) { inserter.useAXInsertion = enabled }

    private func applyVocabularyCorrections(to transcript: String) -> String {
        let vocabulary = AppConfig.defaults.string(forKey: "vocab.custom") ?? ""
        let corrected = VocabularyTextCorrector.apply(to: transcript, vocabulary: vocabulary)
        if corrected != transcript {
            AppLog.dictation.log("Applied deterministic vocabulary corrections")
        }
        return corrected
    }

    private func resetTransientSessionState() {
        recordingFinishedCleanly = false
        screenContextCaptureTask?.cancel()
        screenContextCaptureTask = nil
        activeStreamingProvider = nil
        currentRecordingURL = nil
        insertionTargetProcessIdentifier = nil
        preCapturedScreenText = nil
        preCapturedScreenMethod = nil
        preCapturedSelectedText = nil
        preCapturedActiveTextField = nil
        clipboardSnapshotForSession = nil
        screenContextCaptureGeneration += 1
        recorder.captureProfile = .standard16k
    }

    private func waitForScreenContextAfterTranscription() async -> DictationScreenContextState {
        if preCapturedScreenText != nil {
            AppLog.dictation.log("Screen context ready before transcription completed")
            return .ready
        }
        guard screenContextCaptureTask != nil else {
            AppLog.dictation.log("Screen context capture completed without terms")
            return .noTerms
        }

        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(screenContextStopWaitSeconds)
        while screenContextCaptureTask != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        if preCapturedScreenText != nil {
            AppLog.dictation.log(
                "Screen context became ready after transcription waitMs=\(elapsedMilliseconds, privacy: .public)"
            )
            return .readyAfterWait
        } else if screenContextCaptureTask == nil {
            AppLog.dictation.log(
                "Screen context capture completed without terms waitMs=\(elapsedMilliseconds, privacy: .public)"
            )
            return .noTermsAfterWait
        } else {
            AppLog.dictation.warning(
                "Screen context capture timed out waitMs=\(elapsedMilliseconds, privacy: .public)"
            )
            screenContextCaptureTask?.cancel()
            screenContextCaptureTask = nil
            screenContextCaptureGeneration += 1
            return .timeout
        }
    }

    // MARK: - Session configuration, release tail, recording completion

    /// Whether a dictation is between its start and its end (recording through inserting).
    private var isSessionActive: Bool {
        switch state {
        case .idle, .error: return false
        case .recording, .transcribing, .processing, .inserting: return true
        }
    }

    /// Applies a whole configuration in one actor step. During a session it is kept for the next
    /// one instead, so a settings change (engine, model, prompt) never switches the provider or
    /// model a recording in progress finishes with.
    func apply(_ configuration: DictationConfiguration) async {
        if isSessionActive {
            deferredConfiguration = configuration
            return
        }
        applyNow(configuration)
        await updateSelectedTextEnabled(configuration.selectedTextEnabled)
        await updateActiveTextFieldEnabled(configuration.activeTextFieldEnabled)
    }

    private func applyDeferredConfigurationIfIdle() async {
        guard !isSessionActive, let deferred = deferredConfiguration else { return }
        deferredConfiguration = nil
        await apply(deferred)
    }

    private func applyNow(_ configuration: DictationConfiguration) {
        if let provider = configuration.transcriber { transcriber = provider }
        transcriberSettings = configuration.transcriberSettings
        llm = configuration.llm
        llmSettings = configuration.llmSettings
        llmEnabled = configuration.llmEnabled
        screenContextEnabled = configuration.screenContextEnabled
        screenContextCaptureMode = configuration.screenContextCaptureMode
        updateClipboardContextEnabled(configuration.clipboardContextEnabled)
        screenImageEnabled = configuration.screenImageEnabled
        autoMuteEnabled = configuration.autoMuteEnabled
    }

    /// Waits out the release tail while still recording. False when the session was cancelled
    /// (or replaced) during the tail, in which case the caller must do nothing more.
    /// With the default tail and a recorder that reports frame levels, the tail can extend
    /// (`DictationReleaseTail`: 200 ms, up to 600 ms while speech continues); otherwise it is fixed.
    private func recordReleaseTail() async -> Bool {
        let epoch = sessionEpoch
        releaseTailStartedAt = now()
        // A cancel ends the session during the tail and records the tail itself. By the time
        // this resumes, a newer session may own the timings, so a stale tail writes nothing.
        defer { if epoch == sessionEpoch { noteReleaseTailEnded() } }
        if releaseTail > 0 {
            let nanoseconds = UInt64(releaseTail * 1_000_000_000)
            let frames = releaseTail == Self.defaultReleaseTail ? recorder.releaseTailFrames : nil
            // Measured from now, like the fixed tail, so it is never shorter than before even
            // when a chord guard delayed the stop past the physical key-up.
            let releasedAt = DictationClock.now()
            let tail = Task {
                guard let frames else { return try await Task.sleep(nanoseconds: nanoseconds) }
                while DictationReleaseTail.decide(
                    frames: frames.snapshot(), releasedAt: releasedAt, now: DictationClock.now()
                ) == .keepRecording {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            releaseTailTask = tail
            let completed = (try? await tail.value) != nil
            if releaseTailTask == tail { releaseTailTask = nil }
            guard completed else { return false }
        }
        return epoch == sessionEpoch && state == .recording
    }

    /// The recorder's finish delegate already reported a complete file; only the safety-timeout
    /// path (or an error) still polls for the file size to settle.
    private func waitForCompleteRecording(_ url: URL) async {
        if recordingFinishedCleanly { return }
        AppLog.dictation.log("Waiting for stable file file=\(url.lastPathComponent, privacy: .public)")
        await Self.waitUntilFileIsStable(url)
    }

    // MARK: - Stage timings

    /// Records when the stop was asked for: the key release (or toggle press) event time.
    private func markStopRequested(_ trigger: DictationTriggerTimes?) {
        guard stageTimings != nil, stageTimings?.keyUp == nil else { return }
        let entered = now()
        stageTimings?.keyUp = trigger?.keyEvent ?? trigger?.callback ?? entered
        stageTimings?.stopEntered = entered
    }

    /// Records the length of the release tail in progress, once, for the session it belongs to.
    private func noteReleaseTailEnded() {
        guard let startedAt = releaseTailStartedAt else { return }
        releaseTailStartedAt = nil
        stageTimings?.releaseTail = now() - startedAt
    }

    /// Marks the capture as stopped, then runs the caller's capture-stopped callback and times it.
    private func noteCaptureStopped(
        since captureStopStart: TimeInterval,
        then onCaptureStopped: (@Sendable () async -> Void)?
    ) async {
        let stoppedAt = now()
        stageTimings?.captureStop = stoppedAt - captureStopStart
        stageTimings?.captureStopped = stoppedAt
        await onCaptureStopped?()
        stageTimings?.onCaptureStopped = now() - stoppedAt
    }

    private func noteModelWarmAtStart(_ resident: Bool, epoch: Int) {
        guard epoch == sessionEpoch else { return }
        stageTimings?.modelWarmAtStart = resident
    }

    /// Whether the model the next transcription would use is already loaded (local engines only).
    private func modelResidency(settings: TranscriptionSettings) async -> Bool? {
        if let parakeet = transcriber as? ParakeetTranscriptionProvider {
            return await parakeet.isResident(for: settings)
        }
        return nil
    }

    /// Emits the `[Timing]` line for the dictation in progress, once.
    private func logStageTimings(outcome: String?, recordingURL: URL?) {
        guard var timings = stageTimings else { return }
        stageTimings = nil
        if let outcome { timings.outcome = outcome }
        if timings.audioSeconds == nil, let recordingURL {
            timings.audioSeconds = Self.audioDuration(of: recordingURL)
        }
        let line = timings.logLine()
        AppLog.dictation.log("\(line, privacy: .public)")
        onStageTimings?(timings)
    }

    private static func audioDuration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else {
            return nil
        }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    // Explicit controls for UI actions
    /// Stops after the release tail and processes. `onCaptureStopped` runs once the recorder has
    /// stopped (before transcription), not at all if the session is cancelled during the tail.
    func finish(
        userPrompt: String,
        activePrompt: PromptConfiguration? = nil,
        trigger: DictationTriggerTimes? = nil,
        onCaptureStopped: (@Sendable () async -> Void)? = nil
    ) async {
        guard state == .recording, !stopInProgress else { return }
        self.currentPrompt = activePrompt
        markStopRequested(trigger)
        await stopAndProcess(userPrompt: userPrompt, onCaptureStopped: onCaptureStopped)
    }

    func finishTranscriptionOnly(
        activePrompt: PromptConfiguration? = nil,
        trigger: DictationTriggerTimes? = nil,
        onCaptureStopped: (@Sendable () async -> Void)? = nil
    ) async throws -> TranscriptionOnlyResult? {
        guard state == .recording, !stopInProgress else { return nil }
        self.currentPrompt = activePrompt
        markStopRequested(trigger)
        stopInProgress = true
        defer { stopInProgress = false }
        guard await recordReleaseTail() else { return nil }
        let captureStopStart = now()
        state = .transcribing

        AppLog.dictation.log("Stop requested for transcription-only flow provider=\(String(describing: type(of: self.transcriber)), privacy: .public) model=\(self.transcriberSettings.model, privacy: .public)")
        recorder.stopStreamingPCM16()

        let capture = await recorder.stopRecordingAndWaitForFinish()
        let recordingFileURL = capture.url
        recordingFinishedCleanly = capture.finishedSuccessfully
        await noteCaptureStopped(since: captureStopStart, then: onCaptureStopped)
        if autoMuteEnabled {
            SystemAudioController.shared.endRecordingHold()
        }

        let pipeId = OSSignpostID(log: spLog)
        os_signpost(.begin, log: spLog, name: "HW.pipeline.transcriptionOnly", signpostID: pipeId)
        defer {
            logStageTimings(outcome: nil, recordingURL: recordingFileURL)
            resetTransientSessionState()
            os_signpost(.end, log: spLog, name: "HW.pipeline.transcriptionOnly", signpostID: pipeId)
        }

        let overallStart = Date()
        let activeTextFieldForHistory: String?
        do {
            state = .transcribing
            let t0 = Date()
            var transcript = ""
            let hotkeySettings = TranscriptionSettings(
                endpoint: transcriberSettings.endpoint,
                model: transcriberSettings.model,
                timeout: transcriberSettings.timeout,
                language: transcriberSettings.language,
                vocabularyTerms: transcriberSettings.vocabularyTerms,
                context: "hermes"
            )

            os_signpost(.begin, log: spLog, name: "HW.file.transcribe", signpostID: pipeId)
            transcript = try await finalizeTranscript(recordingFileURL: recordingFileURL, settings: hotkeySettings)
            await (activeStreamingProvider as? ParakeetTranscriptionProvider)?.endLiveDictation()
            let transcribeDT = Date().timeIntervalSince(t0)
            os_signpost(.end, log: spLog, name: "HW.file.transcribe", signpostID: pipeId)
            let vocabularyStart = now()
            transcript = applyVocabularyCorrections(to: transcript)
            let contextStart = now()
            stageTimings?.vocabulary = contextStart - vocabularyStart
            stageTimings?.outcome = "transcriptOnly"

            let selected = resolveSelectedTextForSession()
            let activeTextField = resolveActiveTextFieldForSession()
            activeTextFieldForHistory = activeTextField
            stageTimings?.contextGather = now() - contextStart

            let pair = screenContext.frontmostAppNameAndBundle()
            state = .idle
            return TranscriptionOnlyResult(
                fileURL: recordingFileURL ?? currentRecordingURL,
                appName: pair.0,
                bundleID: screenContextEnabled ? pair.1 : nil,
                transcript: transcript,
                screenContext: preCapturedScreenText,
                screenContextMethod: preCapturedScreenMethod,
                selectedText: selected,
                activeTextField: activeTextFieldForHistory,
                transcriptionModel: transcriberSettings.model,
                transcriptionSeconds: transcribeDT,
                totalSeconds: Date().timeIntervalSince(overallStart)
            )
        } catch {
            let ns = error as NSError
            AppLog.dictation.error("Transcription-only pipeline error: \(ns.localizedDescription, privacy: .public)")
            stageTimings?.outcome = "error"
            state = .error(error.localizedDescription)
            throw error
        }
    }

    func cancel() async {
        // Cancel only applies to active recording; do not emit any output or history
        guard state == .recording else { return }
        // Ends a release tail in progress too: its stop resumes into a newer epoch and returns.
        // The tail is timed here, before the line below is logged, because that stop no longer
        // owns this session's timings when it resumes.
        noteReleaseTailEnded()
        sessionEpoch += 1
        releaseTailTask?.cancel()
        releaseTailTask = nil
        // Stop live mic streaming if active
        recorder.stopStreamingPCM16()
        // Abort the active streaming provider session immediately (best-effort)
        await abortStreamer(activeStreamingProvider ?? transcriber)
        await (activeStreamingProvider as? ParakeetTranscriptionProvider)?.endLiveDictation()
        activeStreamingProvider = nil
        // Stop file recording and delete any created file
        _ = recorder.stopRecording()
        
        if autoMuteEnabled {
            SystemAudioController.shared.endRecordingHold()
        }
        
        if let url = currentRecordingURL { try? FileManager.default.removeItem(at: url) }
        currentRecordingURL = nil
        logStageTimings(outcome: "cancelled", recordingURL: nil)
        // Reset any pre-captured context
        preCapturedScreenText = nil
        preCapturedScreenMethod = nil
        preCapturedActiveTextField = nil
        clipboardSnapshotForSession = nil
        screenContextCaptureGeneration += 1
        Task { await clipboardMonitor.clear() }
        // Return to idle; no processing/transcription/insertion/history occurs
        state = .idle
    }

    // Insert arbitrary text now (used by paste-last shortcut)
    func insert(_ text: String) {
        state = .inserting
        var output = text
        // Apply deterministic text replacements
        let rules = AppConfig.defaults.string(forKey: "vocab.spelling") ?? ""
        if !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            output = TextReplacement.apply(to: output, withRules: rules)
        }
        // Only add a single trailing space; no other formatting
        output = output.trimmingCharacters(in: .whitespacesAndNewlines) + " "
        inserter.insert(output, targetProcessIdentifier: nil)
        state = .idle
    }

    private static func currentExternalFrontmostProcessIdentifier() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if let ownBundleID = Bundle.main.bundleIdentifier, app.bundleIdentifier == ownBundleID {
            return nil
        }
        return app.processIdentifier
    }

    /// The built-in dictation prompt: its cleanup drops a model's leaked `<think>` blocks.
    static func isDictationCleanup(_ prompt: PromptConfiguration?) -> Bool {
        prompt?.id == SimplePromptKind.dictation.promptID
    }

    func reprocess(entry: HistoryEntry, userPrompt: String) async {
        guard !isSessionActive, let history else { return }
        let audioURL = await history.audioURL(for: entry)
        let useSavedTranscript = Self.shouldReprocessSavedTranscriptOnly(
            entry: entry,
            currentTranscriptionModel: transcriberSettings.model,
            hasAudio: audioURL != nil
        )
        guard useSavedTranscript || audioURL != nil else { return }

        do {
            let overallStart = Date()
            let transcript: String
            let transcribeDT: TimeInterval?

            if useSavedTranscript {
                transcript = entry.transcript
                transcribeDT = nil
            } else {
                guard let url = audioURL else { return }
                state = .transcribing
                let t0 = Date()
                let baseSettings = TranscriptionSettings(
                    endpoint: transcriberSettings.endpoint,
                    model: transcriberSettings.model,
                    timeout: transcriberSettings.timeout,
                    language: transcriberSettings.language,
                    vocabularyTerms: transcriberSettings.vocabularyTerms,
                    context: "reprocess"
                )
                // A streaming engine cannot transcribe a saved file (Soniox throws
                // notImplemented; both reject their streaming model id on the file API), so
                // route through the same recovery mapping the live safety net uses.
                guard let recovery = fileRecovery(for: transcriber, settings: baseSettings) else {
                    AppLog.dictation.warning("Reprocess has no file-capable transcriber for the current engine")
                    await reportRecoveryFailure("Cannot re-transcribe: set a Groq API key to recover streaming recordings.")
                    state = .idle
                    return
                }
                transcript = applyVocabularyCorrections(
                    to: try await recovery.provider.transcribe(fileURL: url, settings: recovery.settings)
                )
                transcribeDT = Date().timeIntervalSince(t0)
            }

            var output = transcript
            var llmDT: TimeInterval = 0
            var userMsgForHistory: String? = nil
            let systemForHistory = llmEnabled ? llmSettings.systemPrompt : nil

            // Use original context from history entry instead of fetching new context
            let selected = entry.selectedText
            let screenInstruction = entry.screenContext
            let appNameForPrompt = entry.appName
            let screenContextWasTermList = [
                ScreenContextPreprocessingMethod.appleIntelligence.rawValue,
                ScreenContextPreprocessingMethod.localKeywords.rawValue
            ].contains(entry.screenContextMethod ?? "")
            var screenAttachment: LLMImageAttachment? = nil
            if let imageURL = await history.imageURL(for: entry),
               let data = try? Data(contentsOf: imageURL) {
                let inferredMime = entry.screenImageMimeType
                    ?? HistoryStore.mimeType(forExtension: imageURL.pathExtension)
                screenAttachment = LLMImageAttachment(
                    data: data,
                    mimeType: inferredMime,
                    detail: .high,
                    filename: imageURL.lastPathComponent
                )
            }

            if llmEnabled {
                state = .processing
                let userMsg = PromptBuilder.buildUserMessage(
                    transcription: transcript,
                    selectedText: selected,
                    activeTextField: entry.activeTextField,
                    appName: appNameForPrompt,
                    screenContents: screenContextWasTermList ? nil : screenInstruction,
                    screenContextTerms: screenContextWasTermList ? screenInstruction : nil,
                    customVocabulary: AppConfig.defaults.string(forKey: "vocab.custom")
                )
                // Capture full user message for history
                userMsgForHistory = userMsg
                let llmStart = now()
                output = try await llm.process(
                    text: userMsg,
                    userPrompt: userPrompt,
                    settings: llmSettings,
                    imageAttachment: screenAttachment
                )
                llmDT = now() - llmStart
            }
            state = .idle
            // Apply deterministic text replacements on final output
            let rules = AppConfig.defaults.string(forKey: "vocab.spelling") ?? ""
            if !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output = TextReplacement.apply(to: output, withRules: rules)
            }
            // Ensure a single trailing space to facilitate continued dictation
            output = output.trimmingCharacters(in: .whitespacesAndNewlines) + " "
            var updated = entry
            updated.date = Date()
            updated.transcript = transcript
            updated.output = output
            // Keep original context (screenContext, selectedText, screenContextMethod, appName, bundleID)
            // Only update the processing results and metadata
            updated.llmSystemMessage = systemForHistory
            updated.llmUserMessage = userMsgForHistory
            updated.transcriptionModel = useSavedTranscript
                ? (entry.transcriptionModel ?? transcriberSettings.model)
                : transcriberSettings.model
            updated.llmModel = llmEnabled ? llmSettings.model : nil
            updated.transcriptionSeconds = useSavedTranscript ? entry.transcriptionSeconds : transcribeDT
            updated.llmSeconds = llmEnabled ? llmDT : nil
            updated.totalSeconds = Date().timeIntervalSince(overallStart)
            await history.replace(id: entry.id, with: updated)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    static func shouldReprocessSavedTranscriptOnly(entry: HistoryEntry,
                                                   currentTranscriptionModel: String,
                                                   hasAudio: Bool) -> Bool {
        // An empty transcript has nothing for the LLM to reprocess, so when the audio is still
        // on disk always re-transcribe instead. Without this, a streaming entry that landed
        // empty re-runs the LLM on "" forever and can never be recovered.
        if hasAudio, entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        if isRealtimeOnlyTranscriptionModel(entry.transcriptionModel) {
            return true
        }
        if !hasAudio && !entry.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return isRealtimeOnlyTranscriptionModel(currentTranscriptionModel)
    }

    private static func isRealtimeOnlyTranscriptionModel(_ model: String?) -> Bool {
        let normalized = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return normalized == "soniox-streaming"
            || normalized == AppConfig.defaultXAIStreamingTranscriptionModel.lowercased()
    }
}

// MARK: - Pre-capture helpers
extension DictationController {
    private func resolveSelectedTextForSession() -> String? {
        guard selectedTextEnabled else { return nil }

        if let cached = preCapturedSelectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !cached.isEmpty {
            if cached != preCapturedSelectedText {
                preCapturedSelectedText = cached
            }
            return cached
        }

        if let live = screenContext.selectedText()?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
            preCapturedSelectedText = live
            return live
        }

        return nil
    }

    private func resolveActiveTextFieldForSession() -> String? {
        guard activeTextFieldEnabled else { return nil }
        if let selected = preCapturedSelectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            AppLog.dictation.log("Active text field: skipped because selected text present (\(selected.count) chars)")
            return nil
        }
        if let cached = preCapturedActiveTextField {
            AppLog.dictation.log("Active text field: using pre-captured (\(cached.count) chars)")
            return cached
        }
        if let live = screenContext.activeTextField() {
            preCapturedActiveTextField = live
            AppLog.dictation.log("Active text field: captured live (\(live.count) chars)")
            return live
        }
        let pair = screenContext.frontmostAppNameAndBundle()
        let trusted = AXIsProcessTrusted()
        AppLog.dictation.log("Active text field: unavailable (nil) app=\(pair.1 ?? pair.0 ?? "unknown") axTrusted=\(trusted)")
        return nil
    }

    private func preCaptureScreenContext(generation: Int) async {
        defer {
            if generation == screenContextCaptureGeneration {
                screenContextCaptureTask = nil
            }
        }
        if !screenContextEnabled { return }
        guard generation == screenContextCaptureGeneration else { return }

        if selectedTextEnabled {
            _ = resolveSelectedTextForSession()
        }

        let hasSelectedText = preCapturedSelectedText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false

        // Always capture screen text for OCR context
        self.preCapturedScreenText = nil
        self.preCapturedScreenMethod = nil
        self.preCapturedActiveTextField = nil

        // Capture active text field unless there is already selected text.
        if !hasSelectedText,
           activeTextFieldEnabled,
           let focused = screenContext.activeTextField(),
           !focused.isEmpty {
            self.preCapturedActiveTextField = focused
        }

        if let result = await screenContext.captureFullScreenContextTerms(preferAccurate: true),
           !result.contextText.isEmpty {
            guard generation == screenContextCaptureGeneration else { return }
            self.preCapturedScreenText = result.contextText
            self.preCapturedScreenMethod = result.method.rawValue
            AppLog.dictation.log("Screen context terms captured via \(result.method.rawValue, privacy: .public): \(result.contextText.count, privacy: .public) chars")
        }
    }

    func updateSelectedTextEnabled(_ enabled: Bool) async {
        selectedTextEnabled = enabled
        if !enabled {
            preCapturedSelectedText = nil
        }
    }

    func updateActiveTextFieldEnabled(_ enabled: Bool) async {
        activeTextFieldEnabled = enabled
        if !enabled {
            preCapturedActiveTextField = nil
        }
    }
}

// MARK: - File Finalization Helper
extension DictationController {
    /// Waits until the file's size has remained unchanged for a short window,
    /// or until a timeout elapses. This helps avoid racing with AVAudioRecorder's
    /// final flush on some systems.
    static func waitUntilFileIsStable(_ url: URL, minStableMillis: Int = 50, timeoutSeconds: Double = 3.0) async {
        let fm = FileManager.default
        let pollInterval: useconds_t = 50_000 // 50 ms
        let minStable: useconds_t = useconds_t(minStableMillis) * 1000
        var lastSize: UInt64 = 0
        var stableFor: useconds_t = 0
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        func currentSize() -> UInt64 {
            if let attrs = try? fm.attributesOfItem(atPath: url.path), let n = attrs[.size] as? NSNumber {
                return n.uint64Value
            }
            return 0
        }

        lastSize = currentSize()
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: UInt64(pollInterval) * 1_000)
            let s = currentSize()
            if s == lastSize {
                stableFor += pollInterval
                if stableFor >= minStable { break }
            } else {
                stableFor = 0
                lastSize = s
            }
        }
    }
}
