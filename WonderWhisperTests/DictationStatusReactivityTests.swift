import Foundation
import Testing
@testable import WonderWhisper

/// The status and recording flag follow the controller, the Beeper flags and the optimistic
/// start grace window without any polling timer: each change re-applies the status itself.
@Suite(.serialized)
@MainActor
struct DictationStatusReactivityTests {
  /// A view model whose controller has delivered its initial Idle state, so later pushes from
  /// the real controller cannot interleave with the ones a test feeds.
  private func settledViewModel() async throws -> DictationViewModel {
    let vm = DictationViewModel()
    for _ in 0..<200 where vm.status != "Idle" {
      try await Task.sleep(nanoseconds: 5_000_000)
    }
    try #require(vm.status == "Idle")
    try await Task.sleep(nanoseconds: 20_000_000)
    return vm
  }

  private func waitUntil(
    timeout: TimeInterval = 2,
    _ condition: () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  @Test func beeperSendingAndAwaitingUpdateTheStatusAtOnce() async throws {
    let vm = try await settledViewModel()
    vm.receiveControllerStatus("Idle")

    vm.beeper.isSending = true
    #expect(vm.status == "Sending to Beeper")
    vm.beeper.isSending = false
    #expect(vm.status == "Idle")

    vm.beeper.isAwaitingResponse = true
    #expect(vm.status == "Waiting for Beeper response")
    vm.beeper.isAwaitingResponse = false
    #expect(vm.status == "Idle")
  }

  @Test func beeperFlagsNeverHideRecordingOrTranscribing() async throws {
    let vm = try await settledViewModel()
    vm.receiveControllerStatus("Recording")
    vm.beeper.isAwaitingResponse = true
    #expect(vm.status == "Recording")
    #expect(vm.isRecording)

    vm.receiveControllerStatus("Transcribing")
    #expect(vm.status == "Transcribing")
    vm.beeper.isAwaitingResponse = false
    #expect(vm.status == "Transcribing")
    #expect(!vm.isRecording)
  }

  @Test func startGraceWindowHoldsRecordingThenClearsItOnce() async throws {
    let vm = try await settledViewModel()
    vm.recordingStartGraceInterval = 0.3
    vm.beginOptimisticRecording()
    vm.endOptimisticRecordingStartup()

    // The controller reports Idle inside the grace window: the optimistic UI is held.
    vm.receiveControllerStatus("Idle")
    #expect(vm.isRecording)
    #expect(vm.hasPendingStatusGraceRecheck)

    // One recheck when the window ends clears it, with no further controller event.
    try await waitUntil { !vm.isRecording }
    #expect(!vm.isRecording)
    #expect(vm.status == "Idle")
    #expect(!vm.hasPendingStatusGraceRecheck)
  }

  @Test func statusHeldDuringStartupAppliesWhenStartupEnds() async throws {
    let vm = try await settledViewModel()
    vm.recordingStartGraceInterval = 0
    vm.beginOptimisticRecording()

    vm.receiveControllerStatus("Idle")
    #expect(vm.isRecording)

    vm.endOptimisticRecordingStartup()
    try await waitUntil { !vm.isRecording }
    #expect(!vm.isRecording)
  }

  @Test func optimisticStopCancelsThePendingGraceRecheck() async throws {
    let vm = try await settledViewModel()
    vm.recordingStartGraceInterval = 5
    vm.beginOptimisticRecording()
    vm.endOptimisticRecordingStartup()
    vm.receiveControllerStatus("Idle")
    #expect(vm.hasPendingStatusGraceRecheck)

    vm.beginOptimisticStop()
    #expect(!vm.isRecording)
    #expect(!vm.hasPendingStatusGraceRecheck)
  }
}
