import Foundation
#if canImport(FluidAudio)
import FluidAudio
#endif

/// User-selectable on-device Parakeet model.
///
/// The choice is persisted under the `parakeet.version` UserDefaults key and read
/// by both `ParakeetTranscriptionProvider` (which model to load/run) and the
/// settings UI (which model to download / show status for). Dictation only:
/// meetings always run Parakeet Unified streaming.
enum ParakeetModelKind: String, CaseIterable, Identifiable {
    /// Underdog Bark 3.0 Clean (Conway Research): a post-training of Parakeet
    /// TDT 0.6B v3 for English that drops fillers, false starts and repeated
    /// words. Loaded via FluidAudio's `AsrManager` (`AsrModelVersion.bark3Clean`),
    /// like Ultra. Its raw output needs `BarkTranscriptCleanup`. The default for
    /// new installs.
    case barkClean = "bark-clean"
    /// Parakeet Unified 0.6B. English-only, with punctuation/capitalization
    /// natively. Loaded via FluidAudio's `UnifiedAsrManager` (offline batch).
    /// The default before Bark Clean, so existing installs keep it.
    case unified
    /// Parakeet Ultra: moondream's post-training of Parakeet TDT 0.6B v3. Same
    /// 25 European languages and decode contract as v3, more accurate on every
    /// published benchmark. Loaded via FluidAudio's `AsrManager`
    /// (`AsrModelVersion.ultra`). Replaced the plain v3 option; a stored `"v3"`
    /// reads as `.ultra`.
    case ultra
    /// NVIDIA Nemotron Unified ASR 0.6B (`nemotron-labs-unified-asr-0.6b`): the multilingual
    /// sibling of Parakeet Unified. 25 European languages with punctuation and capitalization,
    /// language detected automatically. Loaded via FluidAudio's `UnifiedAsrManager` with the
    /// `nemotronMultilingual` family. Opt-in: downloads only when chosen.
    case nemotronUnified = "nemotron-unified"
    /// Parakeet Unified 0.6B streamed while the user speaks: live text in the transcript overlay,
    /// settled once when the recording stops. FluidAudio's `StreamingUnifiedAsrManager` with its
    /// default 2.08 s tier, whose encoder meetings already use; decoder, joint and vocab are
    /// shared with Unified in the same folder. Opt-in: downloads only when chosen.
    case unifiedLive = "unified-live"

    /// The `parakeet.version` UserDefaults key. Unchanged from when v3 was the
    /// multilingual option, so existing selections carry over.
    static let defaultsKey = "parakeet.version"

    /// What an unset `parakeet.version` means on a new install. Existing installs
    /// that never set it resolve to their old default (`.unified`) instead, which
    /// `ParakeetModelDefaults` pins in a separate, unsynced key on the first launch
    /// of the version that introduced Bark Clean.
    static let newInstallDefault: ParakeetModelKind = .barkClean

    /// The default before Bark Clean.
    static let legacyDefault: ParakeetModelKind = .unified

    var id: String { rawValue }

    /// Resolve a stored `parakeet.version` value. Unset means the new-install
    /// default (Bark Clean). `"ultra"` and the retired `"v3"` select Ultra;
    /// `"unified"`, the retired `"v2"` and unknown values select Unified, as
    /// they always have.
    init(storedValue: String?) {
        guard let storedValue else {
            self = Self.newInstallDefault
            return
        }
        switch storedValue.lowercased() {
        case "bark-clean": self = .barkClean
        case "ultra", "v3": self = .ultra
        case "nemotron-unified": self = .nemotronUnified
        case "unified-live": self = .unifiedLive
        default: self = .unified
        }
    }

    /// The model a transcription model id names (`"parakeet-unified"`, `"parakeet-bark-clean"`,
    /// the retired `"parakeet-v3"`), or nil for an id that names none (`"parakeet-local"`: use
    /// the selection).
    init?(modelIdentifier: String) {
        let model = modelIdentifier.lowercased()
        if model.contains("nemotron") {
            // Checked before "unified", which its id also contains.
            self = .nemotronUnified
        } else if model.contains("unified-live") {
            // Checked before "unified", which its id also contains.
            self = .unifiedLive
        } else if model.contains("bark") {
            self = .barkClean
        } else if model.contains("unified") {
            self = .unified
        } else if model.contains("ultra") || model.contains("v3") || model.contains("v2") {
            // v3 and v2 retired -> Ultra, the multilingual TDT successor
            self = .ultra
        } else {
            return nil
        }
    }

    /// Downloaded models that stand in, in order, for a Bark Clean that is not downloaded.
    static let barkCleanFallbackOrder: [ParakeetModelKind] = [.unified, .ultra]

    /// The model a dictation that asked for `requested` actually runs. Bark Clean that is
    /// neither resident nor downloaded runs the first downloaded fallback; with none downloaded
    /// it stays Bark Clean and downloads on demand. Shared by the provider and Settings so the
    /// status never disagrees with what runs.
    static func effective(
        requested: ParakeetModelKind,
        barkCleanResident: Bool,
        isInstalled: (ParakeetModelKind) -> Bool
    ) -> ParakeetModelKind {
        guard requested == .barkClean, !barkCleanResident, !isInstalled(.barkClean) else {
            return requested
        }
        return barkCleanFallbackOrder.first(where: isInstalled) ?? requested
    }

    /// The transcription model id that names this model (`parakeet-bark-clean`,
    /// `parakeet-unified`, `parakeet-ultra`). A dictation's configuration carries it instead of
    /// `parakeet-local`, so a model change mid-recording applies to the next dictation.
    var transcriptionModelIdentifier: String { "parakeet-\(rawValue)" }

    /// A Parakeet transcription model id resolved to a concrete model: an id that already names
    /// one (a prompt override) is kept; `parakeet-local` becomes the selected model's id.
    static func sessionModelIdentifier(
        for model: String,
        selected: @autoclosure () -> ParakeetModelKind = ParakeetModelKind.selected
    ) -> String {
        if ParakeetModelKind(modelIdentifier: model) != nil { return model }
        return selected().transcriptionModelIdentifier
    }

    /// Name in the Settings transcription picker.
    var pickerName: String {
        switch self {
        case .barkClean: return "Bark Clean (On-device, English)"
        case .unified: return "Parakeet Unified (On-device, English)"
        case .ultra: return "Parakeet Ultra (On-device, multilingual)"
        case .nemotronUnified: return "Nemotron Unified (On-device, multilingual)"
        case .unifiedLive: return "Parakeet Unified Live (On-device, English)"
        }
    }

    /// Short name for status lines.
    var shortName: String {
        switch self {
        case .barkClean: return "Bark Clean"
        case .unified: return "Parakeet Unified"
        case .ultra: return "Parakeet Ultra"
        case .nemotronUnified: return "Nemotron Unified"
        case .unifiedLive: return "Parakeet Unified Live"
        }
    }

    var displayName: String {
        switch self {
        case .barkClean: return "Clean English (Bark Clean)"
        case .unified: return "English (Unified)"
        case .ultra: return "Multilingual (Ultra)"
        case .nemotronUnified: return "Multilingual (Nemotron Unified)"
        case .unifiedLive: return "English, live text (Unified Live)"
        }
    }

    var detail: String {
        switch self {
        case .barkClean:
            return "Underdog Bark 3.0 Clean. English only. Removes ums, false starts and "
                + "repeated words as you dictate. Recommended for dictation."
        case .unified:
            return "Parakeet Unified. English only, with automatic punctuation and "
                + "capitalization. Keeps every word you say."
        case .ultra:
            return "Parakeet Ultra. 25 European languages. More accurate than Parakeet v3 "
                + "at the same speed."
        case .nemotronUnified:
            return "NVIDIA Nemotron Unified. 25 European languages with automatic punctuation "
                + "and capitalization; detects the language as you speak."
        case .unifiedLive:
            return "Parakeet Unified with live text while you speak, so long dictations finish "
                + "as you stop. English only. No vocabulary boosting."
        }
    }

    /// Approximate download size of the dictation model files.
    var approximateDownloadSize: String {
        switch self {
        case .barkClean: return "About 460 MB"
        case .unified: return "About 600 MB"
        case .ultra: return "About 630 MB"
        case .nemotronUnified: return "About 630 MB"
        case .unifiedLive: return "About 610 MB"
        }
    }

    /// Model credit shown in Settings (CC-BY-4.0 attribution), or nil.
    var credit: ParakeetModelCredit? {
        switch self {
        case .barkClean: return .barkClean
        case .unified, .ultra, .nemotronUnified, .unifiedLive: return nil
        }
    }

    /// Bark Clean and Unified only transcribe English.
    var isEnglishOnly: Bool {
        switch self {
        case .barkClean, .unified, .unifiedLive: return true
        case .ultra, .nemotronUnified: return false
        }
    }

    /// FluidAudio's TDT model version for the `AsrManager` backends; nil for Unified.
    #if canImport(FluidAudio)
    var tdtVersion: AsrModelVersion? {
        switch self {
        case .barkClean: return .bark3Clean
        case .ultra: return .ultra
        case .unified, .nemotronUnified, .unifiedLive: return nil
        }
    }
    #endif

    /// Whether the model has a live (streaming) decoder in this app: Unified through
    /// `StreamingUnifiedAsrManager` (meetings, and dictation as Unified Live). Dictation streams
    /// only when Unified Live itself is selected; no other selection ever runs it.
    var supportsLiveStreaming: Bool {
        switch self {
        case .unified, .unifiedLive: return true
        case .barkClean, .ultra, .nemotronUnified: return false
        }
    }

    /// Unified and Nemotron Unified both run on FluidAudio's `UnifiedAsrManager` (Unified Live
    /// runs on `StreamingUnifiedAsrManager` instead).
    var usesUnifiedBackend: Bool {
        switch self {
        case .unified, .nemotronUnified: return true
        case .barkClean, .ultra, .unifiedLive: return false
        }
    }

    /// FluidAudio's model family for the `UnifiedAsrManager` backends; nil for the TDT models.
    /// Nemotron runs with automatic language detection.
    #if canImport(FluidAudio)
    var unifiedFamily: UnifiedModelFamily? {
        switch self {
        case .unified: return .parakeetEnglish
        case .nemotronUnified: return .nemotronMultilingual(.auto)
        case .barkClean, .ultra, .unifiedLive: return nil
        }
    }
    #endif

    /// On-disk model folder under `FluidAudio/Models`, matching FluidAudio's
    /// `Repo.folderName`. As of 0.18.0 Unified and Ultra have no explicit
    /// `folderName` case, so both hit the default branch which strips the
    /// `-coreml` suffix from the repo slug; Bark Clean has an explicit case for
    /// its subfolder of `bark-3.0-coreml`, and Nemotron Unified for the `coreml/`
    /// subfolder of its repo. A unit test pins these against
    /// `Repo.folderName`.
    var folderName: String {
        switch self {
        case .barkClean: return "bark-3.0-clean"
        case .unified, .unifiedLive: return "parakeet-unified-en-0.6b"
        case .ultra: return "parakeet-ultra"
        case .nemotronUnified: return "nemotron-labs-unified-asr/coreml"
        }
    }

    /// Files that must exist in `folderName` for the model to count as
    /// downloaded, taken from FluidAudio's own lists. Unified offline ships no
    /// CoreML preprocessor since 0.15.6 (mel runs in Swift); the v3 family
    /// (Ultra, Bark Clean) still does.
    var requiredFiles: [String] {
        #if canImport(FluidAudio)
        switch self {
        case .unified:
            return ModelNames.ParakeetUnified.requiredModels(variant: "offline").sorted()
        case .unifiedLive:
            return ModelNames.ParakeetUnified.requiredModels(variant: nil)
                .union([ModelNames.ParakeetUnified.streamingEncoderInt8File]).sorted()
        case .nemotronUnified:
            return ModelNames.NemotronUnified.requiredModels(variant: "offline").sorted()
        case .ultra, .barkClean:
            return ModelNames.ASR.requiredModelsV3().sorted() + [ModelNames.ASR.vocabularyFile]
        }
        #else
        return []
        #endif
    }

    /// Currently selected model, read fresh from UserDefaults. Shares
    /// `resolved(stored:defaults:)` with the settings picker so both always agree.
    static var selected: ParakeetModelKind {
        resolved(stored: AppConfig.defaults.string(forKey: defaultsKey))
    }

    /// The model a `parakeet.version` value selects on this Mac: the stored value, else the
    /// default pinned for an existing install, else the new-install default.
    static func resolved(stored: String?, defaults: UserDefaults = AppConfig.defaults) -> ParakeetModelKind {
        ParakeetModelKind(storedValue: stored ?? ParakeetModelDefaults.pinnedDefault(defaults: defaults))
    }
}

enum ParakeetManager {
    /// The Application Support folder model files live under: the real one, or a QA build's
    /// scratch stand-in, so QA never discovers, downloads into or loads the shared models.
    static var applicationSupportBase: URL? {
        if let qa = AppConfig.qaApplicationSupport { return qa }
        return try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
    }

    // Preferred location to place/download models
    static var modelsDirectory: URL {
        let fm = FileManager.default
        if let qa = AppConfig.qaApplicationSupport {
            let dir = qa.appendingPathComponent("FluidAudio/Models", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        do {
            let appSupport = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            return appSupport.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        } catch {
            AppLog.dictation.error("Failed to access Application Support directory for Parakeet models: \(error.localizedDescription)")
            let fallbackBase = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let fallbackDir = fallbackBase.appendingPathComponent("FluidAudio/Models", isDirectory: true)
            do {
                try fm.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
            } catch {
                AppLog.dictation.error("Failed to create fallback Parakeet models directory: \(error.localizedDescription)")
            }
            return fallbackDir
        }
    }

    // Detect existing installs that may have landed in a different folder
    static var effectiveModelsDirectory: URL {
        if let found = discoverInstalledModelDirectory() { return found }
        return modelsDirectory
    }

    static var isLinked: Bool {
        #if canImport(FluidAudio)
        return true
        #else
        return false
        #endif
    }

    static func modelsPresent() -> Bool {
        guard let dir = discoverInstalledModelDirectory() else { return false }
        return validateModels(at: dir).ok
    }

    // MARK: - Per-model helpers

    /// Canonical install directory for a given model under `FluidAudio/Models`.
    static func modelDirectory(for kind: ParakeetModelKind) -> URL {
        modelsDirectory.appendingPathComponent(kind.folderName, isDirectory: true)
    }

    /// Whether the given model is downloaded. Every selectable model is only ever
    /// placed canonically by FluidAudio, so no legacy discovery applies.
    static func modelsPresent(for kind: ParakeetModelKind) -> Bool {
        missingFiles(kind.requiredFiles, in: modelDirectory(for: kind)).isEmpty
    }

    #if canImport(FluidAudio)
    /// Fetches the Unified Live files that are missing: the streaming encoder and the files it
    /// shares with Unified. A plain download, never run because a load failed, so a model that
    /// fails to load stays on disk for Retry to load again.
    static func downloadUnifiedLive(progress: ProgressHandler?) async throws {
        try await ModelHub.download(
            .parakeetUnified,
            to: modelsDirectory,
            additionalModelNames: [ModelNames.ParakeetUnified.streamingEncoderInt8File],
            progressHandler: progress
        )
    }
    #endif

    /// Directory to point Finder at for the given model: the model folder once
    /// it exists, otherwise the models root.
    static func effectiveModelsDirectory(for kind: ParakeetModelKind) -> URL {
        let canonical = modelDirectory(for: kind)
        if FileManager.default.fileExists(atPath: canonical.path) { return canonical }
        return modelsDirectory
    }

    /// Required file names that are absent from `dir`. An empty `required` list
    /// (framework not linked) counts as missing everything, never as present.
    static func missingFiles(_ required: [String], in dir: URL) -> [String] {
        guard !required.isEmpty else { return ["(unknown required files)"] }
        let fm = FileManager.default
        return required.filter { !fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    // MARK: - Discovery
    private static func discoverInstalledModelDirectory() -> URL? {
        let fm = FileManager.default
        let appSupport = applicationSupportBase
        // Candidates we know about
        var candidates: [URL] = []
        // FluidAudio default cache path and known nested model roots
        if let appSupport {
            let fluidModels = appSupport.appendingPathComponent("FluidAudio/Models", isDirectory: true)
            candidates.append(fluidModels.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml", isDirectory: true))
            candidates.append(fluidModels.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true))
            candidates.append(fluidModels.appendingPathComponent("parakeet-tdt-0.6b", isDirectory: true))
            if let items = try? fm.contentsOfDirectory(at: fluidModels, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for url in items where url.lastPathComponent.lowercased().hasPrefix("parakeet-tdt") {
                    candidates.append(url)
                }
            }
            candidates.append(fluidModels)
        }
        // Legacy paths supported previously
        if let appSupport { candidates.append(appSupport.appendingPathComponent("ParakeetModels", isDirectory: true)) }
        if let appSupport { candidates.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml", isDirectory: true)) }
        if let appSupport { candidates.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true)) }
        if let appSupport { candidates.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b", isDirectory: true)) }
        // Any folder in Application Support that looks like a parakeet model root
        if let appSupport {
            if let items = try? fm.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for url in items {
                    if url.lastPathComponent.lowercased().hasPrefix("parakeet-tdt") { candidates.append(url) }
                }
            }
        }
        // Prefer a candidate that validates as a model root; keep a non-empty
        // fallback only so diagnostics can point at partially downloaded models.
        var firstNonEmpty: URL?
        for dir in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                if let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil), !contents.isEmpty {
                    if validateModels(at: dir).ok { return dir }
                    if firstNonEmpty == nil { firstNonEmpty = dir }
                }
            }
        }
        return firstNonEmpty
    }

    // MARK: - Validation / Diagnostics
    static func inventory(at dir: URL) -> (mlmodelc: [String], others: [String]) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return ([], [])
        }
        var compiledModels: [String] = []
        var others: [String] = []
        for url in items {
            if url.pathExtension == "mlmodelc" || url.lastPathComponent.lowercased().hasSuffix(".mlmodelc") {
                compiledModels.append(url.lastPathComponent)
            } else {
                others.append(url.lastPathComponent)
            }
        }
        return (compiledModels.sorted(), others.sorted())
    }

    static func validateModels(at dir: URL) -> (ok: Bool, missing: [String]) {
        let inv = inventory(at: dir)
        // Current FluidAudio Parakeet packages use Preprocessor.mlmodelc for
        // mel feature extraction. Older builds/logs referred to it as melspectrogram.
        let needed = ["encoder", "decoder", "preprocessor", "joint"]
        let present = Set(inv.mlmodelc.map { $0.lowercased() })
        var missing: [String] = []
        for key in needed {
            if !present.contains(where: { $0.contains(key) }) { missing.append(key) }
        }
        // Vocabulary file may be plain; just warn if not found
        let vocabPresent = (inv.others.contains(where: { $0.lowercased().contains("vocab") }))
        if !vocabPresent { missing.append("vocabulary") }
        return (missing.isEmpty, missing)
    }

    // Remove all known model caches (new + legacy paths) for a clean reset
    static func removeAllModels() {
        let fm = FileManager.default
        let appSupport = applicationSupportBase
        var targets: [URL] = []
        if let appSupport { targets.append(appSupport.appendingPathComponent("FluidAudio/Models", isDirectory: true)) }
        if let appSupport { targets.append(appSupport.appendingPathComponent("ParakeetModels", isDirectory: true)) }
        if let appSupport { targets.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml", isDirectory: true)) }
        if let appSupport { targets.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true)) }
        if let appSupport { targets.append(appSupport.appendingPathComponent("parakeet-tdt-0.6b", isDirectory: true)) }
        if let appSupport, let items = try? fm.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for url in items where url.lastPathComponent.lowercased().hasPrefix("parakeet-tdt") {
                targets.append(url)
            }
        }
        for t in targets { try? fm.removeItem(at: t) }
    }
}
