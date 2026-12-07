import AppKit
import QuartzCore
import RecordingBar

/// Headless measurement of the live code path: the real `RecordingBarView` (model step,
/// CG drawing into its layers, CA commit) driven by a real display link, with the same
/// adaptive frame rate the live view uses. No window is ever shown.
@MainActor
final class Bench: NSObject {
  struct Phase {
    let name: String
    let seconds: Double
    let setup: (Bench) -> Void
  }

  let model = RecordingBarModel()
  lazy var view = RecordingBarView(model: model)
  var link: CADisplayLink?
  var last: CFTimeInterval = 0
  var phaseStart: CFTimeInterval = 0
  var callbacks = 0
  var workTimes: [Double] = []
  var voice: SyntheticVoice?
  var voiceOffset = 0.0
  var nextMeter = 0.0

  /// Cost of each piece in isolation, speaking, averaged over 3000 frames.
  static func breakdown() {
    let model = RecordingBarModel()
    var player = ScriptPlayer(script: .hero, model: model)
    player.advance(to: 1.6)
    let ctx = Canvas.context(pixels: (640, 168))
    Canvas.flipped(ctx, heightPx: 168, scale: 2)
    let anchor = CGPoint(x: 160, y: 14)
    let r = BarRenderer(appearance: .dark, backing: .externalMaterial, scale: 2)
    var tModel = 0.0, tDraw = 0.0, tFull = 0.0
    var strokes = 0
    var t = 1.6
    for _ in 0..<3000 {
      t += 1.0 / 120
      if t > 12 { t = 1.6; player = ScriptPlayer(script: .hero, model: model) }
      let a = CACurrentMediaTime()
      player.advance(to: t, step: 1.0 / 120)
      let f = model.frame()
      let b = CACurrentMediaTime()
      strokes += r.stringStrokes(f, anchor: anchor).count
      let c = CACurrentMediaTime()
      r.drawContent(f, anchor: anchor, in: ctx)
      let d = CACurrentMediaTime()
      tModel += b - a; tDraw += c - b; tFull += d - c
    }
    print(String(format: "per frame (isolated): model %.3f ms, string stroke paths %.3f ms"
                 + " (%.1f strokes avg), CG content redraw when it happens %.3f ms",
                 tModel / 3, tDraw / 3, Double(strokes) / 3000, tFull / 3))
  }

  static func run() {
    breakdown()
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let bench = Bench()
    bench.go()
  }

  func go() {
    view.prepareForOffscreen(scale: 2)
    guard let screen = NSScreen.main else { print("no screen"); return }
    let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
    l.preferredFrameRateRange = full
    l.add(to: .main, forMode: .common)
    link = l
    let maxFps = screen.maximumFramesPerSecond
    print("screen max \(maxFps) fps, scale 2, \(ProcessInfo.processInfo.activeProcessorCount) cores")

    let phases: [Phase] = [
      Phase(name: "warm-up", seconds: 2) { b in
        b.model.setState(.listening)
        b.voice = Script.hero.voice; b.voiceOffset = 1.6 - b.now; b.nextMeter = 1.6
      },
      Phase(name: "speaking (phrases, pauses, shout, whisper)", seconds: 10.6) { b in
        b.voice = Script.hero.voice; b.voiceOffset = 1.6 - b.now; b.nextMeter = 1.6
      },
      Phase(name: "silence: ring-down, first 1.5 s", seconds: 1.5) { b in
        b.voice = nil
      },
      Phase(name: "silence: settled (breathing only)", seconds: 6) { _ in },
      Phase(name: "transition: stop -> processing, 0.8 s", seconds: 0.8) { b in
        b.model.setState(.processing)
      },
      Phase(name: "processing (steady)", seconds: 3) { _ in },
      Phase(name: "transition: done + dismiss, 2 s", seconds: 2) { b in
        b.model.setState(.done)
      },
      Phase(name: "hidden (display link paused)", seconds: 4) { _ in },
    ]
    print(String(repeating: "-", count: 96))
    print("phase".padding(toLength: 44, withPad: " ", startingAt: 0),
          "cpu % core", " frames/s", "  work p50 ms", " p99 ms", " max ms")
    for phase in phases {
      phase.setup(self)
      link?.isPaused = false
      last = 0
      callbacks = 0
      workTimes.removeAll()
      let cpu0 = Self.cpuSeconds()
      let wall0 = CACurrentMediaTime()
      phaseStart = wall0
      RunLoop.main.run(until: Date().addingTimeInterval(phase.seconds))
      let wall = CACurrentMediaTime() - wall0
      let cpu = Self.cpuSeconds() - cpu0
      let sorted = workTimes.sorted()
      func pct(_ p: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 1000
      }
      if phase.name == "warm-up" { continue }
      print(phase.name.padding(toLength: 44, withPad: " ", startingAt: 0),
            String(format: "%9.2f %9.1f %13.3f %7.3f %7.3f", cpu / wall * 100,
                   Double(callbacks) / wall, pct(0.5), pct(0.99), sorted.last.map { $0 * 1000 } ?? 0))
    }
    print(String(repeating: "-", count: 96))
    print("drew into layers: \(view.hasDrawnContent)")
  }

  var now: Double { CACurrentMediaTime() }
  /// BENCH_FPS=60 caps the full rate (as on a 60 Hz display); default follows the screen.
  let full: CAFrameRateRange = {
    let cap = Float(ProcessInfo.processInfo.environment["BENCH_FPS"] ?? "") ?? 120
    return CAFrameRateRange(minimum: min(60, cap), maximum: cap, preferred: cap)
  }()

  @objc func tick(_ l: CADisplayLink) {
    let t = l.timestamp
    let dt = last == 0 ? 1.0 / 60 : t - last
    last = t
    callbacks += 1
    let start = CACurrentMediaTime()
    if let voice {
      let vt = now + voiceOffset
      if nextMeter < vt - 1 { nextMeter = vt }
      while nextMeter <= vt {
        view.setLevel(voice.meter(nextMeter, window: 1 / 30))
        nextMeter += 1.0 / 30
      }
    }
    let demand = view.advance(dt)
    workTimes.append(CACurrentMediaTime() - start)
    switch demand {
    case .none:
      l.isPaused = true
    case .low:
      l.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
    case .full:
      l.preferredFrameRateRange = full
    }
  }

  static func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
    let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    return user + sys
  }
}
