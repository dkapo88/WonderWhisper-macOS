import AppKit
import RecordingBar

// RecordingBarDemo live             open the real bar + a control window (for a person to run)
// RecordingBarDemo render <dir>     offscreen videos and stills (never shows a window)
// RecordingBarDemo stills <dir>     only the stills
// RecordingBarDemo bench            CPU and frame-rate measurement, headless

let args = CommandLine.arguments.dropFirst()
let command = args.first ?? "live"

func outDir(_ fallback: String = "ui-audit/recording-bar-opus") -> String {
  let dir = args.dropFirst().first ?? fallback
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  return dir
}

switch command {
case "stills":
  let dir = outDir()
  Stills.renderAll(dir: dir)
  Stills.reduceMotion(dir: dir)
  Stills.sizeComparison(path: "\(dir)/size-comparison.png")
case "render":
  let dir = outDir()
  let which = Set(args.dropFirst(2))
  func want(_ s: String) -> Bool { which.isEmpty || which.contains(s) }
  if want("stills") {
    Stills.renderAll(dir: dir)
    Stills.reduceMotion(dir: dir)
    Stills.sizeComparison(path: "\(dir)/size-comparison.png")
  }
  if want("hero") {
    Render.hero(script: .hero, reduceMotion: false, appearance: .dark, backdrop: .neutral,
                out: "\(dir)/hero.mp4", label: "dark · 60 fps · 2× scale")
  }
  if want("hero-light") {
    Render.hero(script: .hero, reduceMotion: false, appearance: .light, backdrop: .bright,
                out: "\(dir)/hero-light.mp4", label: "light · 60 fps · 2× scale")
  }
  if want("reduce-motion") {
    Render.hero(script: .hero, reduceMotion: true, appearance: .dark, backdrop: .neutral,
                out: "\(dir)/reduce-motion.mp4", label: "Reduce Motion · dark")
  }
  if want("hero-10hz") {
    Render.hero(script: .hero, reduceMotion: false, appearance: .dark, backdrop: .neutral,
                out: "\(dir)/hero-meter-10hz.mp4", label: "meter at 10 Hz (app streaming rate)",
                meterHz: 10)
  }
  if want("montage") {
    Render.montage(out: "\(dir)/appearance-wallpaper-montage.mp4", stillsDir: dir)
  }
case "bench":
  MainActor.assumeIsolated { Bench.run() }
case "live":
  MainActor.assumeIsolated { LiveDemo.run() }
default:
  print("usage: RecordingBarDemo [live | render <dir> [hero|hero-light|reduce-motion|montage|stills] | stills <dir> | bench]")
}
