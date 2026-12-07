import Foundation
import CoreGraphics
import Darwin
import RecordingBarNeon

/// Measures real CPU time (user + system via `getrusage`) and per-frame render time
/// for speaking (60 fps & 120 fps), silent listening (24 fps throttled), and Reduce Motion idle (0 fps).
func runBenchmark() {
    let scale: CGFloat = 2.0
    let w = Int(RecordingBarMetrics.hostWidth * scale)
    let h = Int(RecordingBarMetrics.hostHeight * scale)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: colorSpace, bitmapInfo: bitmapInfo)!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    let bounds = CGRect(x: 0, y: 0, width: RecordingBarMetrics.hostWidth, height: RecordingBarMetrics.hostHeight)
    let renderer = RecordingBarRenderer()

    func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let u = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let s = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return u + s
    }

    func measure(label: String, fps: Int, simulatedSeconds: Double, speaking: Bool, reduceMotion: Bool = false, softwareShadow: Bool = false) {
        let model = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark, reduceMotion: reduceMotion))
        model.transition(to: .listening, mode: .dictation())
        for _ in 0..<40 { model.step(dt: 1.0 / 60.0) }

        let totalFrames = Int(simulatedSeconds * Double(fps))
        let dt = 1.0 / Double(fps)
        var maxFrameMs = 0.0

        // Warmup
        for _ in 0..<20 {
            if speaking { model.pushAudioLevel(0.65) }
            model.step(dt: dt)
            ctx.clear(bounds)
            renderer.draw(in: ctx, bounds: bounds, model: model, drawShadow: softwareShadow)
        }

        let startCPU = cpuSeconds()
        let startWall = CFAbsoluteTimeGetCurrent()
        var drawnFrames = 0

        for i in 0..<totalFrames {
            let fStart = CFAbsoluteTimeGetCurrent()
            if speaking {
                let t = Double(i) * dt
                if i % max(1, fps / 30) == 0 {
                    model.pushAudioLevel(SyntheticSpeech.level(at: t.truncatingRemainder(dividingBy: 9.0), syllables: SyntheticSpeech.heroSpeechSyllables))
                }
            }
            let preferred = model.preferredFrameRate
            if preferred == 0 {
                continue
            }
            model.step(dt: dt)
            let dirty = renderer.layoutFrames(for: model, in: bounds).pillFrame.insetBy(dx: softwareShadow ? -24 : -4, dy: softwareShadow ? -24 : -4)
            ctx.clear(dirty)
            renderer.draw(in: ctx, bounds: bounds, model: model, drawShadow: softwareShadow)
            drawnFrames += 1
            let fMs = (CFAbsoluteTimeGetCurrent() - fStart) * 1000.0
            if fMs > maxFrameMs { maxFrameMs = fMs }
        }

        let elapsedCPU = cpuSeconds() - startCPU
        let elapsedWall = CFAbsoluteTimeGetCurrent() - startWall
        let avgFrameMs = drawnFrames > 0 ? (elapsedWall * 1000.0 / Double(drawnFrames)) : 0.0
        let corePercent = (elapsedCPU / simulatedSeconds) * 100.0

        print(String(
            format: "%-38s | drawn=%4d | avg=%.3f ms/frame | max=%.3f ms | CPU=%.2f%% of 1 core | max sustainable=%.0f fps",
            (label as NSString).utf8String!,
            drawnFrames,
            avgFrameMs,
            maxFrameMs,
            corePercent,
            drawnFrames > 0 ? (1000.0 / max(0.001, avgFrameMs)) : 0
        ))
    }

    print("=== RecordingBarNeon Performance Benchmark (2x Retina \(w)×\(h) px) ===")
    measure(label: "Live Speaking @ 60 fps (GPU shadow)", fps: 60, simulatedSeconds: 10.0, speaking: true, softwareShadow: false)
    measure(label: "Live Speaking @ 120 fps (ProMotion)", fps: 120, simulatedSeconds: 10.0, speaking: true, softwareShadow: false)
    measure(label: "Live Silence @ 24 fps idle", fps: 24, simulatedSeconds: 10.0, speaking: false, softwareShadow: false)
    measure(label: "Live Reduce Motion Silence (paused)", fps: 60, simulatedSeconds: 10.0, speaking: false, reduceMotion: true, softwareShadow: false)
    measure(label: "Offscreen Speaking @ 60 fps (CPU shdw)", fps: 60, simulatedSeconds: 10.0, speaking: true, softwareShadow: true)
}

// MARK: - CLI Entrypoint

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--live") {
    MainActor.assumeIsolated {
        LiveDemoApp.run()
    }
} else if args.contains("--benchmark") {
    runBenchmark()
} else if args.contains("--render-all") {
    let outIndex = args.firstIndex(of: "--out").map { $0 + 1 }
    let outPath: String
    if let idx = outIndex, idx < args.count {
        outPath = args[idx]
    } else {
        outPath = FileManager.default.currentDirectoryPath + "/ui-audit/recording-bar-neon"
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let ffmpeg = ProcessInfo.processInfo.environment["FFMPEG_PATH"] ?? "\(home)/.local/bin/ffmpeg"
    let studio = OffscreenStudio(outputDir: URL(fileURLWithPath: outPath, isDirectory: true), ffmpegPath: ffmpeg)
    do {
        try studio.renderAll()
    } catch {
        fputs("Render error: \(error)\n", stderr)
        exit(1)
    }
} else {
    print("""
    RecordingBarDemo — Gemini Neon Take

    Usage:
      RecordingBarDemo --live                        Open the live interactive macOS demo window
      RecordingBarDemo --render-all [--out <dir>]    Render all offscreen videos, GIF, and stills
      RecordingBarDemo --benchmark                   Run CPU and frame-time benchmark (60/120/idle)
    """)
}
