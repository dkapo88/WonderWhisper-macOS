import Foundation
import Testing
@testable import WonderWhisper

private func run(_ model: RecordingBarModel, seconds: Double, level: Float? = nil) {
  var time = 0.0
  var nextMeter = 0.0
  while time < seconds {
    if let level, time >= nextMeter {
      model.pushLevel(level)
      nextMeter += 1.0 / 30
    }
    model.advance(by: 1.0 / 120)
    time += 1.0 / 120
  }
}

struct RecordingBarModelTests {
  @Test func springSettlesOnItsTargetAndKeepsVelocityWhenRetargeted() {
    var spring = Spring(0, response: 0.4, damping: 0.7)
    spring.target = 1
    for _ in 0..<12 { spring.step(1.0 / 120) }
    let before = spring
    spring.target = -1
    spring.step(1.0 / 120)
    #expect(abs(spring.value - before.value) < 0.05)
    #expect(spring.velocity < before.velocity)
    for _ in 0..<600 { spring.step(1.0 / 120) }
    #expect(spring.isSettled())
    #expect(abs(spring.value + 1) < 0.001)
  }

  @Test func analyserOpensOnSpeechAndClosesInAPause() {
    var analyser = LevelAnalyser()
    for step in 0..<60 {
      if step % 4 == 0 { analyser.push(0.5) }
      analyser.step(1.0 / 120)
    }
    #expect(analyser.isVoiced)
    #expect(analyser.everHeard)
    for step in 0..<60 {
      if step % 4 == 0 { analyser.push(0) }
      analyser.step(1.0 / 120)
    }
    #expect(!analyser.isVoiced)
    #expect(analyser.silence > 0.2)
  }

  @Test func scribeWritesWhileVoicedAndLiftsThePenInSilence() {
    var scribe = Scribe()
    for _ in 0..<120 { scribe.step(1.0 / 120, envelope: 0.5, voiced: true, onset: 0) }
    #expect(scribe.penDown)
    #expect(scribe.points.count > 50)
    #expect(scribe.paper > 15)
    let written = scribe.points.count
    for _ in 0..<120 { scribe.step(1.0 / 120, envelope: 0, voiced: false, onset: 0) }
    #expect(!scribe.penDown)
    #expect(!scribe.isMoving)
    // The letter in progress is finished, then nothing more is written.
    #expect(scribe.points.count - written < 80)
    let settled = scribe.points.count
    for _ in 0..<60 { scribe.step(1.0 / 120, envelope: 0, voiced: false, onset: 0) }
    #expect(scribe.points.count == settled)
  }

  @Test func louderSpeechWritesTallerStrokes() {
    func tallest(_ level: Double) -> Double {
      var scribe = Scribe()
      for _ in 0..<360 { scribe.step(1.0 / 120, envelope: level, voiced: true, onset: 0) }
      return scribe.points.map { $0.y - Scribe.baseline }.max() ?? 0
    }
    #expect(tallest(0.95) > tallest(0.1) * 2)
  }

  @Test func lifeCycleReachesEachRestingSize() {
    let model = RecordingBarModel()
    #expect(model.activity == .asleep)
    model.setState(.recording)
    run(model, seconds: 1.5, level: 0.5)
    #expect(abs(model.makeFrame().width - RecordingBarMetrics.restWidth) < 0.5)
    #expect(model.phase == .speaking)
    model.setState(.processing)
    run(model, seconds: 1.5)
    #expect(abs(model.makeFrame().width - RecordingBarMetrics.processingWidth) < 0.5)
    model.setState(.done)
    run(model, seconds: 0.6)
    #expect(model.makeFrame().checkProgress > 0.95)
    run(model, seconds: 2)
    #expect(model.state == .hidden)
    #expect(model.activity == .asleep)
  }

  @Test func restingBarIsNoLargerThanTodays() {
    #expect(RecordingBarMetrics.restWidth <= 128)
    #expect(RecordingBarMetrics.height <= 28)
  }

  @Test func anyStateCanInterruptAnyOtherWithoutAJump() {
    let states: [RecordingBarState] = [
      .hidden, .recording, .processing, .done, .error(message: "No connection"), .error(message: nil), .cancelled
    ]
    for from in states {
      for to in states where to != from {
        for delay in [0.03, 0.12, 0.3, 0.9] {
          let model = RecordingBarModel()
          model.setState(.recording)
          run(model, seconds: 0.7, level: 0.5)
          model.setState(from)
          run(model, seconds: delay, level: 0.5)
          // A pop is a step that the motion already under way does not explain, so
          // compare the step across the switch with the step just before it.
          let earlier = model.makeFrame()
          model.advance(by: 1.0 / 120)
          let before = model.makeFrame()
          model.setState(to)
          model.advance(by: 1.0 / 120)
          let after = model.makeFrame()
          let label = "\(from) -> \(to) after \(delay) s"
          // Nothing can pop while the bar is invisible.
          if max(before.alpha, after.alpha) < 0.05 { continue }
          #expect(abs((after.width - before.width) - (before.width - earlier.width)) < 1.2, "\(label): width")
          #expect(abs((after.alpha - before.alpha) - (before.alpha - earlier.alpha)) < 0.06, "\(label): alpha")
          #expect(abs((after.scale - before.scale) - (before.scale - earlier.scale)) < 0.02, "\(label): scale")
          #expect(abs(after.offsetX - before.offsetX) < 2.5, "\(label): shake")
          #expect(abs(after.inkAlpha - before.inkAlpha) < 0.2, "\(label): ink")
          #expect(abs(after.nibAlpha - before.nibAlpha) < 0.2, "\(label): nib")
        }
      }
    }
  }

  @Test func silenceLetsTheDisplayLinkSleepAndSoundWakesIt() {
    let model = RecordingBarModel()
    model.setState(.recording)
    run(model, seconds: 1, level: 0.5)
    #expect(model.activity == .animating)
    run(model, seconds: 4, level: 0)
    #expect(model.activity == .idle)
    model.pushLevel(0.4)
    #expect(model.activity == .animating)
  }

  @Test func deadInputRaisesTheHintAndSpeechClearsIt() {
    let model = RecordingBarModel()
    model.setState(.recording)
    run(model, seconds: 5.5, level: 0)
    #expect(model.makeFrame().hintAlpha > 0.9)
    #expect(model.makeFrame().timerAlpha < 0.1)
    run(model, seconds: 1.5, level: 0.5)
    #expect(model.makeFrame().hintAlpha < 0.1)
  }

  @Test func reduceMotionNeverScalesTravelsOrShakes() {
    var options = RecordingBarModel.Options()
    options.reduceMotion = true
    let model = RecordingBarModel(options: options)
    let states: [RecordingBarState] = [.recording, .processing, .error(message: "No connection"), .hidden]
    for state in states {
      model.setState(state)
      for _ in 0..<60 {
        if state == .recording { model.pushLevel(0.6) }
        model.advance(by: 1.0 / 120)
        let frame = model.makeFrame()
        #expect(frame.scale == 1)
        #expect(frame.offsetY == 0)
        #expect(frame.offsetX == 0)
        #expect(frame.strokes.count <= 1)
      }
    }
  }

  @Test func aRecordingStartedBeforeTheLastOneWentIdleStartsFresh() {
    let model = RecordingBarModel()
    model.setState(.recording)
    run(model, seconds: 10, level: 0.5)
    model.setState(.processing)
    run(model, seconds: 0.3)
    // The next press lands before the bar has seen Idle: processing straight to recording.
    model.setState(.recording)
    #expect(model.elapsedSeconds == 0)
    run(model, seconds: 5.5, level: 0)
    #expect(model.makeFrame().hintAlpha > 0.9)
  }

  @Test func controlsTakeClicksOnlyOnceTheEntryHasSettled() {
    let model = RecordingBarModel()
    model.setState(.recording)
    run(model, seconds: 0.04)
    #expect(!model.controlsAreReachable)
    run(model, seconds: 1.5)
    #expect(model.controlsAreReachable)
  }

  @Test func cancelAndFinishHitAreasNeverOverlap() {
    let model = RecordingBarModel()
    model.setState(.recording)
    // While the dot unfurls the pill is narrower than both buttons side by side.
    for seconds in [0.02, 0.1, 0.3, 1.5] {
      run(model, seconds: seconds)
      let cancel = model.hitRect(.cancel)
      let finish = model.hitRect(.finish)
      #expect(cancel.maxX <= model.currentWidth / 2 + 0.001)
      #expect(finish.minX >= model.currentWidth / 2 - 0.001)
      #expect(!cancel.intersects(finish))
    }
  }

  @Test func turningOnReduceMotionMidStrokeStillLetsTheBarSleep() {
    let model = RecordingBarModel()
    model.setState(.recording)
    run(model, seconds: 1, level: 0.6)
    model.options.reduceMotion = true
    run(model, seconds: 5, level: 0)
    #expect(model.activity == .idle)
  }

  @MainActor @Test func viewDrawsTheBarInsideItsCanvas() {
    let view = RecordingBarView()
    let barLayer = view.subviews.compactMap { $0.layer?.sublayers?.first as? RecordingBarLayer }.first
    #expect(barLayer?.frame == view.bounds)
  }

  @MainActor @Test func viewAcceptsTheAppsInputsWithoutAWindow() {
    let view = RecordingBarView()
    #expect(view.intrinsicContentSize == RecordingBarMetrics.canvasSize)
    view.setState(.recording)
    view.setLevel(0.5)
    view.setState(.processing)
    view.setState(.hidden)
    #expect(view.model.state == .hidden)
  }
}
