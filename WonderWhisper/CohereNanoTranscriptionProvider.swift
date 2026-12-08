import Foundation
import OSLog
#if canImport(FluidAudio)
import CoreML
import FluidAudio
#endif

/// What the on-device Cohere Nano runtime has in memory, read by Settings.
struct CohereNanoRuntimeSnapshot: Equatable, Sendable {
  var loaded = false
  var loading = false
  /// The last load failure, cleared by the next successful load.
  var failure: String?
}

/// One loaded Cohere Nano model: transcribes 16 kHz mono samples with an optional language.
struct CohereNanoEngine: Sendable {
  let transcribe: @Sendable (_ samples: [Float], _ language: String?) async throws -> String
}

enum CohereNanoError: LocalizedError {
  case frameworkMissing
  case modelsMissing
  /// Core ML or FluidAudio rejected the files themselves (not a cancellation or a transient error).
  case modelRejected(String)

  var errorDescription: String? {
    switch self {
    case .frameworkMissing: return "Cohere Nano needs FluidAudio, which this build does not include."
    case .modelsMissing:
      return "Cohere Transcribe 2 Nano isn't downloaded yet. Download it in Settings → Transcription."
    case .modelRejected(let reason): return reason
    }
  }
}

/// On-device Cohere Transcribe 2 Nano (450M) through FluidAudio's `CoherePipeline`: an INT8
/// Core ML encoder and FP16 decoder on the Neural Engine. Offline after you stop; no streaming,
/// no vocabulary boosting. Follows the dictation Parakeet model's idle unload: released after
/// "Keep model in memory" without use (never while a dictation or meeting is busy), and loaded
/// again on the next key-down.
actor CohereNanoTranscriptionProvider: TranscriptionProvider {
  static let shared = CohereNanoTranscriptionProvider()
  static let transcriptionModel = "cohere-nano-local"
  static let approximateDownloadSize = "About 515 MB"

  typealias Loader = @Sendable (_ directory: URL) async throws -> CohereNanoEngine

  private let log = Logger(subsystem: AppConfig.bundleIdentifier, category: "CohereNano")
  private let directory: URL
  private let filesPresent: @Sendable (URL) -> Bool
  private let loader: Loader
  private let keepResidentSeconds: @Sendable () -> TimeInterval?
  private let idleSleep: @Sendable (TimeInterval) async -> Void

  private var engine: CohereNanoEngine?
  private var loadTask: Task<CohereNanoEngine, Error>?
  private var failure: String?
  private var busyCheck: (@Sendable () async -> Bool)?
  private var idleUnloadTask: Task<Void, Never>?
  /// Bumped on every restart or cancel of the idle clock, so a stale timer never unloads.
  private var idleToken = 0
  /// Bumped by `unload`, so a load that was in flight is not kept once it finishes.
  private var loadGeneration = 0

  init(
    directory: URL = CohereNanoTranscriptionProvider.modelDirectory,
    filesPresent: @escaping @Sendable (URL) -> Bool = CohereNanoTranscriptionProvider.modelsPresent(in:),
    loader: @escaping Loader = CohereNanoTranscriptionProvider.liveLoader,
    keepResidentSeconds: @escaping @Sendable () -> TimeInterval? = {
      ParakeetKeepInMemory.current().idleSeconds
    },
    idleSleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
  ) {
    self.directory = directory
    self.filesPresent = filesPresent
    self.loader = loader
    self.keepResidentSeconds = keepResidentSeconds
    self.idleSleep = idleSleep
  }

  // MARK: - Files

  static func isCohereNanoModel(_ model: String) -> Bool {
    model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == transcriptionModel
  }

  static var isLinked: Bool {
    #if canImport(FluidAudio)
    return true
    #else
    return false
    #endif
  }

  /// `<FluidAudio models>/cohere-transcribe-2.0-nano/q8`, beside the Parakeet models.
  static var modelDirectory: URL {
    ParakeetManager.modelsDirectory
      .appendingPathComponent("cohere-transcribe-2.0-nano/q8", isDirectory: true)
  }

  static let requiredFiles = [
    "cohere_encoder.mlmodelc", "cohere_decoder_cache_external_v3.mlmodelc", "vocab.json"
  ]

  /// Inside each compiled bundle. Real weights are 168 MB (decoder) and 360 MB (encoder), so a
  /// smaller weight file is a stub or a partial copy. File sizes only: no hashing on launch.
  static let requiredBundleFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]
  static let minimumWeightBytes = 100_000_000

  nonisolated static func modelsPresent(in directory: URL = modelDirectory) -> Bool {
    func size(_ path: String) -> Int {
      let attributes = try? FileManager.default
        .attributesOfItem(atPath: directory.appendingPathComponent(path).path)
      return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }
    guard size("vocab.json") > 0 else { return false }
    for bundle in requiredFiles where bundle.hasSuffix(".mlmodelc") {
      if requiredBundleFiles.contains(where: { size("\(bundle)/\($0)") == 0 }) { return false }
      if size("\(bundle)/weights/weight.bin") < minimumWeightBytes { return false }
    }
    return true
  }

  /// Written when Core ML rejects the downloaded files, so the failure (and Retry) survives a
  /// relaunch. Retry moves the folder, marker included, to the Bin and downloads again.
  static let loadFailureMarker = ".load-failed"

  nonisolated static func recordedLoadFailure(in directory: URL = modelDirectory) -> String? {
    let url = directory.appendingPathComponent(loadFailureMarker)
    guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// Fetches the compiled models into the FluidAudio models folder (download only).
  static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
    #if canImport(FluidAudio)
    try await ModelHub.download(
      .cohereTranscribe2NanoCoreml,
      to: ParakeetManager.modelsDirectory,
      progressHandler: { progress($0.fractionCompleted) }
    )
    guard modelsPresent() else {
      throw ProviderError.networkError("Cohere Nano download is incomplete")
    }
    #else
    throw CohereNanoError.frameworkMissing
    #endif
  }

  /// True only for errors that mean the files on disk are bad: Core ML refusing a model,
  /// FluidAudio's own model checks, or an unreadable vocabulary. Cancellation, I/O hiccups such
  /// as EAGAIN and anything else are not, so they never mark a healthy download as broken.
  static func isModelRejection(_ error: Error) -> Bool {
    #if canImport(FluidAudio)
    if error is CohereAsrError { return true }
    #endif
    let ns = error as NSError
    if ns.domain == "com.apple.CoreML" { return true }
    return ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.propertyListReadCorrupt.rawValue
  }

  static let liveLoader: Loader = { directory in
    #if canImport(FluidAudio)
    let models: CoherePipeline.LoadedModels
    do {
      models = try await CoherePipeline.loadModels(
        encoderDir: directory, decoderDir: directory, vocabDir: directory, model: .transcribe2Nano
      )
    } catch where isModelRejection(error) {
      throw CohereNanoError.modelRejected(error.localizedDescription)
    }
    let pipeline = CoherePipeline()
    return CohereNanoEngine { samples, language in
      let result = try await pipeline.transcribeLong(
        audio: samples,
        models: models,
        language: language.flatMap(CohereAsrConfig.Language.init(rawValue:)),
        transcriptMode: .verbatim
      )
      return result.text
    }
    #else
    throw CohereNanoError.frameworkMissing
    #endif
  }

  /// The app's language when Nano knows it, otherwise nil (the model detects it).
  static func language(for code: String?) -> String? {
    let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    #if canImport(FluidAudio)
    return CohereAsrConfig.Language(rawValue: trimmed) == nil ? nil : trimmed
    #else
    return nil
    #endif
  }

  // MARK: - State

  func setBusyCheck(_ check: @escaping @Sendable () async -> Bool) {
    busyCheck = check
  }

  func statusSnapshot() -> CohereNanoRuntimeSnapshot {
    CohereNanoRuntimeSnapshot(
      loaded: engine != nil,
      loading: loadTask != nil,
      failure: failure ?? Self.recordedLoadFailure(in: directory)
    )
  }

  var isLoaded: Bool { engine != nil }

  // MARK: - Load, warm-up and unload

  /// A dictation is starting: cancel a pending unload and load in the background while the user
  /// speaks. Does nothing when the files are not downloaded.
  func warmUp() async {
    cancelIdleUnload()
    guard filesPresent(directory) else { return }
    do {
      _ = try await readyEngine()
      // A key-down that never transcribes (a cancelled dictation) must still unload later.
      scheduleIdleUnload()
    } catch {
      log.error("[CohereNano] warm-up failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  private func readyEngine() async throws -> CohereNanoEngine {
    if let engine { return engine }
    if let loadTask { return try await loadTask.value }
    guard filesPresent(directory) else { throw CohereNanoError.modelsMissing }
    let loader = self.loader
    let directory = self.directory
    let task = Task { try await loader(directory) }
    loadTask = task
    let generation = loadGeneration
    let started = DictationClock.now()
    do {
      let loaded = try await task.value
      // Unloaded while loading (deselected, memory pressure): serve this caller, keep nothing.
      guard generation == loadGeneration else { return loaded }
      loadTask = nil
      engine = loaded
      failure = nil
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.loadFailureMarker))
      let ms = Int((DictationClock.now() - started) * 1000)
      log.notice("[CohereNano] load done loadMs=\(ms, privacy: .public)")
      AppLog.dictation.log("[CohereNano] load done loadMs=\(ms)")
      return loaded
    } catch {
      guard generation == loadGeneration else { throw error }
      loadTask = nil
      failure = error.localizedDescription
      if case CohereNanoError.modelRejected = error {
        // The files on disk were rejected: remember it across relaunches.
        try? Data(error.localizedDescription.utf8)
          .write(to: directory.appendingPathComponent(Self.loadFailureMarker))
      }
      throw error
    }
  }

  /// Retry after a load failure: load the files on disk again before replacing anything.
  /// Returns false when they are rejected again; any other failure is thrown.
  func retryLoad() async throws -> Bool {
    failure = nil
    do {
      _ = try await readyEngine()
      return true
    } catch CohereNanoError.modelRejected {
      return false
    }
  }

  /// Restarts the idle clock under "Keep model in memory" (never unloads when that is Always).
  func scheduleIdleUnload() {
    cancelIdleUnload()
    guard engine != nil, let seconds = keepResidentSeconds() else { return }
    let token = idleToken
    idleUnloadTask = Task { [weak self, idleSleep] in
      await idleSleep(seconds)
      guard !Task.isCancelled else { return }
      await self?.performIdleUnload(after: seconds, token: token)
    }
  }

  private func cancelIdleUnload() {
    idleToken += 1
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
  }

  private func performIdleUnload(after seconds: TimeInterval, token: Int) async {
    guard engine != nil, token == idleToken else { return }
    // Never during a recording, meeting or transcription: wait another idle period.
    if let busyCheck, await busyCheck() {
      if token == idleToken { scheduleIdleUnload() }
      return
    }
    // A warm-up or transcription restarted the clock while the busy check ran.
    guard token == idleToken else { return }
    unload(reason: "idle timeout \(Int(seconds))s")
  }

  /// Releases the model now (idle timeout, or another engine was chosen).
  func unload(reason: String) {
    cancelIdleUnload()
    if loadTask != nil {
      loadGeneration += 1
      loadTask = nil
    }
    guard engine != nil else { return }
    engine = nil
    log.notice("[CohereNano] unload reason=\(reason, privacy: .public)")
    AppLog.dictation.log("[CohereNano] unload reason=\(reason)")
  }

  // MARK: - Transcription

  func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
    cancelIdleUnload()
    defer { scheduleIdleUnload() }
    let samples = try QwenAudioDecoder.decode16kMonoFloat(from: fileURL)
    guard !samples.isEmpty else { return "" }
    let engine = try await readyEngine()
    let language = Self.language(for: settings.language)
    let started = DictationClock.now()
    let text = try await engine.transcribe(samples, language)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let ms = Int((DictationClock.now() - started) * 1000)
    AppLog.dictation.log(
      "[CohereNano] transcribe samples=\(samples.count) language=\(language ?? "auto") ms=\(ms) chars=\(text.count)"
    )
    return text
  }
}
