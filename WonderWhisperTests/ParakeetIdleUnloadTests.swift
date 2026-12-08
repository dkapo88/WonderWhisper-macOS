import FluidAudio
import Foundation
import Testing
@testable import WonderWhisper

/// "Keep model in memory": a selected dictation engine unloads after the chosen idle time, never
/// while busy, and the next key-down loads it again. A fake clock stands in for the idle wait;
/// fake loads, no CoreML models.
struct ParakeetIdleUnloadTests {
  /// Idle waits that end only when the test says the time has passed.
  actor FakeClock {
    private(set) var requested: [TimeInterval] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ seconds: TimeInterval) async {
      requested.append(seconds)
      await withCheckedContinuation { waiters.append($0) }
    }

    /// Ends every pending wait; superseded (cancelled) waits then do nothing.
    func elapse() {
      waiters.forEach { $0.resume() }
      waiters = []
    }
  }

  actor Recorder {
    private(set) var loads = 0
    var busy = false

    func setBusy(_ value: Bool) { busy = value }

    func load(_ kind: ParakeetModelKind) -> ParakeetTranscriptionProvider.LoadedBackend {
      loads += 1
      switch kind {
      case .unified, .nemotronUnified: return .unified(UnifiedAsrManager())
      case .ultra, .barkClean: return .tdt(AsrManager())
      case .unifiedLive: return .streaming(StreamingUnifiedAsrManager())
      }
    }
  }

  private func makeProvider(
    keep: TimeInterval?,
    clock: FakeClock,
    recorder: Recorder
  ) async -> ParakeetTranscriptionProvider {
    let provider = ParakeetTranscriptionProvider(
      residency: .whileSelected,
      boostingEnabled: { false },
      vocabularyTerms: { [] },
      isInstalled: { _ in true },
      selectedModel: { .unified },
      backendLoader: { kind in await recorder.load(kind) },
      prewarmRunner: { _ in },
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

  @Test func unloadsAfterTheKeepTimeWithNoDictation() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    #expect(await provider.isResident())
    await waitUntil { await clock.requested.contains(120) }
    #expect(await clock.requested.contains(120))

    await clock.elapse()
    await waitUntil { await !provider.isResident() }
    #expect(await !provider.isResident())
    #expect(await provider.isSelectedForTesting, "still the selected engine")
  }

  @Test func alwaysKeepsTheModelLoaded() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: nil, clock: clock, recorder: recorder)
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    await provider.warmUp()
    await clock.elapse()
    #expect(await clock.requested.isEmpty)
    #expect(await provider.isResident())
  }

  @Test func aRecordingOrMeetingPostponesTheUnload() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 600, clock: clock, recorder: recorder)
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    await waitUntil { await clock.requested.count == 1 }

    await recorder.setBusy(true)
    await clock.elapse()
    // Busy: it waits another idle period instead of unloading.
    await waitUntil { await clock.requested.count == 2 }
    #expect(await clock.requested == [600, 600])
    #expect(await provider.isResident())

    await recorder.setBusy(false)
    await clock.elapse()
    await waitUntil { await !provider.isResident() }
    #expect(await !provider.isResident())
  }

  @Test func aBusyControllerPostponesTheUnloadWhateverTheViewModelShows() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)
    // The view model's mirror says idle (recorder.busy stays false); the controller is busy,
    // for example with a History Reprocess.
    await provider.setBusyCheck(DictationViewModel.idleUnloadBusyCheck(
      startupInProgress: { false },
      controllerState: { .transcribing },
      meetingActive: { false }
    ))
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    await waitUntil { await clock.requested.count == 1 }

    await clock.elapse()
    await waitUntil { await clock.requested.count == 2 }
    #expect(await clock.requested == [120, 120])
    #expect(await provider.isResident())
  }

  @Test func aDictationStartingBeforeTheControllerRecordsPostponesTheUnload() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)
    // A Hermes reply has set the startup flag and is still in its 100 ms pause, so the
    // controller is idle.
    await provider.setBusyCheck(DictationViewModel.idleUnloadBusyCheck(
      startupInProgress: { true },
      controllerState: { .idle },
      meetingActive: { false }
    ))
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    await waitUntil { await clock.requested.count == 1 }

    await clock.elapse()
    await waitUntil { await clock.requested.count == 2 }
    #expect(await clock.requested == [120, 120])
    #expect(await provider.isResident())
  }

  @Test func theNextKeyDownLoadsTheModelAgain() async {
    let clock = FakeClock()
    let recorder = Recorder()
    let provider = await makeProvider(keep: 120, clock: clock, recorder: recorder)
    await provider.setSelected(true)
    await provider.waitForBackgroundWorkForTesting()
    await waitUntil { await clock.requested.count == 1 }
    await clock.elapse()
    await waitUntil { await !provider.isResident() }
    #expect(await recorder.loads == 1)

    await provider.warmUp(requestedAt: DictationClock.now())
    #expect(await provider.isResident())
    #expect(await recorder.loads == 2)
  }
}
