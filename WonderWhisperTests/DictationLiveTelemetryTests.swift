import Combine
import Foundation
import Testing
@testable import WonderWhisper

/// The ~30 Hz input level and the live transcript preview reach their AppKit consumers without
/// notifying SwiftUI: an observed change to either would re-render every view reading them,
/// 30 times a second during a dictation.
@MainActor
struct DictationLiveTelemetryTests {
  @Test func audioLevelAndPreviewUpdatesNeverInvalidateObservers() {
    let vm = DictationViewModel()

    let fired = observationFires(reading: {
      _ = vm.audioLevel
      _ = vm.sonioxPreviewText
      _ = vm.status
      _ = vm.isRecording
    }) {
      for step in 0..<90 { vm.setAudioLevel(Float(step % 10) / 10) }
      for word in ["Hello", "Hello there", "Hello there friend"] { vm.setSonioxPreviewText(word) }
    }

    #expect(!fired)
    #expect(vm.audioLevel == 0.9)
    #expect(vm.sonioxPreviewText == "Hello there friend")
  }

  @Test func recordingBarLevelPublisherDeliversEveryLevel() {
    let vm = DictationViewModel()
    var levels: [Float] = []
    let observer = vm.audioLevelPublisher.sink { levels.append($0) }

    vm.setAudioLevel(0.25)
    vm.setAudioLevel(0.5)

    #expect(levels == [0, 0.25, 0.5])
    _ = observer
  }

  /// The overlay installs these subscriptions in its own init, never through a SwiftUI view, so
  /// the preview keeps updating with the main window closed. Bound here without any window.
  @Test func overlaySubscriptionReceivesLivePreviewWithoutAnyWindow() {
    let vm = DictationViewModel()
    var texts: [String] = []
    var shown: [Bool] = []
    let bag = StreamingTranscriptOverlay.bind(
      isRecording: Just(true),
      engine: Just(SimpleVoiceEngine.sonioxStreaming),
      parakeetLive: Just(false),
      previewText: vm.sonioxPreviewTextPublisher,
      dictationError: Just<String?>(nil),
      visibility: { shown.append($0) },
      text: { texts.append($0) },
      error: { _ in }
    )

    vm.setSonioxPreviewText("Live")
    vm.setSonioxPreviewText("Live words")

    #expect(shown == [true])
    #expect(texts == ["", "Live", "Live words"])
    _ = bag
  }
}
