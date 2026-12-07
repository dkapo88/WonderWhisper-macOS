import AppKit
import QuartzCore
import RecordingBar

/// Measures what a frame costs, with no window.
///
/// Two figures per phase. "update" is what the app process does each frame: advance
/// the model, build the frame, rebuild the two ink paths, set layer properties and
/// flush the transaction. "update + draw" also rasterises every frame on the GPU from
/// this process, work the window server does in a real app, so it is an upper bound.
enum Bench {
  private static func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
    let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    return user + system
  }

  private static func speakingScript() -> DemoDriver.Script {
    var script = DemoDriver.Script(duration: 600)
    var start = 0.6
    var index = 0
    while start < 120 {
      let loud = [0.45, 0.5, 0.12, 0.95, 0.5][index % 5]
      script.phrases.append(.init(start: start, duration: 2.6, loudness: loud))
      start += 3.0
      index += 1
    }
    script.events = [(0.1, .state(.recording))]
    return script
  }

  private static func silentScript() -> DemoDriver.Script {
    var script = DemoDriver.Script(duration: 600)
    script.phrases = [.init(start: 0.6, duration: 1.5, loudness: 0.5)]
    script.events = [(0.1, .state(.recording))]
    return script
  }

  private static func processingScript() -> DemoDriver.Script {
    var script = DemoDriver.Script(duration: 600)
    script.phrases = [.init(start: 0.6, duration: 2.0, loudness: 0.5)]
    script.events = [(0.1, .state(.recording)), (2.8, .state(.processing))]
    return script
  }

  private struct Result {
    var cpuPercent: Double
    var meanMicros: Double
    var worstMicros: Double
  }

  private static func run(
    script: DemoDriver.Script, warmUp: Double, fps: Double, seconds: Double, draw: Bool
  ) -> Result {
    let renderer = OffscreenRenderer(pointSize: RecordingBarMetrics.canvasSize, scale: 2)
    let bar = RecordingBarLayer()
    bar.anchorPoint = .zero
    bar.material = .solid
    bar.renderScale = 2
    renderer.stage.addSublayer(bar)
    let driver = DemoDriver(script: script)
    let dt = 1 / fps
    var clock = 0.0
    while clock < warmUp {
      driver.advance(by: dt)
      bar.apply(driver.model.makeFrame())
      clock += dt
    }
    CATransaction.flush()

    let frames = Int(seconds * fps)
    var total = 0.0
    var worst = 0.0
    let cpuStart = cpuSeconds()
    let wallStart = CACurrentMediaTime()
    for index in 0..<frames {
      let began = CACurrentMediaTime()
      driver.advance(by: dt)
      bar.apply(driver.model.makeFrame())
      CATransaction.flush()
      if draw { renderer.renderOnly(time: Movies.clockOrigin + clock) }
      clock += dt
      let spent = CACurrentMediaTime() - began
      total += spent
      worst = max(worst, spent)
      let deadline = wallStart + Double(index + 1) * dt
      let wait = deadline - CACurrentMediaTime()
      if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
    let wall = CACurrentMediaTime() - wallStart
    return Result(
      cpuPercent: (cpuSeconds() - cpuStart) / wall * 100,
      meanMicros: total / Double(frames) * 1e6,
      worstMicros: worst * 1e6
    )
  }

  static func main() {
    print("Recording bar frame cost, no window. CPU is percent of one core for this process.")
    print("phase                       rate   update            update + draw (upper bound)")
    let cases: [(String, DemoDriver.Script, Double)] = [
      ("speaking", speakingScript(), 2.0),
      ("transcribing", processingScript(), 3.4)
    ]
    for (name, script, warmUp) in cases {
      for fps in [60.0, 120.0] {
        let update = run(script: script, warmUp: warmUp, fps: fps, seconds: 6, draw: false)
        let drawn = run(script: script, warmUp: warmUp, fps: fps, seconds: 6, draw: true)
        let line = String(
          format: "%@ %3.0f Hz  %4.1f%%  %4.0f us (worst %4.0f)   %4.1f%%  %4.0f us (worst %4.0f)",
          name.padding(toLength: 26, withPad: " ", startingAt: 0), fps,
          update.cpuPercent, update.meanMicros, update.worstMicros,
          drawn.cpuPercent, drawn.meanMicros, drawn.worstMicros
        )
        print(line)
      }
    }

    // Silence: the model reports idle, the view stops its display link and Core
    // Animation carries the breath. All that is left is one clock tick a second.
    let driver = DemoDriver(script: silentScript())
    var clock = 0.0
    var idleAt: Double?
    while clock < 12, idleAt == nil {
      driver.advance(by: 1.0 / 60)
      clock += 1.0 / 60
      if clock > 2.2, driver.model.activity == .idle { idleAt = clock }
    }
    if let idleAt {
      let bar = RecordingBarLayer()
      let cpuStart = cpuSeconds()
      let wallStart = CACurrentMediaTime()
      for second in 1...5 {
        driver.model.advance(by: 1)
        bar.updateClock(driver.model.makeFrame())
        CATransaction.flush()
        let wait = wallStart + Double(second) - CACurrentMediaTime()
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
      }
      let percent = (cpuSeconds() - cpuStart) / (CACurrentMediaTime() - wallStart) * 100
      print(String(
        format: "listening in silence        display link stops %.1f s after the last sound; then 1 tick/s = %.2f%%",
        idleAt - 2.1, percent
      ))
    } else {
      print("listening in silence        the model never reported idle (unexpected)")
    }
  }
}
