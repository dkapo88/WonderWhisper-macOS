import Foundation
import Accelerate
import AVFoundation

#if canImport(FluidAudio)
import FluidAudio
import OSLog

actor ParakeetTranscriptionProvider: TranscriptionProvider {
    /// A loaded backend, as returned by a test `BackendLoader`.
    enum LoadedBackend: Sendable {
        case unified(UnifiedAsrManager)
        /// Ultra or Bark Clean (`ParakeetModelKind.tdtVersion`).
        case tdt(AsrManager)
        /// Unified Live.
        case streaming(any StreamingAsrManager)
    }
    typealias BackendLoader = @Sendable (ParakeetModelKind) async throws -> LoadedBackend
    /// Test seam: stands in for the silent prewarm decode (nil in production).
    typealias PrewarmRunner = @Sendable (ParakeetModelKind) async -> Void

    /// How long a loaded model stays in memory.
    enum Residency: Sendable, Equatable {
        /// Unload after this many idle seconds (meeting recovery, one-off fallbacks).
        case idleUnload(TimeInterval)
        /// Dictation: stay loaded while the engine is selected; unload when it is deselected or
        /// the system reports memory pressure.
        case whileSelected
    }

    /// Bark Clean removes fillers, which leaves 1.5-3 s gaps between tokens. FluidAudio's
    /// seam-gap repair re-decodes around every gap of 1.5 s or more in long audio, doubling
    /// Bark's decode time on disfluent dictation with no change in text (benchmark, 2026-11-02).
    /// A 3 s threshold keeps the repair for real chunk-seam drops.
    static let barkCleanConfig = ASRConfig(seamGapRepairMinGapSeconds: 3.0)

    /// Key-down prewarms when the model has not run for longer than this.
    static let idlePrewarmThreshold: TimeInterval = 120

    // TDT backend: Parakeet Ultra (multilingual) or Bark Clean (English), per `loadedKind`.
    private var asrManager: AsrManager? {
        didSet {
            if oldValue !== asrManager { retireTdtBoostingSlot() }
        }
    }
    // Bark Clean's vocabulary boosting state, bound to the resident `asrManager`. Created on
    // first use (`tdtBoostingSlotForUse`); retired, with its coordinator bookkeeping, whenever
    // the manager goes.
    private var tdtBoostingSlot: ParakeetTdtBoostingSlot?
    // Serializes TDT inference (Ultra and Bark Clean), prewarm, cleanup and Bark Clean's
    // vocabulary configuration, under the same invariants as `boosting` for Unified.
    private let tdtBoosting = ParakeetBoostingCoordinator<ParakeetTdtBoostingSlot>(
        configure: { slot, terms in
            if terms.isEmpty {
                await slot.setSession(nil)
                return
            }
            guard let ctcModels = await ParakeetCtcModelStore.shared.modelsIfLoaded() else {
                throw ParakeetVocabularyBoostingError.ctcModelNotLoaded
            }
            let session = try await VocabularyBoostingSession(
                vocabulary: ParakeetVocabularyBoosting.vocabularyContext(for: terms),
                ctcModels: ctcModels
            )
            await slot.setSession(session)
        },
        ctcReady: { wait in
            let store = ParakeetCtcModelStore.shared
            return wait ? await store.modelsIfAvailable() != nil : await store.modelsIfLoaded() != nil
        },
        log: { AppLog.dictation.log("[ParakeetVocab] bark: \($0)") }
    )
    // Unified backend (Parakeet Unified 0.6B, English, offline batch)
    private var unifiedManager: UnifiedAsrManager? {
        didSet {
            // Drop boosting bookkeeping for a released manager.
            if let old = oldValue, old !== unifiedManager {
                let boosting = self.boosting
                Task { await boosting.forget(old) }
            }
        }
    }
    // Serializes vocabulary configuration with Unified inference (see
    // ParakeetBoostingCoordinator for the invariants).
    private let boosting = ParakeetBoostingCoordinator<UnifiedAsrManager>(
        configure: { manager, terms in
            // Only reached once the CTC model reported ready (or, for an
            // empty "neutralize" call, after a previous successful boost).
            guard let ctcModels = await ParakeetCtcModelStore.shared.modelsIfLoaded() else {
                throw ParakeetVocabularyBoostingError.ctcModelNotLoaded
            }
            try await manager.configureVocabularyBoosting(
                vocabulary: ParakeetVocabularyBoosting.vocabularyContext(for: terms),
                ctcModels: ctcModels
            )
        },
        ctcReady: { wait in
            let store = ParakeetCtcModelStore.shared
            return wait ? await store.modelsIfAvailable() != nil : await store.modelsIfLoaded() != nil
        },
        log: { AppLog.dictation.log("[ParakeetVocab] \($0)") }
    )
    // Unified Live backend (`StreamingUnifiedAsrManager`). Its decodes share the Unified lock.
    private var streamingManager: (any StreamingAsrManager)?
    // The live dictation in progress: recorder audio in, the session's final text out.
    private nonisolated let liveAudio = OSAllocatedUnfairLock<AsyncStream<Data>.Continuation?>(
        initialState: nil
    )
    private var liveTask: Task<String, Error>?
    private var onLivePreview: (@Sendable (String) -> Void)?
    // An unboosted Unified manager loading in the background after boosting
    // was turned off; swapped in only once loaded.
    private var replacementTask: Task<Void, Never>?
    private let boostingEnabled: @Sendable () -> Bool
    private let vocabularyTerms: @Sendable () -> [String]
    private var modelsDirectory: URL
    private let log = Logger(subsystem: AppConfig.bundleIdentifier, category: "Parakeet")
    // Idle unload after inactivity (`.idleUnload`, or `.whileSelected` while not selected).
    private var idleUnloadTask: Task<Void, Never>?
    private let residency: Residency
    private var idleSeconds: TimeInterval {
        if case .idleUnload(let seconds) = residency { return seconds }
        return 300
    }
    // Dictation residency (`.whileSelected`). Every unload bumps `residencyGeneration`; a
    // background load or prewarm that started under an older generation never keeps the
    // engine loaded.
    private var isSelected = false
    private var memoryPressureHold = false
    private var residencyGeneration = 0
    private var preloadTask: Task<Void, Never>?
    private var preloadKey: (generation: Int, kind: ParakeetModelKind)?
    private var prewarmTask: Task<Void, Never>?
    private(set) var lastInferenceAt: TimeInterval?
    private var lastUnloadAt: TimeInterval?
    private let padsInput: Bool
    private let isInstalled: @Sendable (ParakeetModelKind) -> Bool
    // The dictation model selection (`parakeet.version`), for work not tied to a transcription.
    private let selectedModel: @Sendable () -> ParakeetModelKind
    private let prewarmRunner: PrewarmRunner?
    // "Keep model in memory" for a selected dictation engine: idle seconds before unloading
    // (nil keeps it loaded), how the wait sleeps (a seam so tests need no real time), and
    // whether a recording, meeting or transcription is running, which postpones the unload.
    private let keepResidentSeconds: @Sendable () -> TimeInterval?
    private let idleSleep: @Sendable (TimeInterval) async -> Void
    private var isBusy: @Sendable () async -> Bool = { false }
    // Told once per selected/used pair when a missing Bark Clean falls back to another model.
    private var onModelFallback: (@Sendable (_ selected: ParakeetModelKind, _ used: ParakeetModelKind) async -> Void)?
    private var reportedFallbacks: Set<ParakeetModelKind> = []
    // Coalesce model loading to avoid duplicate work/logs. `loadGeneration`
    // identifies the registered load so only its owner clears it.
    private var loadTask: Task<Void, Error>?
    private var loadGeneration = 0
    // Test seam: replaces the real model loads (nil in production).
    private let backendLoader: BackendLoader?
    // Track which model is loaded to allow switching between Unified and Ultra
    private var loadedKind: ParakeetModelKind?
    // Published runtime state (`ParakeetRuntimeSnapshot`): the model being loaded and the last
    // load failure per model, cleared when that model's next load starts.
    private var loadingKind: ParakeetModelKind?
    // A load that found the files missing is fetching them first (with FluidAudio's fraction).
    private var downloadingKind: ParakeetModelKind?
    private var downloadProgress: Double?
    private var loadFailures: [ParakeetModelKind: String] = [:]
    private var runtimeSequence = 0
    private var runtimeObserver: (@Sendable (ParakeetRuntimeSnapshot) -> Void)?

    // Raw mode: VoiceInk-style minimal processing (no preprocessing, no source hint, immediate cleanup)
    private var rawMode: Bool {
        (AppConfig.defaults.object(forKey: "parakeet.raw.mode") as? Bool) ?? false
    }

    // Whether `transcribe` may wait for the CTC vocabulary model to load.
    // Dictation never does (the first load can take seconds); recovery and
    // tests do, so their output is consistently boosted.
    private let waitsForVocabularyModel: Bool

    /// - Parameters:
    ///   - residency: dictation uses `.whileSelected`; everything else unloads when idle.
    ///   - padsInput: pad audio with trailing silence before decoding (dictation only; see
    ///     `ParakeetInputPadding`).
    init(
        modelsDirectory: URL? = nil,
        waitsForVocabularyModel: Bool = false,
        residency: Residency = .idleUnload(300),
        padsInput: Bool = false,
        boostingEnabled: @escaping @Sendable () -> Bool = { ParakeetVocabularyBoosting.isEnabled() },
        vocabularyTerms: @escaping @Sendable () -> [String] = { ParakeetVocabularyBoosting.currentTerms() },
        isInstalled: @escaping @Sendable (ParakeetModelKind) -> Bool = { kind in
            ParakeetManager.missingFiles(kind.requiredFiles, in: ParakeetManager.modelDirectory(for: kind)).isEmpty
        },
        selectedModel: @escaping @Sendable () -> ParakeetModelKind = { ParakeetModelKind.selected },
        backendLoader: BackendLoader? = nil,
        prewarmRunner: PrewarmRunner? = nil,
        keepResidentSeconds: @escaping @Sendable () -> TimeInterval? = { nil },
        idleSleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.keepResidentSeconds = keepResidentSeconds
        self.idleSleep = idleSleep
        self.backendLoader = backendLoader
        self.selectedModel = selectedModel
        self.residency = residency
        self.padsInput = padsInput
        self.isInstalled = isInstalled
        self.prewarmRunner = prewarmRunner
        if let dir = modelsDirectory {
            self.modelsDirectory = dir
        } else {
            // Prefer any discovered existing install
            self.modelsDirectory = ParakeetManager.effectiveModelsDirectory
        }
        self.waitsForVocabularyModel = waitsForVocabularyModel
        self.boostingEnabled = boostingEnabled
        self.vocabularyTerms = vocabularyTerms
    }

    /// Called when Bark Clean is selected but not downloaded and another downloaded model ran.
    func setOnModelFallback(
        _ callback: (@Sendable (_ selected: ParakeetModelKind, _ used: ParakeetModelKind) async -> Void)?
    ) {
        onModelFallback = callback
    }

    /// Tells the idle unload whether dictation or a meeting is running right now.
    func setBusyCheck(_ check: @escaping @Sendable () async -> Bool) {
        isBusy = check
    }

    /// Receives every change to what this provider has loaded, loading or failed, starting with
    /// the current state.
    func setRuntimeObserver(_ observer: (@Sendable (ParakeetRuntimeSnapshot) -> Void)?) {
        runtimeObserver = observer
        publishRuntime()
    }

    private func publishRuntime() {
        guard let runtimeObserver else { return }
        runtimeSequence += 1
        let resident = loadedKind.flatMap { isLoaded($0) ? $0 : nil }
        runtimeObserver(ParakeetRuntimeSnapshot(
            sequence: runtimeSequence,
            downloading: downloadingKind,
            downloadProgress: downloadProgress,
            loading: loadingKind,
            resident: resident,
            failures: loadFailures
        ))
    }

    private func beginLoad(_ kind: ParakeetModelKind) {
        loadingKind = kind
        loadFailures[kind] = nil
        publishRuntime()
    }

    private func endLoad(_ kind: ParakeetModelKind, error: Error?) {
        if loadingKind == kind { loadingKind = nil }
        if downloadingKind == kind {
            downloadingKind = nil
            downloadProgress = nil
        }
        if let error { loadFailures[kind] = (error as NSError).localizedDescription }
        publishRuntime()
    }

    /// Terms to boost right now, from the injected preferences.
    private nonisolated func currentTermsToBoost() -> [String] {
        ParakeetVocabularyBoosting.termsToBoost(enabled: boostingEnabled(), terms: vocabularyTerms())
    }

    // Public warm-up to preload models on recording start (key-down). Loads the model if it is
    // not resident and prewarms it when it has not run for `idlePrewarmThreshold`, alongside
    // capture.
    /// - Parameter requestedAt: when the dictation that wants this warm-up started (uptime). A
    ///   warm-up requested before the latest unload is stale and does nothing.
    func warmUp(requestedAt: TimeInterval? = nil, settings: TranscriptionSettings? = nil) async {
        // A dictation engine that is no longer selected (a warm-up queued before an engine
        // switch) never loads in the background; a real transcription still can.
        if residency == .whileSelected, !isSelected { return }
        if let requestedAt, let lastUnloadAt, requestedAt < lastUnloadAt { return }
        // A dictation is starting: no idle unload while it loads and records.
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        memoryPressureHold = false
        let generation = residencyGeneration
        do {
            let kind = effectiveKind(for: settings) // the dictation's model, not the global one
            let wasResident = loadedKind == kind && isLoaded(kind)
            try await ensureModelsLoaded(kind: kind)
            // Deselected or under memory pressure while this load ran: never keep the engine.
            if residency == .whileSelected, generation != residencyGeneration, !isSelected || memoryPressureHold {
                await unloadModels(reason: "late warm-up load")
                return
            }
            if !wasResident || isIdle(now: DictationClock.now()) {
                await prewarm(generation: generation)
            }
            if kind == .unified, let mgr = unifiedManager {
                // Load the CTC model and configure boosting while the user is
                // still speaking. Preferences are re-read after the (slow) CTC
                // load, and the result is dropped if a transcription ran first.
                let outcome = await boosting.prepare(mgr) { [self] in currentTermsToBoost() }
                handleBoostingOutcome(outcome, manager: mgr)
            } else if kind == .barkClean, let slot = tdtBoostingSlotForUse() {
                let outcome = await tdtBoosting.prepare(slot) { [self] in currentTermsToBoost() }
                logTdtBoostingOutcome(outcome)
            }
            scheduleIdleUnload()
        } catch {
            let ns = error as NSError
            log.notice("[Parakeet] warmUp failed: \(ns.localizedDescription, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            AppLog.dictation.error("[Parakeet] warmUp failed: domain=\(ns.domain) code=\(ns.code) userInfo=\(ns.userInfo)")
        }
    }

    /// Restarts the idle clock. A selected dictation engine unloads after "Keep model in memory"
    /// (never when that is Always); anything else after `idleSeconds`.
    func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        var seconds = idleSeconds
        if residency == .whileSelected, isSelected, !memoryPressureHold {
            guard let keep = keepResidentSeconds() else { return }
            seconds = keep
        }
        idleUnloadTask = Task { [weak self, idleSleep] in
            await idleSleep(seconds)
            if Task.isCancelled { return }
            await self?.performIdleUnload(after: seconds)
        }
    }

    private func performIdleUnload(after seconds: TimeInterval) async {
        // Nothing loaded: nothing to release (a load in flight restarts the clock when done).
        guard asrManager != nil || unifiedManager != nil || streamingManager != nil else { return }
        // Never during a recording, meeting or transcription: wait another idle period.
        if await isBusy() {
            if !Task.isCancelled { scheduleIdleUnload() }
            return
        }
        // A dictation started while the busy check ran.
        if Task.isCancelled { return }
        await unloadModels(reason: "idle timeout \(Int(seconds))s")
    }

    /// Releases both backends. Bumps the residency generation first, so any background load or
    /// prewarm already in flight cannot keep or bring back the engine.
    private func unloadModels(reason: String) async {
        residencyGeneration += 1
        lastUnloadAt = DictationClock.now()
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let hadModels = (asrManager != nil) || (unifiedManager != nil) || (streamingManager != nil)
        retireTdtBoostingSlot()
        if hadModels {
            log.notice("[Parakeet] Unloading models: \(reason, privacy: .public)")
            AppLog.dictation.log("[Parakeet] unload reason=\(reason, privacy: .public)")
        }
        // UnifiedAsrManager releases its CoreML models when deallocated.
        unifiedManager = nil
        streamingManager = nil
        if hadModels { loadedKind = nil }
        await releaseTdtManager()
        if hadModels { publishRuntime() }
        // The dictation model owns the shared CTC boosting model's residency: release it too.
        // Other providers (recovery, fallback) unload on their own idle clock and leave it.
        if residency == .whileSelected {
            await ParakeetCtcModelStore.shared.unload(reason: reason)
        }
    }

    /// Detaches the TDT manager (Ultra or Bark Clean), then cleans it up under the TDT lock: a
    /// decode in flight holds that lock, so cleanup waits for it instead of pulling the models
    /// from under it.
    private func releaseTdtManager() async {
        guard let mgr = asrManager else { return }
        asrManager = nil
        await tdtBoosting.exclusive { await mgr.cleanup() }
    }

    // MARK: - Dictation residency

    /// Selected: load the chosen backend in the background (coalesced) and run one silent
    /// prewarm after loading. Deselected: unload. Also re-run after a model change.
    func setSelected(_ selected: Bool) async {
        guard residency == .whileSelected else { return }
        let wasSelected = isSelected
        isSelected = selected
        if selected {
            ensureResidentInBackground()
        } else if wasSelected {
            preloadTask = nil
            preloadKey = nil
            await unloadModels(reason: "engine deselected")
        }
    }

    /// System memory-pressure warning: drop the model. The next dictation loads it again.
    func handleMemoryPressure() async {
        guard residency == .whileSelected else { return }
        memoryPressureHold = true
        preloadTask = nil
        preloadKey = nil
        await unloadModels(reason: "memory pressure")
    }

    private func ensureResidentInBackground() {
        // During a live dictation nothing loads, now or later; a new model loads on next use.
        guard isSelected, !memoryPressureHold, liveTask == nil else { return }
        let kind = effectiveKind(for: nil)
        let generation = residencyGeneration
        if preloadTask != nil, let key = preloadKey, key.generation == generation, key.kind == kind {
            return // already loading this backend for this generation
        }
        preloadKey = (generation, kind)
        preloadTask = Task { [weak self] in
            await self?.runPreload(kind: kind, generation: generation)
        }
    }

    private func runPreload(kind: ParakeetModelKind, generation: Int) async {
        defer {
            if let key = preloadKey, key.generation == generation, key.kind == kind {
                preloadTask = nil
                preloadKey = nil
            }
        }
        guard isInstalled(kind) else {
            AppLog.dictation.log("[Parakeet] background load skipped: \(kind.rawValue, privacy: .public) not installed")
            return
        }
        let wasResident = loadedKind == kind && isLoaded(kind)
        let started = DictationClock.now()
        do {
            try await ensureModelsLoaded(kind: kind)
        } catch {
            AppLog.dictation.error("[Parakeet] background load failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard generation == residencyGeneration, isSelected, !memoryPressureHold else {
            // Deselected or under memory pressure while loading: never bring the engine back.
            if !isSelected || memoryPressureHold {
                await unloadModels(reason: "late background load")
            }
            return
        }
        if !wasResident {
            let loadMs = Int((DictationClock.now() - started) * 1_000)
            AppLog.dictation.log("[Parakeet] background load done kind=\(kind.rawValue, privacy: .public) loadMs=\(loadMs, privacy: .public)")
            await prewarm(generation: generation)
        }
    }

    private func isIdle(now: TimeInterval) -> Bool {
        guard let lastInferenceAt else { return true }
        return now - lastInferenceAt > Self.idlePrewarmThreshold
    }

    /// One silent decode on the resident backend, coalesced, and serialised with real decoding
    /// through the boosting coordinator. Skipped if an unload happened since `generation`.
    private func prewarm(generation: Int) async {
        if let inFlight = prewarmTask {
            await inFlight.value
            return
        }
        let task = Task { await self.runPrewarm(generation: generation) }
        prewarmTask = task
        await task.value
        prewarmTask = nil
    }

    private func runPrewarm(generation: Int) async {
        guard generation == residencyGeneration, let kind = loadedKind, isLoaded(kind) else { return }
        let started = DictationClock.now()
        let runner = prewarmRunner
        switch kind {
        case .unified, .nemotronUnified:
            guard let mgr = unifiedManager else { return }
            await boosting.exclusive {
                if let runner { await runner(kind); return }
                guard let buffer = Self.silentPrewarmBuffer() else { return }
                _ = try? await mgr.transcribe(buffer)
            }
        case .unifiedLive:
            // Its first decode runs while the user is still speaking: nothing to hide.
            return
        case .ultra, .barkClean:
            guard let mgr = asrManager else { return }
            await tdtBoosting.exclusive {
                if let runner { await runner(kind); return }
                guard let buffer = Self.silentPrewarmBuffer() else { return }
                var state = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
                _ = try? await mgr.transcribe(buffer, decoderState: &state, language: nil)
            }
        }
        lastInferenceAt = DictationClock.now()
        let prewarmMs = Int((DictationClock.now() - started) * 1_000)
        AppLog.dictation.log("[Parakeet] prewarm done kind=\(kind.rawValue, privacy: .public) prewarmMs=\(prewarmMs, privacy: .public)")
    }

    /// One second of digital silence at 16 kHz.
    private static func silentPrewarmBuffer() -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000),
              let samples = buffer.floatChannelData?[0] else { return nil }
        for index in 0..<16_000 { samples[index] = 0 }
        buffer.frameLength = 16_000
        return buffer
    }

    var isSelectedForTesting: Bool { isSelected }

    func prewarmForTesting() async {
        await prewarm(generation: residencyGeneration)
    }

    func waitForBackgroundWorkForTesting() async {
        for _ in 0..<10 {
            guard let task = preloadTask ?? prewarmTask else { return }
            await task.value
        }
    }

    func setLastInferenceForTesting(_ uptime: TimeInterval?) {
        lastInferenceAt = uptime
    }

    /// Whether the model a transcription with `settings` would use is loaded right now.
    func isResident(for settings: TranscriptionSettings? = nil) -> Bool {
        let kind = effectiveKind(for: settings)
        return loadedKind == kind && isLoaded(kind)
    }

    private func isLoaded(_ kind: ParakeetModelKind) -> Bool {
        switch kind {
        case .unified, .nemotronUnified: return unifiedManager != nil
        case .ultra, .barkClean: return asrManager != nil
        case .unifiedLive: return streamingManager != nil
        }
    }

    /// Load `kind` unless it is resident. Loads are coalesced and never run
    /// concurrently: a caller that finds a load in flight (of either kind)
    /// waits for it and re-checks from the top, since another waiter may have
    /// registered a newer load meanwhile. Each load clears `loadTask` itself,
    /// and only if it is still the registered one, so an older caller resuming
    /// late can never erase a newer load.
    private func ensureModelsLoaded(kind: ParakeetModelKind) async throws {
        while true {
            if loadedKind == kind, isLoaded(kind) { return }
            if let inFlight = loadTask {
                // Another load's failure is not ours; re-check and, if still
                // needed, start our own.
                _ = try? await inFlight.value
                continue
            }
            loadGeneration += 1
            let generation = loadGeneration
            let task = Task {
                self.beginLoad(kind)
                do {
                    try await self.performModelLoad(kind: kind)
                } catch {
                    self.finishLoad(generation: generation)
                    self.endLoad(kind, error: error)
                    throw error
                }
                self.finishLoad(generation: generation)
                self.endLoad(kind, error: nil)
            }
            loadTask = task
            try await task.value
            return
        }
    }

    /// Clear `loadTask` only if it still belongs to `generation`.
    private func finishLoad(generation: Int) {
        if loadGeneration == generation { loadTask = nil }
    }

    private func performModelLoad(kind: ParakeetModelKind) async throws {
        // Free the other backend to keep only one model resident in memory.
        await unloadOtherBackend(keeping: kind)
        if !isInstalled(kind) {
            // The load fetches the files first: report that as downloading, not loading.
            downloadingKind = kind
            downloadProgress = nil
            publishRuntime()
        }
        if let backendLoader {
            switch try await backendLoader(kind) {
            case .unified(let manager): unifiedManager = manager
            case .tdt(let manager): asrManager = manager
            case .streaming(let manager): streamingManager = manager
            }
        } else {
            switch kind {
            case .ultra, .barkClean:
                try await loadTdtModel(kind: kind)
            case .unified, .nemotronUnified:
                try await loadUnifiedModel(kind: kind)
            case .unifiedLive:
                try await loadUnifiedLiveModel()
            }
        }
        loadedKind = kind
        scheduleIdleUnload()
    }

    /// Frees every backend except a resident `kind`. Ultra and Bark Clean share `asrManager`,
    /// so switching between them releases the other TDT model too.
    private func unloadOtherBackend(keeping kind: ParakeetModelKind) async {
        if loadedKind != kind || kind.usesUnifiedBackend {
            await releaseTdtManager()
        }
        // Unified and Nemotron Unified share `unifiedManager`, so switching between them
        // releases the other one.
        if !kind.usesUnifiedBackend || (loadedKind != nil && loadedKind != kind) {
            unifiedManager = nil
        }
        if kind != .unifiedLive { streamingManager = nil }
    }

    private func loadTdtModel(kind: ParakeetModelKind) async throws {
        guard let version = kind.tdtVersion else { throw ProviderError.notImplemented }
        // FluidAudio places TDT models canonically under FluidAudio/Models/<Repo.folderName>.
        modelsDirectory = ParakeetManager.modelDirectory(for: kind)
        let name = kind.rawValue
        log.notice("[Parakeet] ensureModelsLoaded (\(name, privacy: .public)) dir=\(self.modelsDirectory.path, privacy: .public)")
        AppLog.dictation.log("[Parakeet] ensureModelsLoaded (\(name)) dir=\(self.modelsDirectory.path)")
        let missing = ParakeetManager.missingFiles(kind.requiredFiles, in: modelsDirectory)
        if !missing.isEmpty {
            // Not an error: downloadAndLoad fetches whatever is missing.
            log.notice("[Parakeet] \(name, privacy: .public) files missing=\(String(describing: missing), privacy: .public); downloading")
            AppLog.dictation.log("[Parakeet] \(name) files missing=\(String(describing: missing)); downloading")
            try ModelDownloadPreflight.ensureSpace(into: modelsDirectory)
        }
        // Ultra and Bark Clean each ship a single encoder build (no precision variants).
        // The canonical folder (FluidAudio's default in a normal launch; scratch in QA builds).
        let models = try await AsrModels.downloadAndLoad(
            to: modelsDirectory,
            version: version,
            progressHandler: downloadProgressHandler(for: kind)
        )
        let mgr = AsrManager(config: kind == .barkClean ? Self.barkCleanConfig : .default)
        try await mgr.loadModels(models)
        let available = await mgr.isAvailable
        log.notice("[Parakeet] manager available=\(available, privacy: .public)")
        AppLog.dictation.log("[Parakeet] manager available=\(available)")
        asrManager = mgr
    }

    /// Forwards FluidAudio's download progress for `kind` into the published runtime state.
    private func downloadProgressHandler(for kind: ParakeetModelKind) -> ProgressHandler {
        { progress in
            let compiling: Bool
            if case .compiling = progress.phase { compiling = true } else { compiling = false }
            let fraction = progress.fractionCompleted
            Task { await self.noteDownloadProgress(kind, fraction: fraction, compiling: compiling) }
        }
    }

    private func noteDownloadProgress(_ kind: ParakeetModelKind, fraction: Double, compiling: Bool) {
        guard downloadingKind == kind else { return }
        if compiling {
            // Files are in; what remains is loading.
            downloadingKind = nil
            downloadProgress = nil
            publishRuntime()
            return
        }
        let clamped = max(0, min(1, fraction))
        if let current = downloadProgress, abs(current - clamped) < 0.01 { return }
        downloadProgress = clamped
        publishRuntime()
    }

    private func loadUnifiedModel(kind: ParakeetModelKind) async throws {
        guard let family = kind.unifiedFamily else { throw ProviderError.notImplemented }
        let baseDir = ParakeetManager.modelsDirectory
        let unifiedDir = ParakeetManager.modelDirectory(for: kind)
        let name = kind.rawValue
        log.notice("[Parakeet] ensureModelsLoaded (\(name, privacy: .public)) dir=\(unifiedDir.path, privacy: .public)")
        AppLog.dictation.log("[Parakeet] ensureModelsLoaded (\(name)) dir=\(unifiedDir.path)")
        // int8 encoder (default): identical WER to fp16, half the download.
        let mgr = UnifiedAsrManager(config: UnifiedConfig(family: family))
        if !ParakeetManager.modelsPresent(for: kind) {
            try ModelDownloadPreflight.ensureSpace(into: baseDir)
        }
        // Downloads the "offline" (full-attention 15 s) variant if missing,
        // then loads it. `baseDir` is the FluidAudio/Models root; the manager
        // appends the repo folder itself.
        try await mgr.loadModels(to: baseDir, progressHandler: downloadProgressHandler(for: kind))
        unifiedManager = mgr
        AppLog.dictation.log("[Parakeet] unified manager loaded kind=\(name)")
    }

    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
        let requested = preferredKind(for: settings)
        let kind = effectiveKind(for: settings)
        if kind != requested {
            await reportFallbackIfNeeded(selected: requested, used: kind)
        }
        try await ensureModelsLoaded(kind: kind)
        scheduleIdleUnload()
        switch kind {
        case .unified:
            guard let mgr = unifiedManager else { throw ProviderError.notImplemented }
            let desired = ParakeetVocabularyBoosting.termsToBoost(
                enabled: boostingEnabled(),
                terms: settings.vocabularyTerms
            )
            if waitsForVocabularyModel, !desired.isEmpty {
                // Off the dictation path: wait for the CTC model outside the
                // coordinator's critical section.
                _ = await ParakeetCtcModelStore.shared.modelsIfAvailable()
            }
            // Boosting is aligned and inference runs with no configuration able
            // to interleave. Boosting never throws or reloads ASR here; only
            // the decode itself can fail.
            let (text, outcome) = try await boosting.run(on: mgr, desired: desired) {
                try await self.transcribeUnified(mgr: mgr, fileURL: fileURL)
            }
            lastInferenceAt = DictationClock.now()
            handleBoostingOutcome(outcome, manager: mgr)
            return text
        case .unifiedLive:
            // A saved recording (the empty-stream fallback, history): one pass of the streaming
            // decoder over the whole file, so no second model loads.
            guard let mgr = streamingManager else { throw ProviderError.notImplemented }
            let text = try await boosting.exclusiveThrowing {
                try await Self.transcribeLive(mgr: mgr, fileURL: fileURL)
            }
            lastInferenceAt = DictationClock.now()
            return text
        case .nemotronUnified:
            guard let mgr = unifiedManager else { throw ProviderError.notImplemented }
            // Vocabulary boosting uses an English CTC model, so it is not applied here. The
            // decode is still serialised with the prewarm through the same lock.
            let text = try await boosting.exclusiveThrowing {
                try await self.transcribeUnified(mgr: mgr, fileURL: fileURL)
            }
            lastInferenceAt = DictationClock.now()
            return text
        case .ultra:
            guard let mgr = asrManager else { throw ProviderError.notImplemented }
            // Serialised with the prewarm decode, which goes through the same lock.
            let text = try await tdtBoosting.exclusiveThrowing {
                try await self.transcribeTdt(mgr: mgr, fileURL: fileURL, settings: settings)
            }
            lastInferenceAt = DictationClock.now()
            return text
        case .barkClean:
            guard let mgr = asrManager, let slot = tdtBoostingSlotForUse() else {
                throw ProviderError.notImplemented
            }
            let desired = ParakeetVocabularyBoosting.termsToBoost(
                enabled: boostingEnabled(),
                terms: settings.vocabularyTerms
            )
            if waitsForVocabularyModel, !desired.isEmpty {
                _ = await ParakeetCtcModelStore.shared.modelsIfAvailable()
            }
            // Same contract as Unified: boosting is aligned, then the decode and the rescoring
            // run with no configuration able to interleave.
            let (raw, outcome) = try await tdtBoosting.run(on: slot, desired: desired) {
                try await self.transcribeBark(mgr: mgr, slot: slot, fileURL: fileURL)
            }
            lastInferenceAt = DictationClock.now()
            logTdtBoostingOutcome(outcome)
            return BarkTranscriptCleanup.clean(raw)
        }
    }

    // MARK: - Live dictation (Unified Live)

    /// Receives the live text of a streaming dictation ("" when one starts).
    func setOnLivePreview(_ callback: (@Sendable (String) -> Void)?) {
        onLivePreview = callback
    }

    /// Starts streaming when the dictation's model is Unified Live and downloaded; audio then goes
    /// to `enqueuePCM16` and queues while the model loads. Returns whether it started.
    func beginLiveStream(settings: TranscriptionSettings) -> Bool {
        let kind = effectiveKind(for: settings)
        guard kind == .unifiedLive, isInstalled(kind) else { return false }
        abortLiveStream()
        let (audio, continuation) = AsyncStream.makeStream(of: Data.self)
        liveAudio.withLock { $0 = continuation }
        onLivePreview?("")
        liveTask = Task { try await self.runLiveSession(audio: audio) }
        return true
    }

    /// 16 kHz mono PCM16 from the recorder, in order.
    nonisolated func enqueuePCM16(_ data: Data) {
        guard !data.isEmpty else { return }
        _ = liveAudio.withLock { $0 }?.yield(data)
    }

    /// Final text after the recorder stopped; throws when the stream failed (WAV fallback runs).
    func endLiveStream() async throws -> String {
        liveAudio.withLock { $0?.finish(); $0 = nil }
        guard let task = liveTask else { return "" }
        let text = try await task.value
        lastInferenceAt = DictationClock.now()
        scheduleIdleUnload()
        return text
    }

    /// Drops a live dictation (silent clip, cancel, failed start) and its text.
    func abortLiveStream() {
        liveAudio.withLock { $0?.finish(); $0 = nil }
        liveTask?.cancel()
    }

    /// Its dictation is over (final text and WAV fallback settled, or cancelled): ends the hold.
    func endLiveDictation() async {
        abortLiveStream()
        guard let task = liveTask else { return }
        _ = try? await task.value
        if liveTask == task { liveTask = nil }
    }

    private func runLiveSession(audio: AsyncStream<Data>) async throws -> String {
        try await ensureModelsLoaded(kind: .unifiedLive)
        guard let mgr = streamingManager else { throw ProviderError.notImplemented }
        let preview = onLivePreview
        let started = DictationClock.now()
        let text = try await boosting.exclusiveThrowing {
            try await mgr.reset()
            await mgr.setPartialTranscriptCallback { preview?($0) }
            for await chunk in audio {
                guard let buffer = Self.liveBuffer(pcm16: chunk) else { continue }
                try await mgr.appendAudio(buffer)
                try await mgr.processBufferedAudio()
            }
            try Task.checkCancellation()
            return try await mgr.finish()
        }
        let seconds = String(format: "%.1f", DictationClock.now() - started)
        AppLog.dictation.log("[Parakeet] live session done length=\(text.count) sessionSeconds=\(seconds)")
        return text
    }

    private static func transcribeLive(mgr: any StreamingAsrManager, fileURL: URL) async throws -> String {
        let file = try AVAudioFile(forReading: fileURL)
        guard file.length > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
              ) else { return "" }
        try file.read(into: buffer)
        try await mgr.reset()
        await mgr.setPartialTranscriptCallback { _ in }
        try await mgr.appendAudio(buffer)
        return try await mgr.finish()
    }

    /// 16 kHz mono Float32, made once instead of for every chunk.
    private nonisolated(unsafe) static let liveFormat = AVAudioFormat(
        standardFormatWithSampleRate: 16_000, channels: 1
    )

    /// One streamed PCM16 chunk as the Float32 buffer the live manager takes (sample / 32,768).
    static func liveBuffer(pcm16 data: Data) -> AVAudioPCMBuffer? {
        let frames = data.count / MemoryLayout<Int16>.size
        guard frames > 0,
              let format = liveFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData?[0] else { return nil }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                // Little-endian host and aligned bytes: widen and scale in two vector passes.
                // Scaling by 1/32,768 (a power of two) is exact, as the division was.
                let pcm = base.assumingMemoryBound(to: Int16.self)
                vDSP_vflt16(pcm, 1, samples, 1, vDSP_Length(frames))
                var scale = Float(1) / 32_768
                vDSP_vsmul(samples, 1, &scale, samples, 1, vDSP_Length(frames))
            } else {
                for index in 0..<frames {
                    let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                    samples[index] = Float(value) / 32_768
                }
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    /// Loads Unified Live from disk, downloading only missing files first. A load failure never
    /// deletes the files: it shows in Settings, and Retry loads them again.
    private func loadUnifiedLiveModel() async throws {
        let kind = ParakeetModelKind.unifiedLive
        let directory = ParakeetManager.modelDirectory(for: kind)
        AppLog.dictation.log("[Parakeet] ensureModelsLoaded (\(kind.rawValue)) dir=\(directory.path)")
        if !isInstalled(kind) {
            try ModelDownloadPreflight.ensureSpace(into: ParakeetManager.modelsDirectory)
            try await ParakeetManager.downloadUnifiedLive(progress: downloadProgressHandler(for: kind))
        }
        let mgr = StreamingUnifiedAsrManager()
        try await mgr.loadModels(from: directory)
        streamingManager = mgr
    }

    // MARK: - Model fallback (Bark Clean not downloaded)

    /// The model a transcription actually runs. Bark Clean selected but not downloaded runs the
    /// first downloaded English-capable model instead (Unified, then Ultra), so a fresh install
    /// or a deleted model never blocks on a download mid-dictation. With no model downloaded,
    /// Bark Clean is downloaded on demand as before. Never anything off-device.
    private func effectiveKind(for settings: TranscriptionSettings?) -> ParakeetModelKind {
        ParakeetModelKind.effective(
            requested: preferredKind(for: settings),
            barkCleanResident: loadedKind == .barkClean && isLoaded(.barkClean),
            isInstalled: isInstalled
        )
    }

    private func reportFallbackIfNeeded(selected: ParakeetModelKind, used: ParakeetModelKind) async {
        AppLog.dictation.log("[Parakeet] \(selected.rawValue, privacy: .public) not downloaded; using \(used.rawValue, privacy: .public)")
        guard !reportedFallbacks.contains(used) else { return }
        reportedFallbacks.insert(used)
        await onModelFallback?(selected, used)
    }

    // MARK: - Bark Clean

    /// The boosting slot for the resident Bark Clean manager, created on first use. Synchronous,
    /// so nothing can unload the manager between capturing it and taking the decode lock. The
    /// coordinator matches entries by object, so a new slot never inherits a released one's terms.
    private func tdtBoostingSlotForUse() -> ParakeetTdtBoostingSlot? {
        guard loadedKind == .barkClean, let mgr = asrManager else { return nil }
        if let slot = tdtBoostingSlot, slot.manager === mgr { return slot }
        let slot = ParakeetTdtBoostingSlot(manager: mgr)
        tdtBoostingSlot = slot
        return slot
    }

    /// Drops the boosting slot and its coordinator bookkeeping.
    private func retireTdtBoostingSlot() {
        guard let slot = tdtBoostingSlot else { return }
        tdtBoostingSlot = nil
        let coordinator = tdtBoosting
        Task { await coordinator.forget(slot) }
    }

    var tdtBoostingSlotForTesting: ParakeetTdtBoostingSlot? { tdtBoostingSlot }

    func prepareTdtBoostingForTesting() async {
        guard let slot = tdtBoostingSlotForUse() else { return }
        _ = await tdtBoosting.prepare(slot) { [self] in currentTermsToBoost() }
    }

    private func logTdtBoostingOutcome(_ outcome: ParakeetBoostingCoordinator<ParakeetTdtBoostingSlot>.Outcome) {
        switch outcome {
        case .configured(let terms):
            AppLog.dictation.log("[ParakeetVocab] bark boosting configured terms=\(terms.count)")
        case .neutralized:
            AppLog.dictation.log("[ParakeetVocab] bark boosting off")
        case .unchanged, .skipped, .stale:
            break
        }
    }

    /// Bark Clean decode (English, no language hint), then vocabulary rescoring when the slot
    /// holds a boosting session. Returns the raw model text; the caller cleans it up.
    private func transcribeBark(mgr: AsrManager, slot: ParakeetTdtBoostingSlot, fileURL: URL) async throws -> String {
        AppLog.dictation.log("[Parakeet] Bark ASR begin file=\(fileURL.lastPathComponent)")
        // The dictation backup is already 16 kHz mono: read it without a converter. Any other
        // file (a different rate, stereo) is resampled as before.
        var samples = try Mono16kAudioFileReader.samples(contentsOf: fileURL)
            ?? AudioConverter().resampleAudioFile(fileURL)
        guard !samples.isEmpty else {
            AppLog.dictation.log("[Parakeet] Bark: empty/invalid audio file")
            return ""
        }
        if padsInput {
            let padded = ParakeetInputPadding.paddedSampleCount(forModelSamples: samples.count)
            // Appended in place: no temporary zero-filled array.
            samples.append(contentsOf: repeatElement(Float(0), count: padded - samples.count))
        }
        let result: ASRResult
        do {
            var decoderState = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
            result = try await mgr.transcribe(samples, decoderState: &decoderState, language: nil)
        } catch {
            let ns = error as NSError
            log.notice("[Parakeet] Bark transcribe error=\(ns.localizedDescription, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            AppLog.dictation.error("[Parakeet] Bark transcribe error domain=\(ns.domain) code=\(ns.code) userInfo=\(ns.userInfo)")
            throw error
        }
        var text = result.text
        if let session = await slot.session, let timings = result.tokenTimings,
           let rescored = await session.rescore(text: text, tokenTimings: timings, audioSamples: samples) {
            if rescored.wasModified {
                AppLog.dictation.log("[ParakeetVocab] bark rescoring replaced \(rescored.replacements.filter(\.shouldReplace).count)")
            }
            text = rescored.text
        }
        AppLog.dictation.log("[Parakeet] Bark result length=\(text.count)")
        scheduleIdleUnload()
        return text
    }

    // MARK: - Vocabulary boosting (Unified only)

    private func handleBoostingOutcome(
        _ outcome: ParakeetBoostingCoordinator<UnifiedAsrManager>.Outcome,
        manager: UnifiedAsrManager
    ) {
        switch outcome {
        case .configured(let terms):
            log.notice("[ParakeetVocab] boosting configured terms=\(terms.count, privacy: .public)")
            AppLog.dictation.log("[ParakeetVocab] boosting configured terms=\(terms.count)")
        case .neutralized:
            scheduleUnboostedReplacement(for: manager)
        case .unchanged, .skipped, .stale:
            break
        }
    }

    /// After boosting is turned off, a neutralized manager still runs a CTC
    /// pass per transcription. Load a clean manager in the background and swap
    /// it in only once it has loaded and boosting is still off. Dictation keeps
    /// using the neutralized manager meanwhile; a failed load changes nothing.
    private func scheduleUnboostedReplacement(for old: UnifiedAsrManager) {
        guard replacementTask == nil else { return }
        let boosting = self.boosting
        replacementTask = Task { [weak self] in
            // Only an English Parakeet Unified manager is ever replaced (`commitReplacement`).
            let fresh = UnifiedAsrManager(config: UnifiedConfig(family: .parakeetEnglish))
            do {
                try await fresh.loadModels(to: ParakeetManager.modelsDirectory)
            } catch {
                AppLog.dictation.error(
                    "[ParakeetVocab] unboosted replacement failed to load: \(error.localizedDescription)"
                )
                await self?.finishReplacement()
                return
            }
            // Under the coordinator lock no configuration can change `old`, so
            // its neutral state read here still holds at commit time. The
            // commit itself is one synchronous actor step that rechecks the
            // backend; backend loads don't take this lock.
            guard let provider = self else { return }
            let swapped = await boosting.exclusive { () -> Bool in
                let oldIsNeutral = await boosting.configuredTerms(of: old) == []
                return await provider.commitReplacement(old: old, fresh: fresh, oldIsNeutral: oldIsNeutral)
            }
            AppLog.dictation.log("[ParakeetVocab] unboosted replacement swapped=\(swapped)")
            await provider.finishReplacement()
        }
    }

    private func finishReplacement() {
        replacementTask = nil
    }

    /// Install `fresh` in place of `old` only if, at this exact moment, `old`
    /// is still the resident Unified manager, Unified is the active backend,
    /// no backend load is in flight, `old` is neutralized and boosting is
    /// still off. Synchronous: nothing can interleave between the checks and
    /// the assignment.
    func commitReplacement(
        old: UnifiedAsrManager,
        fresh: UnifiedAsrManager,
        oldIsNeutral: Bool
    ) -> Bool {
        guard oldIsNeutral,
              loadTask == nil,
              loadedKind == .unified,
              unifiedManager === old,
              asrManager == nil,
              currentTermsToBoost().isEmpty else { return false }
        unifiedManager = fresh
        return true
    }

    // MARK: - Test support

    /// Install a Unified manager as the active backend without loading models.
    func installUnifiedForTesting(_ manager: UnifiedAsrManager?) {
        unifiedManager = manager
        loadedKind = manager == nil ? nil : .unified
    }

    /// Mimic `performModelLoad(kind: .ultra)`'s effect on Unified state.
    func simulateSwitchToUltraForTesting() {
        unifiedManager = nil
        loadedKind = .ultra
    }

    var residentUnifiedManagerForTesting: UnifiedAsrManager? { unifiedManager }

    func ensureModelsLoadedForTesting(_ kind: ParakeetModelKind) async throws {
        try await ensureModelsLoaded(kind: kind)
    }

    var loadedKindForTesting: ParakeetModelKind? { loadedKind }
    var liveDictationActiveForTesting: Bool { liveTask != nil }

    func effectiveKindForTesting(_ settings: TranscriptionSettings?) -> ParakeetModelKind {
        effectiveKind(for: settings)
    }


    /// Parakeet Unified offline-batch path: hand the recording to the
    /// FastConformer-RNNT manager via an `AVAudioPCMBuffer` (it resamples to
    /// 16 kHz mono itself and handles long-form windowing). We deliberately use
    /// the buffer API rather than a hand-rolled Float decode, which proved
    /// fragile (threw `_GenericObjCError`) on real recordings.
    private func transcribeUnified(mgr: UnifiedAsrManager, fileURL: URL) async throws -> String {
        AppLog.dictation.log("[Parakeet] Unified ASR begin file=\(fileURL.lastPathComponent)")
        let buffer: AVAudioPCMBuffer
        if padsInput {
            guard let padded = try ParakeetInputPadding.paddedBuffer(contentsOf: fileURL) else {
                AppLog.dictation.log("[Parakeet] Unified: empty/invalid audio file")
                return ""
            }
            buffer = padded
        } else {
            let file = try AVAudioFile(forReading: fileURL)
            let frameCount = AVAudioFrameCount(file.length)
            guard frameCount > 0,
                  let unpadded = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                log.notice("[Parakeet] Unified: empty/invalid audio file frames=\(file.length, privacy: .public)")
                AppLog.dictation.log("[Parakeet] Unified: empty/invalid audio file")
                return ""
            }
            try file.read(into: unpadded)
            buffer = unpadded
        }
        let result: String
        do {
            result = try await mgr.transcribe(buffer)
        } catch {
            let ns = error as NSError
            log.notice("[Parakeet] Unified transcribe error=\(ns.localizedDescription, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
            AppLog.dictation.error("[Parakeet] Unified transcribe error domain=\(ns.domain) code=\(ns.code) userInfo=\(ns.userInfo)")
            throw error
        }
        let preview = result.prefix(120)
        log.notice("[Parakeet] Unified result length=\(result.count, privacy: .public) preview=\(String(preview), privacy: .public)")
        AppLog.dictation.log("[Parakeet] Unified result length=\(result.count) preview=\(String(preview))")
        scheduleIdleUnload()
        return result
    }

    private func transcribeTdt(mgr: AsrManager, fileURL: URL, settings: TranscriptionSettings) async throws -> String {
        
        // Raw mode: VoiceInk-style minimal processing path
        if rawMode {
            AppLog.dictation.log("[Parakeet] Raw mode enabled - using VoiceInk-style minimal processing")
            return try await transcribeRawMode(mgr: mgr, fileURL: fileURL)
        }

        AppLog.dictation.log("[Parakeet] ASR begin file=\(fileURL.lastPathComponent)")
        let result: ASRResult
        do {
            let decoderLayers = await mgr.decoderLayerCount
            var decoderState = TdtDecoderState.make(decoderLayers: decoderLayers)
            let language = Self.fluidLanguage(for: settings.language)
            if padsInput, let padded = try ParakeetInputPadding.paddedBuffer(contentsOf: fileURL) {
                result = try await mgr.transcribe(padded, decoderState: &decoderState, language: language)
            } else {
                result = try await mgr.transcribe(fileURL, decoderState: &decoderState, language: language)
            }
        } catch {
            let ns = error as NSError
            log.notice("[Parakeet] mgr.transcribe error=\(ns.localizedDescription, privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public) userInfo=\(String(describing: ns.userInfo), privacy: .public)")
            AppLog.dictation.error("[Parakeet] transcribe error domain=\(ns.domain) code=\(ns.code) userInfo=\(ns.userInfo)")
            throw error
        }
        AppLog.dictation.log("[Parakeet] ASR done")
        let preview = result.text.prefix(120)
        log.notice("[Parakeet] result length=\(result.text.count, privacy: .public) preview=\(String(preview), privacy: .public)")
        AppLog.dictation.log("[Parakeet] result length=\(result.text.count) preview=\(String(preview))")
        // Keep models warm for subsequent transcriptions to avoid re-initialization errors
        let text = result.text
        scheduleIdleUnload()
        return text
    }

    private static func fluidLanguage(for code: String?) -> Language? {
        guard let code else { return nil }
        let normalized = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty, normalized != "auto" else { return nil }
        let primary = normalized.split(separator: "-").first.map(String.init) ?? normalized
        return Language(rawValue: primary)
    }

    // Determine preferred Parakeet model from settings or user defaults
    private func preferredKind(for settings: TranscriptionSettings? = nil) -> ParakeetModelKind {
        if let model = settings?.model {
            if let kind = ParakeetModelKind(modelIdentifier: model) { return kind }
        }
        return selectedModel()
    }

    private static func stats(samples: [Float]) -> (meanAbs: Double, peak: Double) {
        guard !samples.isEmpty else { return (0, 0) }
        var sum: Double = 0
        var peak: Double = 0
        for s in samples {
            let a = abs(Double(s))
            sum += a
            if a > peak { peak = a }
        }
        return (sum / Double(samples.count), peak)
    }

    // MARK: - Raw Mode (VoiceInk-style)
    
    /// Raw mode transcription: minimal processing like VoiceInk reference implementation
    /// - No preprocessing (no high-pass, no pre-emphasis, no RMS normalization)
    /// - No source hint parameter
    /// - Idle timeout (60s) instead of immediate cleanup (preserves rapid transcription support)
    /// - Simple WAV decoding starting at byte 44
    private func transcribeRawMode(mgr: AsrManager, fileURL: URL) async throws -> String {
        // Simple WAV decoding (VoiceInk-style)
        AppLog.dictation.log("[Parakeet] Raw mode: decoding audio")
        guard let samples = Self.decodeAudioRaw(url: fileURL) else {
            throw NSError(domain: "Parakeet", code: -1, userInfo: [NSLocalizedDescriptionKey: "Raw mode: Failed to decode WAV audio"])
        }
        
        let stats = Self.stats(samples: samples)
        log.notice("[Parakeet] Raw mode samples=\(samples.count, privacy: .public) meanAbs=\(stats.meanAbs, format: .fixed(precision: 4)) peak=\(stats.peak, format: .fixed(precision: 4))")
        AppLog.dictation.log("[Parakeet] Raw mode: samples=\(samples.count) meanAbs=\(String(format: "%.4f", stats.meanAbs)) peak=\(String(format: "%.4f", stats.peak))")
        
        // Dictation pads like the other paths: max(n, 1.5 s) + 400 ms of trailing silence.
        if padsInput {
            let padded = ParakeetInputPadding.paddedSampleCount(forModelSamples: samples.count)
            if stats.meanAbs < 0.002 && stats.peak < 0.01 {
                throw NSError(domain: "Parakeet", code: -1002, userInfo: [NSLocalizedDescriptionKey: "Audio appears near-silent; check microphone and input gain"])
            }
            let result = try await transcribeRawSamples(
                mgr: mgr,
                samples: samples + [Float](repeating: 0, count: padded - samples.count)
            )
            scheduleIdleUnload()
            return result
        }

        // Validate audio
        if samples.count < 16_000 {
            throw NSError(domain: "Parakeet", code: -1001, userInfo: [NSLocalizedDescriptionKey: "Audio too short for ASR (need >= 1s)"])
        }
        if stats.meanAbs < 0.002 && stats.peak < 0.01 {
            throw NSError(domain: "Parakeet", code: -1002, userInfo: [NSLocalizedDescriptionKey: "Audio appears near-silent; check microphone and input gain"])
        }
        
        // Raw mode always keeps the full capture; skip VAD entirely so long-form dictations stay intact
        var finalSamples = samples
        let audioDurationSeconds = Double(samples.count) / 16_000.0
        AppLog.dictation.log("[Parakeet] Raw mode: skipping VAD (duration: \(String(format: "%.1f", audioDurationSeconds))s)")
        
        if finalSamples.count + 16_000 <= 240_000 {
            finalSamples += [Float](repeating: 0, count: 16_000)
        }

        let text = try await transcribeRawSamples(mgr: mgr, samples: finalSamples)

        // Schedule idle unload instead of immediate cleanup
        // Immediate cleanup breaks subsequent transcriptions by de-initializing the manager
        // The idle timeout (60s) provides the same benefits without breaking rapid-fire transcriptions
        AppLog.dictation.log("[Parakeet] Raw mode: scheduling idle unload (\(Int(self.idleSeconds))s)")
        scheduleIdleUnload()

        return text
    }

    private func transcribeRawSamples(mgr: AsrManager, samples: [Float]) async throws -> String {
        // Transcribe without source hint (VoiceInk-style for this pinned API)
        AppLog.dictation.log("[Parakeet] Raw mode: transcribing (no source hint)")
        let result: ASRResult
        do {
            let decoderLayers = await mgr.decoderLayerCount
            var decoderState = TdtDecoderState.make(decoderLayers: decoderLayers)
            result = try await mgr.transcribe(samples, decoderState: &decoderState)
        } catch {
            let ns = error as NSError
            log.notice("[Parakeet] Raw mode transcribe error=\(ns.localizedDescription, privacy: .public)")
            AppLog.dictation.error("[Parakeet] Raw mode error: \(ns.localizedDescription)")
            throw error
        }
        
        let preview = result.text.prefix(120)
        log.notice("[Parakeet] Raw mode result length=\(result.text.count, privacy: .public) preview=\(String(preview), privacy: .public)")
        AppLog.dictation.log("[Parakeet] Raw mode: result length=\(result.text.count) preview=\(String(preview))")
        return result.text
    }
    
    /// Simple WAV decoder for raw mode (VoiceInk-style)
    /// Reads from byte 44 onwards, converts Int16 to Float32
    private static func decodeAudioRaw(url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard data.count >= 44 else { return nil }
        
        // Basic WAV validation
        guard data[0...3] == Data([82, 73, 70, 70]) else { return nil }  // "RIFF"
        guard data[8...11] == Data([87, 65, 86, 69]) else { return nil }  // "WAVE"
        
        // Simple conversion: skip header, convert Int16 → Float32
        let samples: [Float] = stride(from: 44, to: data.count, by: 2).compactMap { offset in
            guard offset + 1 < data.count else { return nil }
            let bytes = data[offset..<offset + 2]
            let short = bytes.withUnsafeBytes { $0.load(as: Int16.self).littleEndian }
            let float = Float(short) / 32767.0
            return max(-1.0, min(float, 1.0))  // Clamp to [-1, 1]
        }
        
        return samples.isEmpty ? nil : samples
    }
}
#else
actor ParakeetTranscriptionProvider: TranscriptionProvider {
    enum Residency: Sendable, Equatable {
        case idleUnload(TimeInterval)
        case whileSelected
    }
    init(
        modelsDirectory: URL? = nil,
        waitsForVocabularyModel: Bool = false,
        residency: Residency = .idleUnload(300),
        padsInput: Bool = false
    ) {}
    func isResident(for settings: TranscriptionSettings? = nil) -> Bool { false }
    func setRuntimeObserver(_ observer: (@Sendable (ParakeetRuntimeSnapshot) -> Void)?) {}
    func setSelected(_ selected: Bool) async {}
    func handleMemoryPressure() async {}
    func setOnLivePreview(_ callback: (@Sendable (String) -> Void)?) {}
    func beginLiveStream(settings: TranscriptionSettings) -> Bool { false }
    nonisolated func enqueuePCM16(_ data: Data) {}
    func endLiveStream() async throws -> String { "" }
    func abortLiveStream() {}
    func endLiveDictation() async {}
    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
        throw ProviderError.notImplemented
    }
}
#endif
