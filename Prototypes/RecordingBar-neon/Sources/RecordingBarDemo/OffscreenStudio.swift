import Foundation
import CoreGraphics
import CoreImage
import CoreText
import ImageIO
import UniformTypeIdentifiers
import AppKit
import RecordingBarNeon

/// Headless offscreen frame renderer and ffmpeg encoder producing every visual proof artifact
/// under `ui-audit/recording-bar-neon/` without ever opening a visible window.
public final class OffscreenStudio {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let renderer = RecordingBarRenderer()
    private let ffmpegPath: String
    private let outputDir: URL

    private let captionFont = NSFont.systemFont(ofSize: 11.5, weight: .medium) as CTFont
    private let titleFont = NSFont.systemFont(ofSize: 13.0, weight: .semibold) as CTFont
    private let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium) as CTFont

    public init(outputDir: URL, ffmpegPath: String) {
        self.outputDir = outputDir
        self.ffmpegPath = ffmpegPath
    }

    public func renderAll() throws {
        let fm = FileManager.default
        let stillsDir = outputDir.appendingPathComponent("stills", isDirectory: true)
        try fm.createDirectory(at: stillsDir, withIntermediateDirectories: true)

        print("1/6 Rendering hero video (25s @ 60fps, 2x scale)...")
        let heroURL = outputDir.appendingPathComponent("hero.mp4")
        try renderHeroVideo(to: heroURL)

        print("2/6 Encoding hero GIF (< 8 MB)...")
        let gifURL = outputDir.appendingPathComponent("hero.gif")
        try encodeHeroGIF(from: heroURL, to: gifURL)

        print("3/6 Rendering Light/Dark & Bright/Dark/Busy backdrops montage (14s @ 60fps, 2x)...")
        let montageURL = outputDir.appendingPathComponent("backdrops-montage.mp4")
        try renderBackdropsMontage(to: montageURL)

        print("4/6 Rendering Reduce Motion & Reduce Transparency clip (12s @ 60fps, 2x)...")
        let rmURL = outputDir.appendingPathComponent("reduce-motion.mp4")
        try renderReduceMotionClip(to: rmURL)

        print("5/6 Rendering high-DPI stills of every state + contact sheet...")
        try renderAllStateStills(to: stillsDir)

        print("6/6 Rendering exact 2x size comparison still (Today vs Gemini Neon)...")
        try renderSizeComparisonStill(to: outputDir.appendingPathComponent("size-comparison.png"))

        print("All artifacts written to: \(outputDir.path)")
    }

    // MARK: - (a) Hero Video (25.0s, 60fps, 2x Scale: True Size + Zoomed Macro Inset)

    private func renderHeroVideo(to url: URL) throws {
        // Logical 640 × 360 pt -> 1280 × 720 px at 2x scale (crisp HD 720p @ 60fps).
        let ptSize = CGSize(width: 640, height: 360)
        let scale: CGFloat = 2.0
        let pxW = Int(ptSize.width * scale)
        let pxH = Int(ptSize.height * scale)

        let backdrop = makeBackdropImage(kind: .neutralStudio, sizePt: ptSize, scale: scale)
        let blurredBackdrop = blurImage(backdrop, radius: 14 * scale)

        let model = RecordingBarModel(
            appearance: RecordingBarAppearance(colorScheme: .dark),
            mode: .dictation(label: "Dictation")
        )
        model.autoDetectSpeech = true

        let duration: Double = 25.0
        let fps: Int = 60
        let totalFrames = Int(duration * Double(fps))
        let dt = 1.0 / Double(fps)

        let pipe = try FFmpegPipe(outputURL: url, width: pxW, height: pxH, fps: fps, ffmpegPath: ffmpegPath, crf: 17)
        let ctx = makeBitmapContext(width: pxW, height: pxH, scale: scale)

        var lastMeterTick: Double = -1.0

        for frame in 0..<totalFrames {
            let t = Double(frame) * dt

            // Scripted full lifecycle timeline (25.0s):
            // 0.00 - 0.35: hidden before appear
            // 0.35 - 1.95: Appear + Mode Banner bloom ("Dictation") -> settles to 124×28 pt Listening
            // 1.95 - 12.80: Listening + Synthetic Speech (phrase 1, pause, whisper, loud burst, hover timer at 9.8-12.1)
            // 12.80 - 14.30: Paused
            // 14.30 - 16.50: Processing ("Transcribing")
            // 16.50 - 18.20: Done ("Inserted")
            // 18.20 - 19.60: Interruptible jump -> Command mode appear + speaking
            // 19.60 - 21.30: Interrupt mid-speech -> Error ("No speech") with tactile shudder
            // 21.30 - 22.70: Interrupt -> Listening briefly, then Cancelled
            // 22.70 - 23.90: Cancelled -> Dismissing
            // 23.90 - 25.00: Clean idle desktop settle

            let caption = driveHeroTimeline(t: t, model: model, lastMeterTick: &lastMeterTick)
            model.step(dt: dt)

            // Draw neutral desktop backdrop + subtle macOS menu bar strip
            drawBackdrop(backdrop, in: ctx, sizePt: ptSize)
            drawMenuBarStrip(in: ctx, width: ptSize.width, isDark: true)

            // 1. True-size bar positioned exactly 6 pt below the 26 pt menu bar at top-centre.
            let hostW = RecordingBarMetrics.hostWidth
            let hostH = RecordingBarMetrics.hostHeight
            let trueBarOrigin = CGPoint(
                x: (ptSize.width - hostW) * 0.5,
                y: 26 + 6 - RecordingBarMetrics.shadowPadding
            )
            ctx.saveGState()
            ctx.translateBy(x: trueBarOrigin.x, y: trueBarOrigin.y)
            let cropInImage = CGRect(
                x: trueBarOrigin.x * scale,
                y: trueBarOrigin.y * scale,
                width: hostW * scale,
                height: hostH * scale
            )
            renderer.draw(
                in: ctx,
                bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH),
                model: model,
                drawGlassBody: true,
                blurredBackdrop: blurredBackdrop,
                backdropScale: scale,
                backdropBoundsInImage: cropInImage
            )
            ctx.restoreGState()

            // Subtle true-size annotation tick
            drawLabel(
                "1:1 true size · \(Int(round(model.widthSpring.value)))×\(Int(round(model.heightSpring.value))) pt",
                in: ctx,
                font: monoFont,
                color: RecordingBarPalette.rgba(0.75, 0.79, 0.86, 0.60),
                x: ptSize.width * 0.5,
                y: 74,
                centered: true
            )

            // 2. Zoomed Macro Inset Card (2.4× magnification) in lower stage
            let insetRect = CGRect(x: 56, y: 102, width: ptSize.width - 112, height: 210)
            drawInsetCard(in: ctx, rect: insetRect, title: "2.4× detail")

            let zoom: CGFloat = 2.4
            ctx.saveGState()
            let insetClip = CGPath(roundedRect: insetRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
            ctx.addPath(insetClip)
            ctx.clip()
            ctx.translateBy(x: insetRect.midX, y: insetRect.midY + 6)
            ctx.scaleBy(x: zoom, y: zoom)
            ctx.translateBy(x: -hostW * 0.5, y: -hostH * 0.5)
            renderer.draw(
                in: ctx,
                bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH),
                model: model,
                drawGlassBody: true
            )
            ctx.restoreGState()

            // Bottom state phase caption + subtle timeline progress bar
            drawBottomCaption(in: ctx, sizePt: ptSize, caption: caption, progress: CGFloat(t / duration))

            try pipe.writeFrame(from: ctx)
        }

        try pipe.finish()
    }

    private func driveHeroTimeline(t: Double, model: RecordingBarModel, lastMeterTick: inout Double) -> String {
        let eps = 0.0085
        func at(_ target: Double) -> Bool { abs(t - target) < eps }

        if at(0.35) {
            model.transition(to: .appearing, mode: .dictation(label: "Dictation"))
        } else if at(12.80) {
            model.interaction.isBarHovered = false
            model.transition(to: .paused)
        } else if at(14.30) {
            model.transition(to: .processing(label: "Transcribing"))
        } else if at(16.50) {
            model.transition(to: .done(label: "Inserted"))
        } else if at(18.20) {
            // Interrupt directly from Done into Command mode!
            model.transition(to: .appearing, mode: .command(label: "Command"))
        } else if at(19.75) {
            // Interrupt mid-speech directly into Error!
            model.transition(to: .error(message: "No speech"))
        } else if at(21.45) {
            model.transition(to: .listening, mode: .dictation(label: "Dictation"))
        } else if at(22.10) {
            model.transition(to: .cancelled)
        } else if at(23.15) {
            model.transition(to: .dismissing)
        } else if at(23.70) {
            model.transition(to: .hidden)
        }

        // Simulate pointer hovering over the bar to reveal Extra #2 (Elapsed Timer) at 10.1s...12.3s
        model.interaction.isBarHovered = (t >= 10.10 && t <= 12.30)
        model.interaction.isFinishHovered = (t >= 11.40 && t <= 12.10)

        // Feed realistic ~30 Hz audio meter readings during speech segments
        if t - lastMeterTick >= (1.0 / 30.0) - 0.001 {
            lastMeterTick = t
            if t >= 1.65 && t < 12.80 {
                let speechT = t - 1.65
                model.pushAudioLevel(SyntheticSpeech.level(at: speechT, syllables: SyntheticSpeech.heroSpeechSyllables))
            } else if t >= 18.60 && t < 19.75 {
                let speechT = t - 18.30
                model.pushAudioLevel(SyntheticSpeech.level(at: speechT, syllables: SyntheticSpeech.loopSpeechSyllables))
            }
        }

        switch t {
        case ..<0.35: return "Idle · Hidden"
        case 0.35..<1.55: return "Appear · Mode Bloom (Dictation)"
        case 1.55..<2.45: return "Listening · Silence Glint (124×28 pt)"
        case 2.45..<4.65: return "Speaking · Conversational Speech"
        case 4.65..<5.50: return "Listening · Breathing Pause"
        case 5.50..<7.25: return "Speaking · Soft Whisper"
        case 7.25..<10.10: return "Speaking · Loud Emphatic Burst"
        case 10.10..<12.35: return "Speaking · Hover Elapsed Timer (Extra #2)"
        case 12.35..<12.80: return "Speaking · Settling Back to 124×28 pt"
        case 12.80..<14.30: return "Paused · Muted State"
        case 14.30..<16.50: return "Processing · Prism Helix (Transcribing)"
        case 16.50..<18.20: return "Done · Checkmark & Rim Sweep (Inserted)"
        case 18.20..<19.75: return "Interrupt → Command Mode (Iris Accent)"
        case 19.75..<21.45: return "Interrupt → Error (Damped Shudder)"
        case 21.45..<22.10: return "Interrupt → Listening"
        case 22.10..<23.15: return "Cancelled · Slack Collapse"
        case 23.15..<23.75: return "Dismiss · Smooth Retraction"
        default: return "Hidden · 0% Idle CPU"
        }
    }

    // MARK: - (b) Light & Dark over Bright, Dark, and Busy Backdrops (2×3 Live Montage)

    private func renderBackdropsMontage(to url: URL) throws {
        // 2×3 grid: 3 columns (Bright White, Deep Dark, Busy Colorful) × 2 rows (Dark Mode, Light Mode)
        let ptSize = CGSize(width: 720, height: 420)
        let scale: CGFloat = 2.0
        let pxW = Int(ptSize.width * scale)
        let pxH = Int(ptSize.height * scale)

        let cellW = ptSize.width / 3.0
        let cellH = ptSize.height / 2.0

        struct CellSpec {
            let col: Int
            let row: Int
            let title: String
            let scheme: RecordingBarAppearance.ColorScheme
            let kind: BackdropKind
        }

        let specs: [CellSpec] = [
            CellSpec(col: 0, row: 0, title: "Dark Bar · Bright Backdrop", scheme: .dark, kind: .brightWhite),
            CellSpec(col: 1, row: 0, title: "Dark Bar · Dark Backdrop", scheme: .dark, kind: .deepDark),
            CellSpec(col: 2, row: 0, title: "Dark Bar · Busy Backdrop", scheme: .dark, kind: .busyEditorial),
            CellSpec(col: 0, row: 1, title: "Light Bar · Bright Backdrop", scheme: .light, kind: .brightWhite),
            CellSpec(col: 1, row: 1, title: "Light Bar · Dark Backdrop", scheme: .light, kind: .deepDark),
            CellSpec(col: 2, row: 1, title: "Light Bar · Busy Backdrop", scheme: .light, kind: .busyEditorial)
        ]

        let cellSizePt = CGSize(width: cellW, height: cellH)
        let cellBackdrops = specs.map { makeBackdropImage(kind: $0.kind, sizePt: cellSizePt, scale: scale) }
        let cellBlurred = cellBackdrops.map { blurImage($0, radius: 13 * scale) }
        let models = specs.map { spec in
            RecordingBarModel(
                appearance: RecordingBarAppearance(colorScheme: spec.scheme),
                mode: .dictation(label: "Dictation")
            )
        }

        let duration: Double = 14.0
        let fps: Int = 60
        let totalFrames = Int(duration * Double(fps))
        let dt = 1.0 / Double(fps)

        let pipe = try FFmpegPipe(outputURL: url, width: pxW, height: pxH, fps: fps, ffmpegPath: ffmpegPath, crf: 18)
        let ctx = makeBitmapContext(width: pxW, height: pxH, scale: scale)
        var lastMeterTick = -1.0

        for frame in 0..<totalFrames {
            let t = Double(frame) * dt
            let eps = 0.0085
            func at(_ target: Double) -> Bool { abs(t - target) < eps }

            for m in models {
                if at(0.25) {
                    m.transition(to: .appearing, mode: .dictation(label: "Dictation"))
                } else if at(7.50) {
                    m.transition(to: .processing(label: "Transcribing"))
                } else if at(9.50) {
                    m.transition(to: .done(label: "Inserted"))
                } else if at(11.10) {
                    m.transition(to: .error(message: "No speech"))
                } else if at(12.60) {
                    m.transition(to: .dismissing)
                }
            }

            if t - lastMeterTick >= (1.0 / 30.0) - 0.001 {
                lastMeterTick = t
                if t >= 1.40 && t < 7.50 {
                    let level = SyntheticSpeech.level(at: (t - 1.40).truncatingRemainder(dividingBy: 4.5), syllables: SyntheticSpeech.loopSpeechSyllables)
                    for m in models { m.pushAudioLevel(level) }
                }
            }

            for m in models { m.step(dt: dt) }

            for (idx, spec) in specs.enumerated() {
                let cellRect = CGRect(x: CGFloat(spec.col) * cellW, y: CGFloat(spec.row) * cellH, width: cellW, height: cellH)
                ctx.saveGState()
                ctx.clip(to: cellRect)
                ctx.translateBy(x: cellRect.minX, y: cellRect.minY)
                drawBackdrop(cellBackdrops[idx], in: ctx, sizePt: cellSizePt)

                let hostW = RecordingBarMetrics.hostWidth
                let hostH = RecordingBarMetrics.hostHeight
                let barOrigin = CGPoint(x: (cellW - hostW) * 0.5, y: (cellH - hostH) * 0.5 - 6)
                ctx.saveGState()
                ctx.translateBy(x: barOrigin.x, y: barOrigin.y)
                renderer.draw(
                    in: ctx,
                    bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH),
                    model: models[idx],
                    drawGlassBody: true,
                    blurredBackdrop: cellBlurred[idx],
                    backdropScale: scale,
                    backdropBoundsInImage: CGRect(
                        x: barOrigin.x * scale,
                        y: barOrigin.y * scale,
                        width: hostW * scale,
                        height: hostH * scale
                    )
                )
                ctx.restoreGState()

                // High-contrast label pill at bottom of each cell
                let pillBg = spec.kind == .brightWhite
                    ? RecordingBarPalette.rgba(0.08, 0.10, 0.14, 0.72)
                    : RecordingBarPalette.rgba(0.06, 0.07, 0.10, 0.78)
                let labelRect = CGRect(x: 10, y: cellH - 28, width: cellW - 20, height: 18)
                ctx.setFillColor(pillBg)
                ctx.addPath(CGPath(roundedRect: labelRect, cornerWidth: 9, cornerHeight: 9, transform: nil))
                ctx.fillPath()
                drawLabel(
                    spec.title,
                    in: ctx,
                    font: monoFont,
                    color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.92),
                    x: cellW * 0.5,
                    y: cellH - 19,
                    centered: true
                )
                ctx.restoreGState()
            }

            // Crisp 1pt grid dividers
            ctx.setStrokeColor(RecordingBarPalette.rgba(0.5, 0.53, 0.58, 0.35))
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: cellW, y: 0)); ctx.addLine(to: CGPoint(x: cellW, y: ptSize.height))
            ctx.move(to: CGPoint(x: cellW * 2, y: 0)); ctx.addLine(to: CGPoint(x: cellW * 2, y: ptSize.height))
            ctx.move(to: CGPoint(x: 0, y: cellH)); ctx.addLine(to: CGPoint(x: ptSize.width, y: cellH))
            ctx.strokePath()

            try pipe.writeFrame(from: ctx)
        }

        try pipe.finish()
    }

    // MARK: - (c) Reduce Motion + Reduce Transparency Clip (12s @ 60fps, 2x)

    private func renderReduceMotionClip(to url: URL) throws {
        let ptSize = CGSize(width: 600, height: 320)
        let scale: CGFloat = 2.0
        let pxW = Int(ptSize.width * scale)
        let pxH = Int(ptSize.height * scale)

        let backdrop = makeBackdropImage(kind: .neutralStudio, sizePt: ptSize, scale: scale)

        let rmDark = RecordingBarModel(
            appearance: RecordingBarAppearance(colorScheme: .dark, reduceMotion: true, reduceTransparency: false)
        )
        let rmOpaqueLight = RecordingBarModel(
            appearance: RecordingBarAppearance(colorScheme: .light, reduceMotion: true, reduceTransparency: true, increaseContrast: true)
        )

        let duration: Double = 12.0
        let fps: Int = 60
        let totalFrames = Int(duration * Double(fps))
        let dt = 1.0 / Double(fps)

        let pipe = try FFmpegPipe(outputURL: url, width: pxW, height: pxH, fps: fps, ffmpegPath: ffmpegPath, crf: 18)
        let ctx = makeBitmapContext(width: pxW, height: pxH, scale: scale)
        var lastMeterTick = -1.0

        for frame in 0..<totalFrames {
            let t = Double(frame) * dt
            let eps = 0.0085
            func at(_ target: Double) -> Bool { abs(t - target) < eps }

            for m in [rmDark, rmOpaqueLight] {
                if at(0.30) { m.transition(to: .appearing, mode: .dictation(label: "Dictation")) }
                else if at(5.80) { m.transition(to: .processing(label: "Transcribing")) }
                else if at(7.50) { m.transition(to: .done(label: "Inserted")) }
                else if at(9.00) { m.transition(to: .error(message: "No speech")) }
                else if at(10.50) { m.transition(to: .dismissing) }
            }

            if t - lastMeterTick >= (1.0 / 30.0) - 0.001 {
                lastMeterTick = t
                if t >= 1.25 && t < 5.80 {
                    let level = SyntheticSpeech.level(at: t - 1.25, syllables: SyntheticSpeech.loopSpeechSyllables)
                    rmDark.pushAudioLevel(level)
                    rmOpaqueLight.pushAudioLevel(level)
                }
            }

            rmDark.step(dt: dt)
            rmOpaqueLight.step(dt: dt)

            drawBackdrop(backdrop, in: ctx, sizePt: ptSize)

            drawLabel("Reduce Motion · Calm Luminance & Opacity Transitions", in: ctx, font: titleFont, color: RecordingBarPalette.rgba(0.95, 0.96, 0.99, 0.92), x: ptSize.width * 0.5, y: 26, centered: true)

            let hostW = RecordingBarMetrics.hostWidth
            let hostH = RecordingBarMetrics.hostHeight

            // Top: Dark Reduce Motion (1.5×)
            drawLabel("Dark · Reduce Motion (zero wave oscillation, bounce, or shake)", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.75, 0.79, 0.86, 0.78), x: ptSize.width * 0.5, y: 66, centered: true)
            ctx.saveGState()
            ctx.translateBy(x: ptSize.width * 0.5, y: 118)
            ctx.scaleBy(x: 1.5, y: 1.5)
            ctx.translateBy(x: -hostW * 0.5, y: -hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: rmDark)
            ctx.restoreGState()

            // Bottom: Light Reduce Motion + Reduce Transparency (1.5×)
            drawLabel("Light · Reduce Motion + Reduce Transparency (opaque high-contrast)", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.75, 0.79, 0.86, 0.78), x: ptSize.width * 0.5, y: 186, centered: true)
            ctx.saveGState()
            ctx.translateBy(x: ptSize.width * 0.5, y: 238)
            ctx.scaleBy(x: 1.5, y: 1.5)
            ctx.translateBy(x: -hostW * 0.5, y: -hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: rmOpaqueLight)
            ctx.restoreGState()

            let phase: String
            switch t {
            case ..<1.25: phase = "Appear · Pure Opacity Fade"
            case 1.25..<5.80: phase = "Listening / Speaking · Calm Core Intensity"
            case 5.80..<7.50: phase = "Processing · Gentle Breathing Bar"
            case 7.50..<9.00: phase = "Done · Static Checkmark Fade"
            case 9.00..<10.50: phase = "Error · Calm Alert Fade (No Shake)"
            default: phase = "Dismiss · Smooth Fade Out"
            }
            drawBottomCaption(in: ctx, sizePt: ptSize, caption: phase, progress: CGFloat(t / duration))

            try pipe.writeFrame(from: ctx)
        }

        try pipe.finish()
    }

    // MARK: - (d) Stills of Every State + All-States Contact Sheet

    private func renderAllStateStills(to stillsDir: URL) throws {
        struct StateStillSpec {
            let filename: String
            let title: String
            let setup: (RecordingBarModel) -> Void
        }

        let specs: [StateStillSpec] = [
            StateStillSpec(filename: "state-01-appear.png", title: "Appear · Mode Bloom (Dictation)") { m in
                m.transition(to: .appearing, mode: .dictation(label: "Dictation"))
                for _ in 0..<22 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-02-listening.png", title: "Listening · Silence (124×28 pt)") { m in
                m.transition(to: .appearing, mode: .dictation(label: "Dictation"))
                for _ in 0..<110 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-03-speaking-whisper.png", title: "Speaking · Soft Whisper") { m in
                m.transition(to: .listening, mode: .dictation(label: "Dictation"))
                for i in 0..<50 {
                    if i % 2 == 0 { m.pushAudioLevel(0.20 + 0.04 * sin(Double(i) * 0.4)) }
                    m.step(dt: 1.0 / 60.0)
                }
            },
            StateStillSpec(filename: "state-04-speaking-normal.png", title: "Speaking · Conversational") { m in
                m.transition(to: .listening, mode: .dictation(label: "Dictation"))
                for i in 0..<68 {
                    let t = 0.8 + Double(i) / 60.0
                    if i % 2 == 0 { m.pushAudioLevel(SyntheticSpeech.level(at: t, syllables: SyntheticSpeech.heroSpeechSyllables)) }
                    m.step(dt: 1.0 / 60.0)
                }
            },
            StateStillSpec(filename: "state-05-speaking-burst.png", title: "Speaking · Loud Burst (Elastic Breath)") { m in
                m.transition(to: .listening, mode: .dictation(label: "Dictation"))
                for i in 0..<56 {
                    let t = 6.05 + Double(i) / 60.0
                    if i % 2 == 0 { m.pushAudioLevel(SyntheticSpeech.level(at: t, syllables: SyntheticSpeech.heroSpeechSyllables)) }
                    m.step(dt: 1.0 / 60.0)
                }
            },
            StateStillSpec(filename: "state-06-speaking-hover-timer.png", title: "Speaking · Hover Elapsed Timer (Extra #2)") { m in
                m.transition(to: .listening, mode: .dictation(label: "Dictation"))
                for i in 0..<540 {
                    let t = Double(i) / 60.0
                    if i % 2 == 0 {
                        m.pushAudioLevel(SyntheticSpeech.level(at: t.truncatingRemainder(dividingBy: 9.0), syllables: SyntheticSpeech.heroSpeechSyllables))
                    }
                    if i == 500 {
                        m.interaction.isBarHovered = true
                        m.interaction.isFinishHovered = true
                    }
                    m.step(dt: 1.0 / 60.0)
                }
            },
            StateStillSpec(filename: "state-07-paused.png", title: "Paused / Muted") { m in
                m.transition(to: .listening, mode: .dictation(label: "Dictation"))
                for _ in 0..<30 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .paused)
                for _ in 0..<45 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-08-processing.png", title: "Processing · Prism Helix (Transcribing)") { m in
                m.transition(to: .listening)
                for _ in 0..<15 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .processing(label: "Transcribing"))
                for _ in 0..<55 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-09-done.png", title: "Done · Emerald Checkmark (Inserted)") { m in
                m.transition(to: .processing(label: "Transcribing"))
                for _ in 0..<25 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .done(label: "Inserted"))
                for _ in 0..<45 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-10-error.png", title: "Error · Crimson Alert & Shudder") { m in
                m.transition(to: .listening)
                for _ in 0..<20 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .error(message: "No speech"))
                for _ in 0..<26 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-11-cancelled.png", title: "Cancelled · Slack Collapse") { m in
                m.transition(to: .listening)
                for _ in 0..<20 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .cancelled)
                for _ in 0..<32 { m.step(dt: 1.0 / 60.0) }
            },
            StateStillSpec(filename: "state-12-dismiss.png", title: "Dismiss · Mid-Retraction") { m in
                m.transition(to: .listening)
                for _ in 0..<35 { m.step(dt: 1.0 / 60.0) }
                m.transition(to: .dismissing)
                for _ in 0..<7 { m.step(dt: 1.0 / 60.0) }
            }
        ]

        // Individual state PNGs (each shows Dark + Light stacked at crisp 2× zoomed scale + 1:1 badge)
        let scale: CGFloat = 2.0
        for spec in specs {
            let ptSize = CGSize(width: 440, height: 184)
            let ctx = makeBitmapContext(width: Int(ptSize.width * scale), height: Int(ptSize.height * scale), scale: scale)

            // Split left (dark backdrop + dark bar) & right (light backdrop + light bar)
            let halfW = ptSize.width * 0.5
            let darkBg = makeBackdropImage(kind: .deepDark, sizePt: CGSize(width: halfW, height: ptSize.height), scale: scale)
            let lightBg = makeBackdropImage(kind: .brightWhite, sizePt: CGSize(width: halfW, height: ptSize.height), scale: scale)

            ctx.saveGState()
            drawBackdrop(darkBg, in: ctx, sizePt: CGSize(width: halfW, height: ptSize.height))
            ctx.translateBy(x: halfW, y: 0)
            drawBackdrop(lightBg, in: ctx, sizePt: CGSize(width: halfW, height: ptSize.height))
            ctx.restoreGState()

            let darkModel = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark))
            let lightModel = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .light))
            spec.setup(darkModel)
            spec.setup(lightModel)

            let hostW = RecordingBarMetrics.hostWidth
            let hostH = RecordingBarMetrics.hostHeight

            // Left: Dark 1:1 + 1.25× clarity
            ctx.saveGState()
            ctx.translateBy(x: halfW * 0.5 - hostW * 0.5, y: 88 - hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: darkModel)
            ctx.restoreGState()

            // Right: Light 1:1
            ctx.saveGState()
            ctx.translateBy(x: halfW + halfW * 0.5 - hostW * 0.5, y: 88 - hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: lightModel)
            ctx.restoreGState()

            // Header bar
            ctx.setFillColor(RecordingBarPalette.rgba(0.08, 0.09, 0.12, 0.88))
            ctx.fill(CGRect(x: 0, y: 0, width: ptSize.width, height: 30))
            drawLabel(spec.title, in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: ptSize.width * 0.5, y: 15, centered: true)

            drawLabel("Dark · \(Int(round(darkModel.widthSpring.value)))×\(Int(round(darkModel.heightSpring.value))) pt", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.76, 0.80, 0.88, 0.78), x: halfW * 0.5, y: ptSize.height - 16, centered: true)
            drawLabel("Light · \(Int(round(lightModel.widthSpring.value)))×\(Int(round(lightModel.heightSpring.value))) pt", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.24, 0.28, 0.36, 0.82), x: halfW + halfW * 0.5, y: ptSize.height - 16, centered: true)

            try savePNG(from: ctx, to: stillsDir.appendingPathComponent(spec.filename))
        }

        // Contact sheet combining all 12 states (Dark left, Light right) for instant visual review
        let rowH: CGFloat = 56
        let headerH: CGFloat = 46
        let sheetW: CGFloat = 760
        let sheetH: CGFloat = headerH + CGFloat(specs.count) * rowH + 16
        let ctx = makeBitmapContext(width: Int(sheetW * scale), height: Int(sheetH * scale), scale: scale)

        // Left dark column, right light column
        let labelColW: CGFloat = 290
        let colW: CGFloat = (sheetW - labelColW) * 0.5
        ctx.setFillColor(RecordingBarPalette.rgba(0.09, 0.10, 0.13, 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: labelColW + colW, height: sheetH))
        ctx.setFillColor(RecordingBarPalette.rgba(0.95, 0.96, 0.98, 1.0))
        ctx.fill(CGRect(x: labelColW + colW, y: 0, width: colW, height: sheetH))

        drawLabel("Gemini Neon · Complete State Sheet (1:1 @ 2x)", in: ctx, font: titleFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: 18, y: 24, centered: false)
        drawLabel("Dark", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.75, 0.79, 0.86, 0.85), x: labelColW + colW * 0.5, y: 24, centered: true)
        drawLabel("Light", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.22, 0.25, 0.32, 0.85), x: labelColW + colW + colW * 0.5, y: 24, centered: true)

        let hostW = RecordingBarMetrics.hostWidth
        let hostH = RecordingBarMetrics.hostHeight

        for (i, spec) in specs.enumerated() {
            let yCenter = headerH + CGFloat(i) * rowH + rowH * 0.5
            let darkM = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark))
            let lightM = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .light))
            spec.setup(darkM)
            spec.setup(lightM)

            // Subtle row hairline
            ctx.setStrokeColor(RecordingBarPalette.rgba(0.5, 0.54, 0.60, 0.16))
            ctx.setLineWidth(0.5)
            ctx.move(to: CGPoint(x: 12, y: headerH + CGFloat(i) * rowH))
            ctx.addLine(to: CGPoint(x: sheetW - 12, y: headerH + CGFloat(i) * rowH))
            ctx.strokePath()

            drawLabel(spec.title, in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.84, 0.87, 0.92, 0.90), x: 18, y: yCenter, centered: false)

            ctx.saveGState()
            ctx.translateBy(x: labelColW + colW * 0.5 - hostW * 0.5, y: yCenter - hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: darkM)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.translateBy(x: labelColW + colW + colW * 0.5 - hostW * 0.5, y: yCenter - hostH * 0.5)
            renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: lightM)
            ctx.restoreGState()
        }

        try savePNG(from: ctx, to: stillsDir.appendingPathComponent("all-states-sheet.png"))
    }

    // MARK: - (f) Size Comparison Still: Today's Bar vs Gemini Neon at Exact Same 2x Scale

    private func renderSizeComparisonStill(to url: URL) throws {
        let ptSize = CGSize(width: 640, height: 324)
        let scale: CGFloat = 2.0
        let ctx = makeBitmapContext(width: Int(ptSize.width * scale), height: Int(ptSize.height * scale), scale: scale)

        let bg = makeBackdropImage(kind: .neutralStudio, sizePt: ptSize, scale: scale)
        drawBackdrop(bg, in: ctx, sizePt: ptSize)

        drawLabel("Exact 1:1 Scale Comparison (2x Retina)", in: ctx, font: titleFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: ptSize.width * 0.5, y: 26, centered: true)

        // Vertical alignment guides matching today's 128 pt width centred at x = 470
        let centerX: CGFloat = 470
        let todayW: CGFloat = 128

        ctx.saveGState()
        ctx.setStrokeColor(RecordingBarPalette.rgba(0.55, 0.65, 0.85, 0.25))
        ctx.setLineWidth(0.75)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        ctx.move(to: CGPoint(x: centerX - todayW * 0.5, y: 52))
        ctx.addLine(to: CGPoint(x: centerX - todayW * 0.5, y: 292))
        ctx.move(to: CGPoint(x: centerX + todayW * 0.5, y: 52))
        ctx.addLine(to: CGPoint(x: centerX + todayW * 0.5, y: 292))
        ctx.strokePath()
        ctx.restoreGState()

        // Row 1: Today's Bar (`WaveformOverlayController`, 128 × 28 pt, speaking)
        let y1: CGFloat = 86
        drawLabel("Today (WaveformOverlayController)", in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.92, 0.94, 0.98, 0.92), x: 30, y: y1 - 6, centered: false)
        drawLabel("128 × 28 pt (256 × 56 px @ 2x)", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.68, 0.72, 0.80, 0.78), x: 30, y: y1 + 10, centered: false)
        drawLegacyTodayBar(in: ctx, center: CGPoint(x: centerX, y: y1), level: 0.62)

        // Row 2: Gemini Neon at Rest (Listening, 124 × 28 pt — 4 pt narrower!)
        let y2: CGFloat = 150
        let restModel = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark))
        restModel.transition(to: .appearing, mode: .dictation())
        for _ in 0..<110 { restModel.step(dt: 1.0 / 60.0) }
        drawLabel("Gemini Neon · At Rest (Listening)", in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: 30, y: y2 - 6, centered: false)
        drawLabel("124 × 28 pt (248 × 56 px) · 4 pt smaller", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.42, 0.88, 0.64, 0.88), x: 30, y: y2 + 10, centered: false)
        drawModelCentered(restModel, in: ctx, center: CGPoint(x: centerX, y: y2))

        // Row 3: Gemini Neon Speaking (Acoustic Filament, ~126 × 28 pt)
        let y3: CGFloat = 214
        let speakModel = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark))
        speakModel.transition(to: .listening, mode: .dictation())
        for i in 0..<68 {
            if i % 2 == 0 { speakModel.pushAudioLevel(SyntheticSpeech.level(at: 0.8 + Double(i) / 60.0, syllables: SyntheticSpeech.heroSpeechSyllables)) }
            speakModel.step(dt: 1.0 / 60.0)
        }
        drawLabel("Gemini Neon · Speaking", in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: 30, y: y3 - 6, centered: false)
        drawLabel("\(Int(round(speakModel.widthSpring.value))) × 28 pt · breathes up to 129 pt on bursts", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(1.00, 0.78, 0.42, 0.88), x: 30, y: y3 + 10, centered: false)
        drawModelCentered(speakModel, in: ctx, center: CGPoint(x: centerX, y: y3))

        // Row 4: Gemini Neon Modest Hover Expansion (Elapsed Timer, 148 × 28 pt)
        let y4: CGFloat = 276
        let hoverModel = RecordingBarModel(appearance: RecordingBarAppearance(colorScheme: .dark))
        hoverModel.transition(to: .listening, mode: .dictation())
        for i in 0..<520 {
            if i % 2 == 0 { hoverModel.pushAudioLevel(SyntheticSpeech.level(at: Double(i) / 60.0, syllables: SyntheticSpeech.heroSpeechSyllables)) }
            if i == 480 { hoverModel.interaction.isBarHovered = true }
            hoverModel.step(dt: 1.0 / 60.0)
        }
        drawLabel("Gemini Neon · Hover / Status Bloom", in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.96, 0.97, 0.99, 0.95), x: 30, y: y4 - 6, centered: false)
        drawLabel("\(Int(round(hoverModel.widthSpring.value))) × 28 pt · settles back to 124 pt", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.68, 0.76, 0.95, 0.85), x: 30, y: y4 + 10, centered: false)
        drawModelCentered(hoverModel, in: ctx, center: CGPoint(x: centerX, y: y4))

        // Dashed vertical reference footnote
        drawLabel("Dashed guides = today's 128 pt width", in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.58, 0.66, 0.84, 0.72), x: centerX, y: 305, centered: true)

        try savePNG(from: ctx, to: url)
    }

    /// Pixel-faithful reproduction of today's `WaveformOverlayController` (`128 × 28 pt`) from app sources.
    private func drawLegacyTodayBar(in ctx: CGContext, center: CGPoint, level: CGFloat) {
        let w: CGFloat = 128
        let h: CGFloat = 28
        let rect = CGRect(x: center.x - w * 0.5, y: center.y - h * 0.5, width: w, height: h)
        let pillPath = CGPath(roundedRect: rect, cornerWidth: h * 0.5, cornerHeight: h * 0.5, transform: nil)

        // Drop shadow matching PillContainerView
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 5), blur: 11, color: RecordingBarPalette.rgba(0, 0, 0, 0.30))
        ctx.addPath(pillPath)
        ctx.setFillColor(RecordingBarPalette.rgba(0.10, 0.11, 0.13, 0.97))
        ctx.fillPath()
        ctx.restoreGState()

        // Body gradient matching OverlayPalette.pillBodyTop -> pillBodyBottom
        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.clip()
        if let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                RecordingBarPalette.rgba(0.16, 0.17, 0.20, 0.97),
                RecordingBarPalette.rgba(0.07, 0.07, 0.09, 0.97)
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }

        // 15 symmetric equalizer bars masked over diagonal signalRamp
        let btnSize: CGFloat = 19
        let controls: CGFloat = 5 + btnSize + 10
        let visRect = CGRect(x: rect.minX + controls, y: rect.minY + 4, width: w - controls * 2, height: h - 8)
        let barCount = 15
        let pitch = visRect.width / CGFloat(barCount)
        let barW = max(1, pitch * 0.52)
        let centre = CGFloat(barCount - 1) * 0.5
        let barsPath = CGMutablePath()
        for i in 0..<barCount {
            let dist = abs(CGFloat(i) - centre) / centre
            let flutter = 1.0 + 0.12 * sin(Double(i) * 1.9 + 0.8) * Double(level)
            let val = min(1, max(0, level * (1.35 - 0.85 * dist) * CGFloat(flutter)))
            let bh = barW + (visRect.height - barW) * val
            let bx = visRect.minX + pitch * CGFloat(i) + (pitch - barW) * 0.5
            barsPath.addRoundedRect(in: CGRect(x: bx, y: visRect.midY - bh * 0.5, width: barW, height: bh), cornerWidth: barW * 0.5, cornerHeight: barW * 0.5)
        }
        ctx.saveGState()
        ctx.addPath(barsPath)
        ctx.clip()
        if let ramp = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                RecordingBarPalette.rgba(1.00, 0.82, 0.35, 1),
                RecordingBarPalette.rgba(1.00, 0.58, 0.31, 1),
                RecordingBarPalette.rgba(0.99, 0.40, 0.42, 1)
            ] as CFArray,
            locations: [0, 0.5, 1]
        ) {
            ctx.drawLinearGradient(ramp, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
        }
        ctx.restoreGState()

        // Cancel & Finish 19×19 circle buttons
        let cancelR = CGRect(x: rect.minX + 5, y: rect.midY - btnSize * 0.5, width: btnSize, height: btnSize)
        ctx.setFillColor(RecordingBarPalette.rgba(1, 1, 1, 0.12))
        ctx.fillEllipse(in: cancelR)
        ctx.setStrokeColor(RecordingBarPalette.rgba(1, 1, 1, 1))
        ctx.setLineWidth(1.7)
        ctx.setLineCap(.round)
        let cIn = max(6, btnSize * 0.33)
        ctx.move(to: CGPoint(x: cancelR.minX + cIn, y: cancelR.minY + cIn))
        ctx.addLine(to: CGPoint(x: cancelR.maxX - cIn, y: cancelR.maxY - cIn))
        ctx.move(to: CGPoint(x: cancelR.maxX - cIn, y: cancelR.minY + cIn))
        ctx.addLine(to: CGPoint(x: cancelR.minX + cIn, y: cancelR.maxY - cIn))
        ctx.strokePath()

        let finishR = CGRect(x: rect.maxX - 5 - btnSize, y: rect.midY - btnSize * 0.5, width: btnSize, height: btnSize)
        ctx.setFillColor(RecordingBarPalette.rgba(0.42, 0.60, 0.98, 0.78))
        ctx.fillEllipse(in: finishR)
        let sq = max(6, btnSize * 0.32)
        ctx.setFillColor(RecordingBarPalette.rgba(1, 1, 1, 1))
        ctx.addPath(CGPath(roundedRect: CGRect(x: finishR.midX - sq * 0.5, y: finishR.midY - sq * 0.5, width: sq, height: sq), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.fillPath()

        ctx.restoreGState()

        // 0.5pt white@14% hairline
        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(RecordingBarPalette.rgba(1, 1, 1, 0.14))
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawModelCentered(_ model: RecordingBarModel, in ctx: CGContext, center: CGPoint) {
        let hostW = RecordingBarMetrics.hostWidth
        let hostH = RecordingBarMetrics.hostHeight
        ctx.saveGState()
        ctx.translateBy(x: center.x - hostW * 0.5, y: center.y - hostH * 0.5)
        renderer.draw(in: ctx, bounds: CGRect(x: 0, y: 0, width: hostW, height: hostH), model: model)
        ctx.restoreGState()
    }

    // MARK: - (e) GIF Encoder (< 8 MB)

    private func encodeHeroGIF(from mp4URL: URL, to gifURL: URL) throws {
        // Fast 2-pass palettegen -> paletteuse GIF (avoids ffmpeg single-pass split RAM stall).
        let paletteURL = outputDir.appendingPathComponent(".hero-palette.png")
        defer { try? FileManager.default.removeItem(at: paletteURL) }

        let pass1 = Process()
        pass1.executableURL = URL(fileURLWithPath: ffmpegPath)
        pass1.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-i", mp4URL.path,
            "-vf", "fps=24,scale=720:-1:flags=lanczos,palettegen=max_colors=160:stats_mode=diff",
            "-frames:v", "1", "-update", "1",
            paletteURL.path
        ]
        pass1.standardInput = FileHandle.nullDevice
        pass1.standardOutput = FileHandle.nullDevice
        pass1.standardError = FileHandle.nullDevice
        try pass1.run()
        pass1.waitUntilExit()
        if pass1.terminationStatus != 0 {
            throw NSError(domain: "OffscreenStudio", code: Int(pass1.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "ffmpeg palettegen failed"])
        }

        let pass2 = Process()
        pass2.executableURL = URL(fileURLWithPath: ffmpegPath)
        pass2.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-i", mp4URL.path,
            "-i", paletteURL.path,
            "-lavfi", "[0:v]fps=24,scale=720:-1:flags=lanczos[v];[v][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle",
            "-loop", "0",
            gifURL.path
        ]
        pass2.standardInput = FileHandle.nullDevice
        pass2.standardOutput = FileHandle.nullDevice
        pass2.standardError = FileHandle.nullDevice
        try pass2.run()
        pass2.waitUntilExit()
        if pass2.terminationStatus != 0 {
            throw NSError(domain: "OffscreenStudio", code: Int(pass2.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "ffmpeg paletteuse failed"])
        }
    }

    // MARK: - Synthetic Backdrops & Offscreen Vibrancy Blur

    private enum BackdropKind {
        case neutralStudio
        case brightWhite
        case deepDark
        case busyEditorial
    }

    private func makeBackdropImage(kind: BackdropKind, sizePt: CGSize, scale: CGFloat) -> CGImage {
        let w = Int(sizePt.width * scale)
        let h = Int(sizePt.height * scale)
        let ctx = makeBitmapContext(width: w, height: h, scale: scale)
        let rect = CGRect(origin: .zero, size: sizePt)

        switch kind {
        case .neutralStudio:
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.rgba(0.145, 0.158, 0.192, 1),
                    RecordingBarPalette.rgba(0.095, 0.104, 0.132, 1)
                ] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: sizePt.width, y: sizePt.height), options: [])
            }
            // Subtle ambient studio aura
            if let aura = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.rgba(0.28, 0.34, 0.52, 0.22),
                    RecordingBarPalette.rgba(0.10, 0.12, 0.18, 0.0)
                ] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawRadialGradient(aura, startCenter: CGPoint(x: sizePt.width * 0.5, y: 36), startRadius: 0, endCenter: CGPoint(x: sizePt.width * 0.5, y: 36), endRadius: sizePt.width * 0.65, options: [.drawsBeforeStartLocation])
            }

        case .brightWhite:
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.rgba(0.99, 0.99, 1.00, 1),
                    RecordingBarPalette.rgba(0.93, 0.945, 0.97, 1)
                ] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: sizePt.height), options: [])
            }
            // Simulated sunlit document text lines behind the pill to stress-test legibility
            ctx.setFillColor(RecordingBarPalette.rgba(0.84, 0.86, 0.90, 0.65))
            for row in 0..<8 {
                let y = 24 + CGFloat(row) * 22
                let lineW = sizePt.width * (row % 3 == 0 ? 0.55 : 0.72)
                ctx.addPath(CGPath(roundedRect: CGRect(x: 24, y: y, width: lineW, height: 6), cornerWidth: 3, cornerHeight: 3, transform: nil))
            }
            ctx.fillPath()

        case .deepDark:
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.rgba(0.04, 0.045, 0.06, 1),
                    RecordingBarPalette.rgba(0.075, 0.082, 0.11, 1)
                ] as CFArray,
                locations: [0, 1]
            ) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: sizePt.width, y: sizePt.height), options: [])
            }
            // Faint dark editor code lines
            ctx.setFillColor(RecordingBarPalette.rgba(0.22, 0.25, 0.34, 0.42))
            for row in 0..<8 {
                let y = 24 + CGFloat(row) * 22
                ctx.addPath(CGPath(roundedRect: CGRect(x: 22 + CGFloat((row % 2) * 14), y: y, width: sizePt.width * 0.58, height: 5), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            }
            ctx.fillPath()

        case .busyEditorial:
            // High-contrast vibrant sunset/ocean diagonal wallpaper + sharp geometric cards (worst-case wallpaper!)
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.rgba(0.95, 0.46, 0.28, 1),
                    RecordingBarPalette.rgba(0.62, 0.24, 0.68, 1),
                    RecordingBarPalette.rgba(0.14, 0.52, 0.84, 1),
                    RecordingBarPalette.rgba(0.96, 0.82, 0.32, 1)
                ] as CFArray,
                locations: [0.0, 0.35, 0.70, 1.0]
            ) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: sizePt.width, y: sizePt.height), options: [])
            }
            // High-contrast overlapping stripes & bright white highlights directly behind the pill
            for i in 0..<7 {
                let x = CGFloat(i) * (sizePt.width / 6.0) - 20
                ctx.setFillColor(i % 2 == 0 ? RecordingBarPalette.rgba(1, 1, 1, 0.26) : RecordingBarPalette.rgba(0, 0, 0, 0.22))
                ctx.fill(CGRect(x: x, y: 0, width: 22, height: sizePt.height))
            }
            ctx.setFillColor(RecordingBarPalette.rgba(1.0, 0.96, 0.82, 0.34))
            ctx.fillEllipse(in: CGRect(x: sizePt.width * 0.28, y: sizePt.height * 0.18, width: 96, height: 96))
            ctx.setFillColor(RecordingBarPalette.rgba(0.08, 0.88, 0.76, 0.32))
            ctx.fillEllipse(in: CGRect(x: sizePt.width * 0.48, y: sizePt.height * 0.34, width: 108, height: 108))
        }

        _ = rect
        return ctx.makeImage()!
    }

    private func blurImage(_ image: CGImage, radius: CGFloat) -> CGImage {
        let ci = CIImage(cgImage: image)
        let clamped = ci.clampedToExtent()
        let blurred = clamped.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
        let cropped = blurred.cropped(to: ci.extent)
        return ciContext.createCGImage(cropped, from: ci.extent) ?? image
    }

    // MARK: - Studio Chrome Helpers

    private func drawBackdrop(_ image: CGImage, in ctx: CGContext, sizePt: CGSize) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: sizePt.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: sizePt))
        ctx.restoreGState()
    }

    private func drawMenuBarStrip(in ctx: CGContext, width: CGFloat, isDark: Bool) {
        ctx.saveGState()
        ctx.setFillColor(isDark ? RecordingBarPalette.rgba(0.06, 0.07, 0.09, 0.72) : RecordingBarPalette.rgba(0.98, 0.98, 1.0, 0.78))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 26))
        ctx.setFillColor(isDark ? RecordingBarPalette.rgba(1, 1, 1, 0.09) : RecordingBarPalette.rgba(0, 0, 0, 0.08))
        ctx.fill(CGRect(x: 0, y: 25.5, width: width, height: 0.5))

        let txtColor = isDark ? RecordingBarPalette.rgba(0.92, 0.94, 0.98, 0.80) : RecordingBarPalette.rgba(0.12, 0.14, 0.18, 0.80)
        drawLabel("WonderWhisper   File   Edit   View", in: ctx, font: monoFont, color: txtColor, x: 16, y: 13, centered: false)
        drawLabel("Mon 9:41 AM", in: ctx, font: monoFont, color: txtColor, x: width - 86, y: 13, centered: false)
        ctx.restoreGState()
    }

    private func drawInsetCard(in ctx: CGContext, rect: CGRect, title: String) {
        let path = CGPath(roundedRect: rect, cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(RecordingBarPalette.rgba(0.08, 0.09, 0.12, 0.62))
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(RecordingBarPalette.rgba(1, 1, 1, 0.10))
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        drawLabel(title, in: ctx, font: monoFont, color: RecordingBarPalette.rgba(0.74, 0.78, 0.86, 0.68), x: rect.minX + 14, y: rect.minY + 16, centered: false)
        ctx.restoreGState()
    }

    private func drawBottomCaption(in ctx: CGContext, sizePt: CGSize, caption: String, progress: CGFloat) {
        let y = sizePt.height - 22
        drawLabel(caption, in: ctx, font: captionFont, color: RecordingBarPalette.rgba(0.92, 0.94, 0.98, 0.88), x: 24, y: y, centered: false)

        // Subtle progress bar on bottom-right
        let barW: CGFloat = 120
        let barH: CGFloat = 3
        let barRect = CGRect(x: sizePt.width - 24 - barW, y: y - barH * 0.5, width: barW, height: barH)
        ctx.setFillColor(RecordingBarPalette.rgba(1, 1, 1, 0.14))
        ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.fillPath()

        let fillW = max(3, barW * max(0, min(1, progress)))
        ctx.setFillColor(RecordingBarPalette.rgba(1.0, 0.76, 0.38, 0.85))
        ctx.addPath(CGPath(roundedRect: CGRect(x: barRect.minX, y: barRect.minY, width: fillW, height: barH), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.fillPath()
    }

    private func drawLabel(_ text: String, in ctx: CGContext, font: CTFont, color: CGColor, x: CGFloat, y: CGFloat, centered: Bool) {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let drawX = centered ? (x - width * 0.5) : x
        let baselineY = y + (ascent - descent) * 0.5 - 0.5
        ctx.textPosition = CGPoint(x: drawX, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func makeBitmapContext(width: Int, height: Int, scale: CGFloat) -> CGContext {
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        // Flip to Y-down point coordinates matching AppKit / RecordingBarRenderer.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        return ctx
    }

    private func savePNG(from ctx: CGContext, to url: URL) throws {
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "OffscreenStudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "OffscreenStudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG"])
        }
    }
}

/// Streams raw BGRA frames from an offscreen `CGContext` directly into `ffmpeg` stdin with zero temp files on disk.
private final class FFmpegPipe {
    private let process: Process
    private let stdinPipe: Pipe
    private let byteCount: Int

    init(outputURL: URL, width: Int, height: Int, fps: Int, ffmpegPath: String, crf: Int) throws {
        self.byteCount = width * height * 4
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-y",
            "-f", "rawvideo",
            "-pixel_format", "bgra",
            "-video_size", "\(width)x\(height)",
            "-framerate", "\(fps)",
            "-i", "pipe:0",
            "-c:v", "libx264",
            "-preset", "medium",
            "-crf", "\(crf)",
            "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
            outputURL.path
        ]
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        self.process = proc
        self.stdinPipe = pipe
    }

    func writeFrame(from ctx: CGContext) throws {
        guard let dataPtr = ctx.data else { return }
        let data = Data(bytesNoCopy: dataPtr, count: byteCount, deallocator: .none)
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func finish() throws {
        try stdinPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw NSError(domain: "FFmpegPipe", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "ffmpeg exited with status \(process.terminationStatus)"])
        }
    }
}
