import Foundation
import SolRecordingBar

@MainActor
enum AuditRenderer {
  nonisolated static let fps = 60

  static func video(_ format: AuditLayout.Format) throws {
    let layout = try AuditLayout(format: format)
    let bitmap = try Bitmap(size: AuditLayout.size, scale: AuditLayout.scale)
    var replay = Replay(format: format)
    for frame in 0..<Int(DemoScript.duration * Double(fps)) {
      let time = Double(frame) / Double(fps)
      replay.advance(to: time)
      try autoreleasepool {
        layout.draw(replay.model, at: time, in: bitmap.context)
        try bitmap.writeFrame()
      }
    }
  }

  static func stills(in directory: URL) throws {
    let layout = try AuditLayout(format: .hero)
    let bitmap = try Bitmap(size: AuditLayout.size, scale: AuditLayout.scale)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var replay = Replay(format: .hero)
    for (name, time) in [
      ("01-appear", 0.57), ("02-listening", 1.1), ("03-speaking", 2.55),
      ("04-whisper", 5.83), ("05-emphasis", 6.91), ("06-paused", 8.68),
      ("07-finishing", 12.21), ("08-done", 13.88), ("09-error", 18.76),
      ("10-cancelled", 22.46), ("11-dismiss", 23.09), ("12-hidden", 23.80)
    ] {
      replay.advance(to: time)
      layout.draw(replay.model, at: time, in: bitmap.context)
      try bitmap.writePNG(to: directory.appendingPathComponent(name + ".png"))
    }
    var loud = Replay(format: .hero)
    loud.advance(to: 6.91)
    layout.comparison(loud.model, in: bitmap.context)
    try bitmap.writePNG(to: directory.appendingPathComponent("size-comparison.png"))
    let oneX = try Bitmap(size: CGSize(width: 480, height: 110), scale: 1)
    layout.resolutionCheck(loud.model, in: oneX.context)
    try oneX.writePNG(to: directory.appendingPathComponent("1x-check.png"))
    for format in [AuditLayout.Format.wallpapers, .reduced] {
      let layout = try AuditLayout(format: format)
      var replay = Replay(format: format)
      replay.advance(to: 6.91)
      layout.draw(replay.model, at: 6.91, in: bitmap.context)
      try bitmap.writePNG(to: directory.appendingPathComponent(format.rawValue + ".png"))
    }
  }

  private struct Replay {
    var model: RecordingBarModel
    private var cue = 0
    private var frame = 0

    init(format: AuditLayout.Format) {
      model = RecordingBarModel(reduceMotion: format == .reduced)
    }

    mutating func advance(to time: Double) {
      let lastFrame = Int((time * Double(fps)).rounded())
      while frame <= lastFrame {
        let now = Double(frame) / Double(fps)
        while cue < DemoScript.cues.count, DemoScript.cues[cue].time <= now {
          let event = DemoScript.cues[cue]
          model.setState(event.state, at: event.time)
          cue += 1
        }
        if frame.isMultiple(of: 2) { model.receiveLevel(DemoScript.level(at: now), at: now) }
        model.advance(to: now)
        frame += 1
      }
    }
  }
}
