import Combine
import Foundation
import Testing
@testable import WonderWhisper

/// The live-transcript overlay drives itself from the view model (it must keep working with the
/// main window closed). These pin the subscriptions its init installs, without the window.
@MainActor
struct StreamingTranscriptOverlayBindingTests {
  private final class Probe {
    var visibility: [Bool] = []
    var texts: [String] = []
    var errors: [String] = []
  }

  private struct Inputs {
    let recording = CurrentValueSubject<Bool, Never>(false)
    let engine = CurrentValueSubject<SimpleVoiceEngine, Never>(.sonioxStreaming)
    let live = CurrentValueSubject<Bool, Never>(false)
    let preview = CurrentValueSubject<String, Never>("")
    let error = CurrentValueSubject<String?, Never>(nil)
  }

  private func bind(_ inputs: Inputs, _ probe: Probe) -> [AnyCancellable] {
    StreamingTranscriptOverlay.bind(
      isRecording: inputs.recording,
      engine: inputs.engine,
      parakeetLive: inputs.live,
      previewText: inputs.preview,
      dictationError: inputs.error,
      visibility: { probe.visibility.append($0) },
      text: { probe.texts.append($0) },
      error: { probe.errors.append($0) }
    )
  }

  @Test func overlayShowsWhileRecordingWithALiveEngineAndHidesWhenRecordingStops() {
    let inputs = Inputs()
    let probe = Probe()
    let bag = bind(inputs, probe)

    inputs.recording.send(true)
    inputs.recording.send(true)
    inputs.recording.send(false)

    #expect(probe.visibility == [false, true, false])
    _ = bag
  }

  @Test func switchingToAnEngineWithoutLivePreviewHidesTheOverlayMidSession() throws {
    let quiet = try #require(SimpleVoiceEngine.allCases.first { !$0.showsLiveTranscript })
    let inputs = Inputs()
    let probe = Probe()
    let bag = bind(inputs, probe)

    inputs.recording.send(true)
    inputs.engine.send(quiet)
    inputs.live.send(true)

    #expect(probe.visibility == [false, true, false, true])
    _ = bag
  }

  @Test func previewTextIsForwardedAndOnlyRealErrorsFlash() {
    let inputs = Inputs()
    let probe = Probe()
    let bag = bind(inputs, probe)

    inputs.preview.send("hello")
    inputs.error.send(nil)
    inputs.error.send("No speech detected")

    #expect(probe.texts == ["", "hello"])
    #expect(probe.errors == ["No speech detected"])
    _ = bag
  }
}
