import AppKit
import RecordingBar

// RecordingBarDemo
//   (no arguments)            open the live demo window
//   render --out DIR [what]   render proof offscreen: hero, hero-light, montage, reduce-motion,
//                             stills, compare, breath-check, all
//   bench                     measure frame cost with no window

let arguments = Array(CommandLine.arguments.dropFirst())

func value(after flag: String) -> String? {
  guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
  return arguments[index + 1]
}

let ffmpegPath = value(after: "--ffmpeg")
  ?? ["\(NSHomeDirectory())/.local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }
  ?? "ffmpeg"

switch arguments.first {
case "render":
  let out = URL(fileURLWithPath: value(after: "--out") ?? "recording-bar-proof")
  let what = arguments.dropFirst().first { !$0.hasPrefix("--") && $0 != value(after: "--out") && $0 != value(after: "--probe") } ?? "all"
  let probes = (value(after: "--probe") ?? "").split(separator: ",").compactMap { Double($0) }
  Proof.render(what: what, to: out, ffmpeg: ffmpegPath, probes: probes)
case "bench":
  Bench.main()
case nil:
  MainActor.assumeIsolated { LiveDemo.run() }
default:
  print("usage: RecordingBarDemo [render --out DIR [hero|hero-light|montage|reduce-motion|stills|compare|all] | bench]")
}
