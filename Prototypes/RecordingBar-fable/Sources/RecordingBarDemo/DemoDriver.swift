import CoreGraphics
import Foundation
import RecordingBar

/// Plays a scripted session against the model: synthetic audio at the app's 30 Hz
/// meter cadence, state changes, and a pointer that hovers and clicks like a person.
final class DemoDriver {
  enum Action {
    case state(RecordingBarState)
    case caption(String)
    /// Press a control, release 0.13 s later, and do what the app would do.
    case click(RecordingBarControl)
  }

  struct Script {
    var duration: Double
    var phrases: [SyntheticSpeech.Phrase] = []
    var events: [(time: Double, action: Action)] = []
    /// Pointer position relative to the centre of the resting pill; nil is off stage.
    var pointer: [(time: Double, point: CGPoint?)] = []
  }

  let model: RecordingBarModel
  let script: Script
  private let speech: SyntheticSpeech
  private(set) var time = 0.0
  private(set) var caption = ""
  private(set) var pointer: CGPoint?
  private(set) var pointerIsDown = false
  private(set) var levels: [Float] = []
  private var nextEvent = 0
  private var nextMeter = 0.0
  private var release: (time: Double, control: RecordingBarControl)?

  init(script: Script, options: RecordingBarModel.Options = .init()) {
    self.script = script
    var options = options
    options.measureMessage = { RecordingBarLayer.messageWidth($0) }
    model = RecordingBarModel(options: options)
    speech = SyntheticSpeech(phrases: script.phrases)
  }

  var isFinished: Bool { time >= script.duration }

  func advance(by dt: Double) {
    time += dt
    while nextEvent < script.events.count, script.events[nextEvent].time <= time {
      switch script.events[nextEvent].action {
      case .state(let state): model.setState(state)
      case .caption(let text): caption = text
      case .click(let control):
        model.pressed = control
        pointerIsDown = true
        release = (time + 0.13, control)
      }
      nextEvent += 1
    }
    if let pending = release, pending.time <= time {
      release = nil
      model.pressed = nil
      pointerIsDown = false
      switch pending.control {
      case .finish: model.setState(.processing)
      case .cancel: model.setState(.cancelled)
      }
    }
    while nextMeter <= time {
      let level = speech.meter(at: nextMeter)
      model.pushLevel(level)
      levels.append(model.state == .recording ? level : 0)
      if levels.count > 150 { levels.removeFirst(levels.count - 150) }
      nextMeter += 1.0 / 30.0
    }
    updatePointer()
    model.advance(by: dt)
  }

  private func updatePointer() {
    let keys = script.pointer
    guard !keys.isEmpty else {
      pointer = nil
      return
    }
    var position: CGPoint?
    if time <= keys[0].time {
      position = keys[0].point
    } else if let last = keys.last, time >= last.time {
      position = last.point
    } else {
      for index in 1..<keys.count where time < keys[index].time {
        let a = keys[index - 1]
        let b = keys[index]
        if let from = a.point, let to = b.point {
          var t = (time - a.time) / (b.time - a.time)
          t = t * t * (3 - 2 * t)
          position = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
        } else {
          position = a.point
        }
        break
      }
    }
    pointer = position

    var hover = RecordingBarHover.none
    if let position {
      let width = model.currentWidth
      let local = CGPoint(x: position.x + width / 2, y: position.y + RecordingBarMetrics.height / 2)
      let pill = CGRect(x: 0, y: 0, width: width, height: RecordingBarMetrics.height)
      if model.controlsAreReachable, model.controlRect(.cancel).insetBy(dx: -2, dy: -2).contains(local) {
        hover = .control(.cancel)
      } else if model.controlsAreReachable, model.controlRect(.finish).insetBy(dx: -2, dy: -2).contains(local) {
        hover = .control(.finish)
      } else if pill.insetBy(dx: -6, dy: -6).contains(local) {
        hover = .bar
      }
    }
    model.hover = hover
  }
}

extension DemoDriver.Script {
  /// The full life cycle: appear, silence, ordinary speech, a whisper, a shout, the
  /// controls, transcribing, done; then an error; then a cancel.
  static func hero() -> DemoDriver.Script {
    var s = DemoDriver.Script(duration: 28.6)
    s.phrases = [
      .init(start: 2.5, duration: 3.0, loudness: 0.46),
      .init(start: 6.5, duration: 2.0, loudness: 0.11, pace: 0.95),
      .init(start: 9.3, duration: 0.85, loudness: 0.98, pace: 0.9),
      .init(start: 10.7, duration: 2.7, loudness: 0.5, pace: 1.15),
      .init(start: 19.6, duration: 1.5, loudness: 0.42),
      .init(start: 25.2, duration: 1.3, loudness: 0.5)
    ]
    s.events = [
      (0.0, .caption("")),
      (0.8, .state(.recording)),
      (0.8, .caption("appear")),
      (1.5, .caption("listening")),
      (2.5, .caption("speaking")),
      (5.6, .caption("pause")),
      (6.5, .caption("whisper")),
      (8.6, .caption("pause")),
      (9.3, .caption("loud")),
      (10.25, .caption("pause")),
      (10.7, .caption("speaking")),
      (13.3, .caption("hover reveals cancel and finish")),
      (14.6, .click(.finish)),
      (14.75, .caption("transcribing")),
      (17.3, .state(.done)),
      (17.3, .caption("done")),
      (18.3, .caption("dismiss")),
      (19.0, .state(.recording)),
      (19.0, .caption("appear")),
      (19.6, .caption("speaking")),
      (21.2, .state(.processing)),
      (21.2, .caption("transcribing")),
      (22.2, .state(.error(message: "No connection"))),
      (22.2, .caption("error")),
      (24.6, .state(.recording)),
      (24.6, .caption("appear")),
      (25.2, .caption("speaking")),
      (26.5, .caption("hover")),
      (27.35, .click(.cancel)),
      (27.5, .caption("cancelled"))
    ]
    s.pointer = [
      (12.6, nil),
      (12.6, CGPoint(x: 110, y: -70)),
      (13.5, CGPoint(x: 30, y: -4)),
      (14.3, CGPoint(x: 45.5, y: 0)),
      (15.0, CGPoint(x: 45.5, y: 0)),
      (15.9, CGPoint(x: 120, y: -80)),
      (15.9, nil),
      (26.0, nil),
      (26.0, CGPoint(x: -120, y: -70)),
      (26.8, CGPoint(x: -30, y: -3)),
      (27.2, CGPoint(x: -45.5, y: 0)),
      (27.6, CGPoint(x: -45.5, y: 0)),
      (28.4, CGPoint(x: -110, y: -60)),
      (28.4, nil)
    ]
    return s
  }

  /// A shorter cycle for the montage and the Reduce Motion clip.
  static func short() -> DemoDriver.Script {
    var s = DemoDriver.Script(duration: 13.4)
    s.phrases = [
      .init(start: 1.6, duration: 2.4, loudness: 0.46),
      .init(start: 4.6, duration: 1.3, loudness: 0.11),
      .init(start: 6.3, duration: 0.8, loudness: 0.98, pace: 0.9),
      .init(start: 7.4, duration: 1.4, loudness: 0.5, pace: 1.1)
    ]
    s.events = [
      (0.4, .state(.recording)),
      (0.4, .caption("appear")),
      (1.0, .caption("listening")),
      (1.6, .caption("speaking")),
      (4.6, .caption("whisper")),
      (6.3, .caption("loud")),
      (7.4, .caption("speaking")),
      (9.0, .state(.processing)),
      (9.0, .caption("transcribing")),
      (11.0, .state(.done)),
      (11.0, .caption("done")),
      (12.0, .caption("dismiss"))
    ]
    return s
  }
}
