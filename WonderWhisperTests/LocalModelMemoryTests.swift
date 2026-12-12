import Foundation
import Testing
@testable import WonderWhisper

/// The process-wide local models (Parakeet CTC boosting, the meeting diarizer, Qwen) can be
/// released when idle and on memory pressure, without pulling a model from under its user.
struct LocalModelMemoryTests {
  // MARK: - CTC store cache

  @Test func evictingDropsTheModelAndReportsWhetherOneWasHeld() {
    var cache = EvictableModelCache<String>()
    let evictedEmpty = cache.evict()
    #expect(!evictedEmpty)
    let kept = cache.keep("ctc", loadedAt: cache.beginLoad())
    #expect(kept)
    #expect(cache.model == "ctc")
    let evicted = cache.evict()
    #expect(evicted)
    #expect(cache.model == nil)
  }

  /// A load that was in flight across a memory-pressure unload must not pin the model again.
  @Test func aLoadThatStartedBeforeAnEvictionIsNotKept() {
    var cache = EvictableModelCache<String>()
    let token = cache.beginLoad()
    cache.evict()
    let keptLate = cache.keep("late", loadedAt: token)
    #expect(!keptLate)
    #expect(cache.model == nil)
    let keptFresh = cache.keep("fresh", loadedAt: cache.beginLoad())
    #expect(keptFresh)
    #expect(cache.model == "fresh")
  }

  @Test func unloadingAnEmptyCtcStoreIsHarmless() async {
    let store = ParakeetCtcModelStore()
    await store.unload(reason: "test")
    await store.unload(reason: "test")
  }

  // MARK: - Meeting diarizer

  private final class LoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
  }

  private static let track = MeetingSystemTrackAudioSource(segments: [], startTime: 10)
  private static let segment = MeetingSpeakerRelabeler.Segment(speaker: "S1", startTime: 10, endTime: 12)

  @Test func theDiarizerIsReleasedAsSoonAsAPassFinishes() async throws {
    let loads = LoadCounter()
    let runner = MeetingOfflineDiarizerRunner {
      loads.increment()
      return { _ in [Self.segment] }
    }

    let first = try await runner.segments(for: Self.track)
    #expect(first == [Self.segment])
    #expect(!(await runner.isLoaded))
    _ = try await runner.segments(for: Self.track)
    #expect(loads.count == 2, "each meeting's pass loads the models for itself")
    #expect(!(await runner.unload(reason: "test")))
  }

  @Test func aFailedPassStillReleasesTheDiarizer() async {
    struct PassFailed: Error {}
    let runner = MeetingOfflineDiarizerRunner { { _ in throw PassFailed() } }
    await #expect(throws: PassFailed.self) { try await runner.segments(for: Self.track) }
    #expect(!(await runner.isLoaded))
  }

  /// Memory pressure mid-pass drops the runner's hold; the pass keeps its own until it returns.
  @Test func memoryPressureMidPassLetsThePassFinish() async throws {
    let gate = AsyncGate()
    let runner = MeetingOfflineDiarizerRunner {
      { _ in
        await gate.wait()
        return [Self.segment]
      }
    }
    let pass = Task { try await runner.segments(for: Self.track) }
    for _ in 0..<500 where !(await runner.isLoaded) { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await runner.isLoaded)

    #expect(await runner.unload(reason: "memory pressure"))
    #expect(!(await runner.isLoaded))
    await gate.open()
    #expect(try await pass.value == [Self.segment])
  }

  // MARK: - Memory-pressure wiring

  @MainActor
  @Test func memoryPressureReleasesEveryIdleSharedModel() async throws {
    let loads = LoadCounter()
    let gate = AsyncGate()
    let diarizer = MeetingOfflineDiarizerRunner {
      loads.increment()
      return { _ in
        await gate.wait()
        return []
      }
    }
    let pass = Task { try await diarizer.segments(for: Self.track) }
    for _ in 0..<500 where !(await diarizer.isLoaded) { try await Task.sleep(for: .milliseconds(5)) }
    let qwen = QwenASRRuntime(
      loader: QwenASRRuntime.defaultLoader(),
      modelDirectory: { nil },
      canary: { nil },
      idleSeconds: { nil },
      inference: QwenInferenceQueue(label: "local-model-memory-tests")
    )

    await DictationViewModel.releaseSharedLocalModels(
      reason: "memory pressure", qwen: qwen, ctc: ParakeetCtcModelStore(), diarizer: diarizer
    )

    #expect(!(await diarizer.isLoaded))
    #expect(!(await qwen.isEngineLoaded))
    await gate.open()
    _ = try await pass.value
    #expect(loads.count == 1)
  }
}

/// Holds async waiters until opened.
private actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    waiters.forEach { $0.resume() }
    waiters = []
  }
}
