import AppKit
import RecordingBar

/// Offscreen video and still rendering. Nothing is ever put on screen.
enum Render {
  static let ffmpeg = NSString(string: "~/.local/bin/ffmpeg").expandingTildeInPath

  // MARK: Video plumbing

  final class Encoder {
    let process = Process()
    let pipe = Pipe()
    let width: Int, height: Int

    init(path: String, width: Int, height: Int, fps: Int = 60) {
      self.width = width
      self.height = height
      process.executableURL = URL(fileURLWithPath: ffmpeg)
      process.arguments = [
        "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgba",
        "-s", "\(width)x\(height)", "-r", "\(fps)", "-i", "-",
        "-c:v", "libx264", "-preset", "medium", "-crf", "17", "-pix_fmt", "yuv420p",
        "-movflags", "+faststart", path
      ]
      process.standardInput = pipe
      try! process.run()
    }

    func write(_ ctx: CGContext) {
      precondition(ctx.bytesPerRow == width * 4, "unexpected row padding")
      let data = Data(bytes: ctx.data!, count: ctx.bytesPerRow * height)
      pipe.fileHandleForWriting.write(data)
    }

    func finish() {
      pipe.fileHandleForWriting.closeFile()
      process.waitUntilExit()
    }
  }

  static func savePNG(_ image: CGImage, _ path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
  }

  // MARK: Hero

  struct HeroLayout {
    static let size = CGSize(width: 960, height: 540)
    static let scale = 2.0
    static let inset = CGRect(x: 40, y: 104, width: 880, height: 236)
    static let zoom = 3.5
  }

  static func hero(script: Script, reduceMotion: Bool, appearance: BarAppearance,
                   backdrop: Backdrop, out: String, label: String, meterHz: Double = 30) {
    let L = HeroLayout.self
    let desktop = Desktop(backdrop, size: L.size, scale: L.scale, appearance: appearance)
    let model = RecordingBarModel(reduceMotion: reduceMotion)
    var player = ScriptPlayer(script: script, model: model, meterHz: meterHz)
    let w = Int(L.size.width * L.scale), h = Int(L.size.height * L.scale)
    let enc = Encoder(path: out, width: w, height: h)
    let ctx = Canvas.context(pixels: (w, h))
    let frames = Int(script.duration * 60)
    for i in 0..<frames {
      let t = Double(i) / 60
      player.advance(to: t)
      ctx.saveGState()
      Canvas.flipped(ctx, heightPx: h, scale: L.scale)
      drawHero(model.frame(), t: t, script: script, desktop: desktop, label: label, ctx: ctx)
      ctx.restoreGState()
      enc.write(ctx)
    }
    enc.finish()
  }

  static func drawHero(_ f: BarFrame, t: Double, script: Script, desktop: Desktop, label: String,
                       ctx: CGContext) {
    let L = HeroLayout.self
    desktop.draw(in: ctx)
    let renderer = BarRenderer(
      appearance: desktop.appearance,
      backing: .emulated(blurred: desktop.blurred, origin: .zero, size: desktop.size),
      scale: L.scale
    )
    renderer.draw(f, anchor: desktop.anchor, in: ctx)
    let dim = CGColor(gray: 1, alpha: 0.55)
    Canvas.text("actual size", size: 10, color: dim,
                at: CGPoint(x: desktop.anchor.x, y: 82), ctx: ctx, align: 0.5)

    // Zoomed inset: the same scene, re-rendered as vectors at 3.5×.
    let r = L.inset
    ctx.saveGState()
    let frame = CGPath(roundedRect: r, cornerWidth: 18, cornerHeight: 18, transform: nil)
    ctx.addPath(frame)
    ctx.clip()
    ctx.translateBy(x: r.midX, y: r.minY + 58)
    ctx.scaleBy(x: L.zoom, y: L.zoom)
    ctx.translateBy(x: -desktop.anchor.x, y: -desktop.anchor.y)
    desktop.draw(in: ctx)
    var zoomed = renderer
    zoomed.scale = L.scale * L.zoom
    zoomed.draw(f, anchor: desktop.anchor, in: ctx)
    ctx.restoreGState()
    ctx.addPath(frame)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
    ctx.setLineWidth(1)
    ctx.strokePath()
    Canvas.text("3.5× zoom", size: 10, weight: .medium, color: dim,
                at: CGPoint(x: r.minX + 14, y: r.maxY - 12), ctx: ctx)
    Canvas.text(label, size: 10, weight: .medium, color: dim,
                at: CGPoint(x: r.maxX - 14, y: r.maxY - 12), ctx: ctx, align: 1)

    Canvas.text(script.caption(at: t), size: 20, weight: .semibold,
                color: CGColor(gray: 1, alpha: 0.92), at: CGPoint(x: 480, y: 384), ctx: ctx,
                align: 0.5)
    drawTrace(script: script, t: t, rect: CGRect(x: 180, y: 420, width: 600, height: 70), ctx: ctx)
  }

  /// The synthetic mic level over the last 4 s, so the bar's response can be read against it.
  static func drawTrace(script: Script, t: Double, rect: CGRect, ctx: CGContext) {
    ctx.saveGState()
    ctx.setFillColor(CGColor(gray: 0, alpha: 0.18))
    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: -10, dy: -8), cornerWidth: 10,
                       cornerHeight: 10, transform: nil))
    ctx.fillPath()
    let path = CGMutablePath()
    let n = 240
    for i in 0...n {
      let u = Double(i) / Double(n)
      let tt = t - 4 + 4 * u
      let v = tt < 0 ? 0 : Double(script.voice.meter(tt, window: 1 / 30.0))
      let p = CGPoint(x: rect.minX + u * rect.width, y: rect.maxY - v * rect.height)
      if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.6))
    ctx.setLineWidth(1.2)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()
    Canvas.text("synthetic mic level, last 4 s", size: 9.5,
                color: CGColor(gray: 1, alpha: 0.45),
                at: CGPoint(x: rect.minX, y: rect.maxY + 16), ctx: ctx)
  }

  // MARK: Appearance × wallpaper montage

  static func montage(out: String, stillsDir: String) {
    let tile = CGSize(width: 320, height: 180)
    let scale = 2.0
    let combos: [(BarAppearance, Backdrop)] = [
      (.dark, .bright), (.dark, .dark), (.dark, .busy),
      (.light, .bright), (.light, .dark), (.light, .busy),
    ]
    let desktops = combos.map { Desktop($0.1, size: tile, scale: scale, appearance: $0.0) }
    let script = Script.short
    let model = RecordingBarModel()
    var player = ScriptPlayer(script: script, model: model)
    let w = Int(tile.width * scale) * 3, h = Int(tile.height * scale) * 2
    let enc = Encoder(path: out, width: w, height: h)
    let ctx = Canvas.context(pixels: (w, h))
    let frames = Int(script.duration * 60)
    for i in 0..<frames {
      let t = Double(i) / 60
      player.advance(to: t)
      let f = model.frame()
      ctx.saveGState()
      Canvas.flipped(ctx, heightPx: h, scale: scale)
      for (k, desktop) in desktops.enumerated() {
        ctx.saveGState()
        ctx.translateBy(x: Double(k % 3) * tile.width, y: Double(k / 3) * tile.height)
        ctx.clip(to: CGRect(origin: .zero, size: tile))
        drawTile(f, desktop: desktop, label: "\(combos[k].0) bar · \(combos[k].1) wallpaper",
                 ctx: ctx)
        ctx.restoreGState()
      }
      ctx.restoreGState()
      enc.write(ctx)
      if i == Int(2.4 * 60) || i == Int(3.75 * 60) || i == Int(6.8 * 60) {
        savePNG(ctx.makeImage()!, "\(stillsDir)/montage-\(String(format: "%.1f", t))s.png")
      }
    }
    enc.finish()
  }

  static func drawTile(_ f: BarFrame, desktop: Desktop, label: String, ctx: CGContext) {
    desktop.draw(in: ctx)
    let renderer = BarRenderer(
      appearance: desktop.appearance,
      backing: .emulated(blurred: desktop.blurred, origin: .zero, size: desktop.size),
      scale: desktop.scale
    )
    renderer.draw(f, anchor: desktop.anchor, in: ctx)
    // 2× inset below, so the detail is judgeable at tile size.
    let r = CGRect(x: 14, y: 74, width: 292, height: 80)
    ctx.saveGState()
    let frame = CGPath(roundedRect: r, cornerWidth: 10, cornerHeight: 10, transform: nil)
    ctx.addPath(frame)
    ctx.clip()
    ctx.translateBy(x: r.midX, y: r.minY + 12)
    ctx.scaleBy(x: 2, y: 2)
    ctx.translateBy(x: -desktop.anchor.x, y: -desktop.anchor.y)
    desktop.draw(in: ctx)
    var zoomed = renderer
    zoomed.scale = desktop.scale * 2
    zoomed.draw(f, anchor: desktop.anchor, in: ctx)
    ctx.restoreGState()
    ctx.addPath(frame)
    ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.6))
    ctx.setLineWidth(0.5)
    ctx.strokePath()
    let tag = CGRect(x: 8, y: 160, width: Double(label.count) * 5.3 + 12, height: 15)
    ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
    ctx.addPath(CGPath(roundedRect: tag, cornerWidth: 7.5, cornerHeight: 7.5, transform: nil))
    ctx.fillPath()
    Canvas.text(label, size: 9, weight: .medium, color: CGColor(gray: 1, alpha: 0.9),
                at: CGPoint(x: 14, y: 171), ctx: ctx)
  }
}
