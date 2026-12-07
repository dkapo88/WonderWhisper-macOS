import Testing
@testable import SolRecordingBar

@Test func aBriefPeakSurvivesUntilTheNextFrameAndTrailsOff() {
  var model = RecordingBarModel()
  model.setState(.recording, at: 0)
  model.receiveLevel(0.8, at: 0.02)
  model.receiveLevel(0, at: 0.025)
  model.advance(to: 0.033)
  #expect(model.isSpeaking)
  #expect(model.ribbonSample(at: 1).energy > 0.6)
  for frame in 3...60 { model.advance(to: Double(frame) / 60) }
  #expect(!model.isSpeaking)
  #expect(!model.needsFrames)
  #expect(model.ribbonSample(at: 0).energy < 0.003)
}

@Test func timeCountsCaptureAcrossPausesAndResetsForNewCapture() {
  var model = RecordingBarModel()
  model.setState(.recording, at: 1)
  model.setState(.paused, at: 4)
  #expect(model.elapsed(at: 10) == 3)
  model.setState(.recording, at: 11)
  model.setState(.processing, at: 13)
  #expect(model.elapsed(at: 16) == 5)
  model.setState(.recording, at: 17)
  #expect(model.elapsed(at: 18) == 1)
}

@Test func interruptingDismissalPreservesThePresentedGeometry() {
  for reduceMotion in [false, true] {
    var model = RecordingBarModel(reduceMotion: reduceMotion)
    model.setState(.recording, at: 0)
    model.advance(to: 0.13)
    model.setState(.hidden, at: 0.13)
    model.advance(to: 0.21)
    let interrupted = model.presence
    #expect(interrupted > 0 && interrupted < 1)
    model.setState(.error, at: 0.21)
    #expect(model.presence == interrupted)
    model.advance(to: 1)
    #expect(model.presence == 1)
    #expect(model.progress(.error) == 1)
    #expect(!model.needsFrames)
  }
}

@Test func visibleStateJumpsKeepTheirCurrentBlend() {
  for first in RecordingBarState.allCases where first != .hidden {
    for next in RecordingBarState.allCases where next != first {
      var model = RecordingBarModel()
      model.setState(first, at: 0)
      model.advance(to: 0.08)
      let visibility = model.presence
      let weights = RecordingBarState.allCases.map { model.progress($0) }
      model.setState(next, at: 0.08)
      #expect(model.presence == visibility)
      #expect(RecordingBarState.allCases.map { model.progress($0) } == weights)
    }
  }
}
