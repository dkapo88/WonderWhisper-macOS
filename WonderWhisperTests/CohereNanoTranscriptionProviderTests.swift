import Foundation
import Testing
@testable import WonderWhisper

/// On-device Cohere Nano: the same idle unload as the dictation Parakeet model, loading on
/// key-down, and a clear error when not downloaded. A fake loader and clock stand in for Core ML
/// and the idle wait; nothing touches the real model folder.
struct CohereNanoTranscriptionProviderTests {
  actor FakeClock {
    private(set) var requested: [TimeInterval] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ seconds: TimeInterval) async {
      requested.append(seconds)
      await withCheckedContinuation { waiters.append($0) }
    }

    func elapse() {
      waiters.forEach { $0.resume() }
      waiters = []
    }
  }

  actor Recorder {
    private(set) var loads = 0
    private(set) var languages: [String?] = []
    var busy = false

    func setBusy(_ value: Bool) { busy = value }
    func noteLoad() { loads += 1 }
    func noteLanguage(_ language: String?) { languages.append(language) }
  }

  private static let scratch = FileManager.default.temporaryDirectory
    .appendingPathComponent("ww-cohere-nano-\(UUID().uuidString)", isDirectory: true)

  private func makeProvider(
    keep: TimeInterval?,
    clock: FakeClock,
    recorder: Recorder,
    present: Bool = true
  ) async -> CohereNanoTranscriptionProvider {
    let provider = CohereNanoTranscriptionProvider(
      directory: Self.scratch,
      filesPresent: { _ in present },
      loader: { _ in
        await recorder.noteLoad()
        return CohereNanoEngine { _, language in
          await recorder.noteLanguage(language)
          return "  Send the roadmap to Priya.  "
        }
      },
      keepResidentSeconds: { keep },
      idleSleep: { seconds in await clock.sleep(seconds) }
    )
    await provider.setBusyCheck { await recorder.busy }
    return provider
  }

  private func waitUntil(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<2_000 where !(await condition()) {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  private func makeWAV() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nano-\(UUID().uuidString).wav")
    var samples = Data()
    for i in 0..<16_000 {
      var value = Int16(sin(Double(i) * 0.05) * 4_000).littleEndian
      samples.append(Data(bytes: &value, count: 2))
    }
    var header = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 2)) }
    header.append(Data("RIFF".utf8)); u32(UInt32(36 + samples.count)); header.append(Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
    header.append(Data("data".utf8)); u32(UInt32(samples.count))
    try (header + samples).write(to: url)
    return url
  }

  private func settings(language: String?) -> TranscriptionSettings {
    TranscriptionSettings(
      endpoint: URL(string: "https://localhost")!,
      model: CohereNanoTranscriptionProvider.transcriptionModel,
      language: language
    )
  }

  @Test func engineIsOnDeviceAndMapsToItsOwnModel() {
    #expect(SimpleVoiceEngine.cohereNanoLocal.transcriptionModel == "cohere-nano-local")
    #expect(!SimpleVoiceEngine.cohereNanoLocal.showsLiveTranscript)
    #expect(TranscriptionChoice.engine(.cohereNanoLocal).localModel == .cohereNano)
    #expect(CohereNanoTranscriptionProvider.isCohereNanoModel(" Cohere-Nano-Local "))
    #expect(!CohereNanoTranscriptionProvider.isCohereNanoModel("parakeet-local"))
    #expect(CohereNanoTranscriptionProvider.modelDirectory.path.hasSuffix("cohere-transcribe-2.0-nano/q8"))
    #expect(CohereNanoTranscriptionProvider.language(for: "de") == "de")
    #expect(CohereNanoTranscriptionProvider.language(for: "auto") == nil)
    #expect(CohereNanoTranscriptionProvider.language(for: "ms") == nil, "Malay: let the model detect")
  }

  @Test func transcribesWithTheAppLanguageAndLoadsOnce() async throws {
    let wav = try makeWAV()
    defer { try? FileManager.default.removeItem(at: wav) }
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: nil, clock: clock, recorder: recorder)

    let first = try await provider.transcribe(fileURL: wav, settings: settings(language: "en"))
    let second = try await provider.transcribe(fileURL: wav, settings: settings(language: "auto"))

    #expect(first == "Send the roadmap to Priya.")
    #expect(second == first)
    #expect(await recorder.loads == 1)
    #expect(await recorder.languages == ["en", nil])
    #expect(await provider.statusSnapshot() == CohereNanoRuntimeSnapshot(loaded: true))
    #expect(await clock.requested.isEmpty, "Always never schedules an unload")
  }

  @Test func notDownloadedThrowsAClearErrorAndWarmUpDoesNothing() async throws {
    let wav = try makeWAV()
    defer { try? FileManager.default.removeItem(at: wav) }
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: FakeClock(), recorder: recorder, present: false)

    await provider.warmUp()
    #expect(await recorder.loads == 0)
    await #expect(throws: CohereNanoError.self) {
      _ = try await provider.transcribe(fileURL: wav, settings: settings(language: "en"))
    }
    #expect(await !provider.isLoaded)
  }

  @Test func unloadsAfterTheKeepTimeAndTheNextKeyDownLoadsAgain() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)

    await provider.warmUp()
    #expect(await provider.isLoaded)
    await waitUntil { await clock.requested.contains(120) }
    await clock.elapse()
    await waitUntil { await !provider.isLoaded }
    #expect(await !provider.isLoaded)

    await provider.warmUp()
    #expect(await provider.isLoaded)
    #expect(await recorder.loads == 2)
  }

  @Test func busyAppPostponesTheUnload() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)
    await recorder.setBusy(true)

    await provider.warmUp()
    await waitUntil { await clock.requested.count == 1 }
    await clock.elapse()
    // Busy: it waits another full period instead of unloading.
    await waitUntil { await clock.requested.count == 2 }
    #expect(await provider.isLoaded)

    await recorder.setBusy(false)
    await clock.elapse()
    await waitUntil { await !provider.isLoaded }
    #expect(await !provider.isLoaded)
  }

  @Test func keyDownCancelsAPendingUnload() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)

    await provider.warmUp()
    await waitUntil { await clock.requested.count == 1 }
    await provider.warmUp() // a dictation starts: the pending timer is superseded
    await waitUntil { await clock.requested.count == 2 }
    await recorder.setBusy(true) // the dictation is recording
    await clock.elapse()
    // Only the live timer reschedules; the superseded one does nothing.
    await waitUntil { await clock.requested.count == 3 }
    for _ in 0..<50 { await Task.yield() }
    #expect(await clock.requested.count == 3)
    #expect(await provider.isLoaded)
    #expect(await recorder.loads == 1)
  }

  @Test func deselectingReleasesTheModelNow() async {
    let recorder = Recorder()
    let provider = await makeProvider(keep: nil, clock: FakeClock(), recorder: recorder)
    await provider.warmUp()
    #expect(await provider.isLoaded)
    await provider.unload(reason: "deselected")
    #expect(await !provider.isLoaded)
  }

  @Test func unloadDuringALoadDiscardsTheLoadedModel() async {
    let recorder = Recorder()
    let gate = FakeClock()
    let provider = CohereNanoTranscriptionProvider(
      directory: Self.scratch,
      filesPresent: { _ in true },
      loader: { _ in
        await recorder.noteLoad()
        await gate.sleep(0)
        return CohereNanoEngine { _, _ in "" }
      },
      keepResidentSeconds: { nil },
      idleSleep: { _ in }
    )
    let warming = Task { await provider.warmUp() }
    await waitUntil { await gate.requested.count == 1 }
    await provider.unload(reason: "deselected")
    await gate.elapse()
    await warming.value
    #expect(await !provider.isLoaded)
    #expect(await provider.statusSnapshot() == CohereNanoRuntimeSnapshot())
  }

  /// A model folder in $TMPDIR. Weight files are sparse, so a "complete" folder costs no disk.
  private func makeModelFolder(weightBytes: UInt64, omit: String? = nil, stubAll: Bool = false) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-cohere-nano-folder-\(UUID().uuidString)", isDirectory: true)
    let fm = FileManager.default
    if stubAll {
      // QA's case: three 3-byte files with the top-level names.
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      for name in CohereNanoTranscriptionProvider.requiredFiles {
        try Data("abc".utf8).write(to: dir.appendingPathComponent(name))
      }
      return dir
    }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: dir.appendingPathComponent("vocab.json"))
    for bundle in CohereNanoTranscriptionProvider.requiredFiles where bundle.hasSuffix(".mlmodelc") {
      for inner in CohereNanoTranscriptionProvider.requiredBundleFiles where "\(bundle)/\(inner)" != omit {
        let url = dir.appendingPathComponent("\(bundle)/\(inner)")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        if inner.hasPrefix("weights/") {
          let handle = try FileHandle(forWritingTo: url)
          try handle.truncate(atOffset: weightBytes)
          try handle.close()
        }
      }
    }
    return dir
  }

  @Test func presenceRejectsStubAndPartialFolders() throws {
    let complete = try makeModelFolder(weightBytes: 200_000_000)
    let stubs = try makeModelFolder(weightBytes: 0, stubAll: true)
    let noWeights = try makeModelFolder(
      weightBytes: 200_000_000, omit: "cohere_encoder.mlmodelc/weights/weight.bin"
    )
    let truncated = try makeModelFolder(weightBytes: 1_000_000)
    defer { [complete, stubs, noWeights, truncated].forEach { try? FileManager.default.removeItem(at: $0) } }

    #expect(CohereNanoTranscriptionProvider.modelsPresent(in: complete))
    #expect(!CohereNanoTranscriptionProvider.modelsPresent(in: stubs))
    #expect(!CohereNanoTranscriptionProvider.modelsPresent(in: noWeights))
    #expect(!CohereNanoTranscriptionProvider.modelsPresent(in: truncated))
  }

  private func nanoStatus(_ provider: CohereNanoTranscriptionProvider, dir: URL) async -> LocalModelStatus {
    LocalModelStatus.resolve(
      model: .cohereNano, isLinked: true,
      filesPresent: CohereNanoTranscriptionProvider.modelsPresent(in: dir),
      download: nil, downloadFailure: nil, runtime: ParakeetRuntimeSnapshot(),
      cohereNano: await provider.statusSnapshot()
    )
  }

  /// Every file under `dir`, with its size, to show Retry left the folder untouched.
  private func snapshot(_ dir: URL) -> [String: Int] {
    var files: [String: Int] = [:]
    let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])
    while let url = walker?.nextObject() as? URL {
      guard url.lastPathComponent != CohereNanoTranscriptionProvider.loadFailureMarker,
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
      files[url.path.replacingOccurrences(of: dir.path, with: "")] = size
    }
    return files
  }

  @Test func failedLoadsSurviveARelaunchAndRetryNeverTouchesTheFiles() async throws {
    // A real rejection, and a Core ML error wrapping ENOMEM (a busy Mac, not a bad model).
    let enomem = NSError(domain: "com.apple.CoreML", code: 0, userInfo: [
      NSLocalizedDescriptionKey: "Failed to load the model",
      NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM))
    ])
    let rejection = NSError(domain: "com.apple.CoreML", code: 3, userInfo: [
      NSLocalizedDescriptionKey: "Core ML rejected the encoder"
    ])
    for error in [enomem, rejection] {
      let dir = try makeModelFolder(weightBytes: 200_000_000)
      defer { try? FileManager.default.removeItem(at: dir) }
      let before = snapshot(dir)
      let failing = CohereNanoTranscriptionProvider(
        directory: dir, loader: { _ in throw error }, keepResidentSeconds: { nil }
      )
      await failing.warmUp()

      // Relaunch: a fresh provider still shows the failure, with Retry.
      let relaunched = CohereNanoTranscriptionProvider(
        directory: dir, loader: { _ in throw error }, keepResidentSeconds: { nil }
      )
      let status = await nanoStatus(relaunched, dir: dir)
      #expect(status == .loadFailed(error.localizedDescription))
      #expect(status.isRetry)

      // Retry, twice: only reloads. Nothing removed, nothing fetched, every file in place.
      var removed: [URL] = []
      var fetched = 0
      for _ in 0..<2 {
        try await CohereNanoTranscriptionProvider.installOrReload(
          replacing: false, provider: relaunched, directory: dir,
          remove: { removed.append($0) }, fetch: { fetched += 1 }
        )
      }
      #expect(removed.isEmpty && fetched == 0)
      #expect(snapshot(dir) == before)
      #expect(await nanoStatus(relaunched, dir: dir) == .loadFailed(error.localizedDescription))

      // A Retry that loads clears the failure.
      let nowGood = CohereNanoTranscriptionProvider(
        directory: dir, loader: { _ in CohereNanoEngine { _, _ in "" } }, keepResidentSeconds: { nil }
      )
      try await CohereNanoTranscriptionProvider.installOrReload(
        replacing: false, provider: nowGood, directory: dir, remove: { _ in }, fetch: {}
      )
      await nowGood.unload(reason: "test")
      #expect(await nanoStatus(nowGood, dir: dir) == .downloaded)
    }
  }

  @Test func downloadAgainAndIncompleteFoldersReplaceTheFolder() async throws {
    let complete = try makeModelFolder(weightBytes: 200_000_000)
    let partial = try makeModelFolder(weightBytes: 1_000_000)
    defer { [complete, partial].forEach { try? FileManager.default.removeItem(at: $0) } }
    let provider = CohereNanoTranscriptionProvider(
      directory: complete, loader: { _ in CohereNanoEngine { _, _ in "" } }, keepResidentSeconds: { nil }
    )
    // Explicit Download again: the folder goes, then a fresh download.
    var removed: [URL] = []
    var fetched = 0
    try await CohereNanoTranscriptionProvider.installOrReload(
      replacing: true, provider: provider, directory: complete,
      remove: { removed.append($0) }, fetch: { fetched += 1 }
    )
    #expect(removed == [complete] && fetched == 1)
    #expect(await !provider.isLoaded)

    // Download over an incomplete folder: the folder goes first too.
    removed = []
    try await CohereNanoTranscriptionProvider.installOrReload(
      replacing: false, provider: provider, directory: partial,
      remove: { removed.append($0) }, fetch: { fetched += 1 }
    )
    #expect(removed == [partial] && fetched == 2)
  }

  @Test func cancellationWritesNoMarker() async throws {
    let dir = try makeModelFolder(weightBytes: 200_000_000)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cancelled = CohereNanoTranscriptionProvider(
      directory: dir, loader: { _ in throw CancellationError() }, keepResidentSeconds: { nil }
    )
    await cancelled.warmUp()
    #expect(CohereNanoTranscriptionProvider.recordedLoadFailure(in: dir) == nil)
    let relaunched = CohereNanoTranscriptionProvider(directory: dir, keepResidentSeconds: { nil })
    #expect(await nanoStatus(relaunched, dir: dir) == .downloaded)
  }

  @Test func statusShowsLoadAndDownloadStates() {
    let resolve = { (present: Bool, nano: CohereNanoRuntimeSnapshot) in
      LocalModelStatus.resolve(
        model: .cohereNano, isLinked: true, filesPresent: present, download: nil,
        downloadFailure: nil, runtime: ParakeetRuntimeSnapshot(), cohereNano: nano
      )
    }
    #expect(resolve(false, CohereNanoRuntimeSnapshot()) == .notDownloaded)
    #expect(resolve(true, CohereNanoRuntimeSnapshot()) == .downloaded)
    #expect(resolve(true, CohereNanoRuntimeSnapshot(loading: true)) == .loading)
    #expect(resolve(true, CohereNanoRuntimeSnapshot(loaded: true)) == .ready)
    #expect(resolve(true, CohereNanoRuntimeSnapshot(failure: "bad model")) == .loadFailed("bad model"))
  }
}
