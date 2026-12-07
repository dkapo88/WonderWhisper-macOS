import Foundation
import QuartzCore
import SolRecordingBar

@MainActor
enum Benchmark {
  private enum Work {
    case layers, bitmap, silence
  }

  static func run(seconds: Int) throws {
    for rate in [60, 120] { try sample(fps: rate, seconds: seconds, work: .layers) }
    for rate in [60, 120] { try sample(fps: rate, seconds: seconds, work: .bitmap) }
    try sample(fps: 30, seconds: seconds, work: .silence)
  }

  private static func sample(fps: Int, seconds: Int, work: Work) throws {
    let bitmap = try Bitmap(size: RecordingBarLayers.size, scale: 2)
    let artwork = RecordingBarLayers(scale: 2, dark: true, opaque: false)
    var model = RecordingBarModel()
    model.setState(.recording, at: 0)
    model.advance(to: 1)
    artwork.update(model)
    artwork.layer.render(in: bitmap.context)

    let interval = 1.0 / Double(fps)
    var durations: [Double] = []
    var clocks = 0
    var missed = 0
    let cpuAtStart = cpuSeconds()
    let start = CACurrentMediaTime()
    for frame in 0..<(fps * seconds) {
      let deadline = start + Double(frame) * interval
      let remaining = deadline - CACurrentMediaTime()
      if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
      let before = CACurrentMediaTime()
      let time = Double(frame) * interval

      if work == .silence {
        model.receiveLevel(0, at: 1 + time)
        if frame.isMultiple(of: fps) {
          artwork.updateClock(model.elapsedLabel(at: 1 + time))
          clocks += 1
        }
        continue
      }
      if before >= deadline + interval {
        missed += 1
        continue
      }

      autoreleasepool {
        if frame.isMultiple(of: fps / 30) {
          let syllableTime = 1.46 + time.truncatingRemainder(dividingBy: 2.15)
          model.receiveLevel(DemoScript.level(at: syllableTime), at: time + 1)
        }
        model.advance(to: time + 1)
        artwork.update(model)
        if work == .bitmap {
          bitmap.context.clear(RecordingBarLayers.bounds)
          artwork.layer.render(in: bitmap.context)
        }
      }
      let after = CACurrentMediaTime()
      durations.append(after - before)
      if after > deadline + interval { missed += 1 }
    }
    let remaining = start + Double(seconds) - CACurrentMediaTime()
    if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
    let elapsed = CACurrentMediaTime() - start
    let cpu = (cpuSeconds() - cpuAtStart) / elapsed * 100
    if work == .silence {
      print(String(format: "Silence    %.2f%% of a core · %d clock updates · zero motion frames",
                   cpu, clocks))
    } else {
      let sorted = durations.sorted()
      let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)] * 1_000
      let mode = work == .layers ? "Layers" : "Bitmap"
      print(String(format: "%@ %3d Hz  %.2f fps · %.2f%% of a core · p95 %.2f ms · %d missed deadlines",
                   mode, fps, Double(durations.count) / elapsed, cpu, p95, missed))
    }
  }

  private static func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
    return seconds + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }
}
