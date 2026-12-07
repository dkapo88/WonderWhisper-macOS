import Testing
@testable import RecordingBar

private func run(_ model: RecordingBarModel, seconds: Double, level: Float? = nil) {
  var t = 0.0
  var nextMeter = 0.0
  while t < seconds {
    if let level, t >= nextMeter {
      model.ingestLevel(level)
      nextMeter += 1.0 / 30
    }
    model.step(1.0 / 120)
    t += 1.0 / 120
  }
}

@Test func appearsAtTodaysSizeAndDismissesToNothing() {
  let model = RecordingBarModel()
  model.setState(.listening)
  run(model, seconds: 1.5)
  let f = model.frame()
  #expect(abs(f.width - 128) < 0.5)
  #expect(abs(f.height - 28) < 0.5)
  model.setState(.hidden)
  run(model, seconds: 1.5)
  #expect(model.frameDemand == .none)
}

@Test func silenceNeverMovesTheString() {
  let model = RecordingBarModel()
  model.setState(.listening)
  run(model, seconds: 2, level: 0.01)  // below the noise gate
  #expect(model.frame().displacement.allSatisfy { $0 == 0 })
  #expect(model.frameDemand == .low)
}

@Test func speechPlucksAndPausesRingDown() {
  let model = RecordingBarModel()
  model.setState(.listening)
  run(model, seconds: 1)
  for level: Float in [0.1, 0.6, 0.7, 0.3, 0.65, 0.2] {
    model.ingestLevel(level)
    run(model, seconds: 0.07)
  }
  #expect(model.frame().displacement.contains { abs($0) > 0.05 })
  run(model, seconds: 2.5, level: 0)
  #expect(model.string.isAtRest)
}

@Test func everyTransitionIsContinuous() {
  // Jump between states mid-animation; the capsule may never pop.
  let states: [RecordingBarState] = [.listening, .processing, .error("x"), .listening, .done,
                                     .cancelled, .listening, .hidden, .listening]
  let model = RecordingBarModel()
  var previous = model.frame()
  for state in states {
    model.setState(state)
    for _ in 0..<12 {
      model.step(1.0 / 120)
      let f = model.frame()
      #expect(abs(f.width - previous.width) < 6)
      #expect(abs(f.height - previous.height) < 4)
      #expect(abs(f.presence - previous.presence) < 0.2)
      previous = f
    }
  }
}

@Test func noInputHintNamesTheDeviceAndClearsOnSpeech() {
  let model = RecordingBarModel()
  model.inputDeviceName = "MacBook Pro Microphone"
  model.setState(.listening)
  run(model, seconds: 3, level: 0)
  #expect(model.frame().message == "No sound from MacBook Pro Mic")
  #expect(model.frame().width > 128)
  run(model, seconds: 1.5, level: 0.5)
  run(model, seconds: 1.0)
  #expect(abs(model.frame().width - 128) < 1)
}

@Test func doneAndErrorDismissThemselves() {
  for end: RecordingBarState in [.done, .error("Transcription failed"), .cancelled] {
    let model = RecordingBarModel()
    model.setState(.listening)
    run(model, seconds: 1)
    model.setState(end)
    run(model, seconds: 4)
    #expect(model.state == .hidden)
    #expect(model.frameDemand == .none)
  }
}

@Test func timerAppearsAfterTenSeconds() {
  let model = RecordingBarModel()
  model.setState(.listening)
  run(model, seconds: 9.5, level: 0.4)
  #expect(model.frame().timerSlot < 1)
  run(model, seconds: 1.5, level: 0.4)
  #expect(model.frame().timerSlot > 20)
  #expect(model.frame().timerText == "0:11")
  #expect(abs(model.frame().width - 128) < 0.5)
}
