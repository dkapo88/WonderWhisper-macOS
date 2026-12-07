import AppKit
import RecordingBar

enum Stills {
  /// Named moments of the hero script (and the pause-only script).
  static let moments: [(name: String, script: Script, t: Double)] = [
    ("1-appear", .hero, 0.62),
    ("2-listening-silence", .hero, 1.4),
    ("3-speaking", .hero, 2.55),
    ("4-loud", .hero, 5.62),
    ("5-whisper", .hero, 7.75),
    ("6-speaking-with-timer", .hero, 11.3),
    ("7-processing", .hero, 13.3),
    ("8-done", .hero, 14.6),
    ("9-dismiss", .hero, 15.3),
    ("10-no-input-hint", .hero, 19.2),
    ("11-cancel-snap", .hero, 21.1),
    ("12-error", .hero, 26.0),
    ("13-paused-future", .paused, 3.6),
  ]

  static func frame(_ script: Script, at t: Double, reduceMotion: Bool = false) -> BarFrame {
    let model = RecordingBarModel(reduceMotion: reduceMotion)
    var player = ScriptPlayer(script: script, model: model)
    player.advance(to: t)
    return model.frame()
  }

  static func renderAll(dir: String) {
    let cell = CGSize(width: 260, height: 50)
    let zoom = 3.0
    for appearance in [BarAppearance.dark, .light] {
      let desk = Desktop(appearance == .dark ? .neutral : .bright,
                         size: CGSize(width: 960, height: 540), scale: 1,
                         appearance: appearance)
      let rows = moments.count
      let labelW = 190.0
      let sheet = CGSize(width: labelW + cell.width * zoom, height: Double(rows) * cell.height * zoom)
      let img = Canvas.render(size: sheet, scale: 1) { ctx in
        ctx.setFillColor(appearance == .dark ? CGColor(gray: 0.1, alpha: 1)
                                             : CGColor(gray: 0.93, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: sheet))
        for (i, m) in moments.enumerated() {
          let f = frame(m.script, at: m.t)
          let y = Double(i) * cell.height * zoom
          ctx.saveGState()
          let r = CGRect(x: labelW, y: y, width: cell.width * zoom, height: cell.height * zoom)
          ctx.clip(to: r.insetBy(dx: 0, dy: 2))
          ctx.translateBy(x: r.midX, y: r.minY + 14 * zoom)
          ctx.scaleBy(x: zoom, y: zoom)
          ctx.translateBy(x: -desk.anchor.x, y: -desk.anchor.y)
          desk.draw(in: ctx)
          let renderer = BarRenderer(
            appearance: appearance,
            backing: .emulated(blurred: desk.blurred, origin: .zero, size: desk.size),
            scale: zoom)
          renderer.draw(f, anchor: desk.anchor, in: ctx)
          ctx.restoreGState()
          let ink = appearance == .dark ? CGColor(gray: 1, alpha: 0.85) : CGColor(gray: 0, alpha: 0.8)
          Canvas.text(m.name, size: 15, weight: .medium, color: ink,
                      at: CGPoint(x: 16, y: y + cell.height * zoom / 2 + 5), ctx: ctx)
        }
      }
      Render.savePNG(img, "\(dir)/states-\(appearance)-sheet.png")

      // Individual stills: true size at 2× pixels plus a 6× close-up.
      for m in moments {
        let f = frame(m.script, at: m.t)
        for (zoomName, z) in [("2x", 2.0), ("6x", 6.0)] {
          let size = CGSize(width: 280, height: 64)
          let img = Canvas.render(size: size, scale: z) { ctx in
            ctx.translateBy(x: size.width / 2, y: 12)
            ctx.translateBy(x: -desk.anchor.x, y: -desk.anchor.y)
            desk.draw(in: ctx)
            let deskHi = desk
            BarRenderer(appearance: appearance,
                        backing: .emulated(blurred: deskHi.blurred, origin: .zero, size: desk.size),
                        scale: z).draw(f, anchor: desk.anchor, in: ctx)
          }
          Render.savePNG(img, "\(dir)/state-\(m.name)-\(appearance)-\(zoomName).png")
        }
      }
    }
  }

  /// Reduce Motion stills of the states whose look changes most.
  static func reduceMotion(dir: String) {
    let desk = Desktop(.neutral, size: CGSize(width: 960, height: 540), scale: 1, appearance: .dark)
    for m in moments where ["3-speaking", "7-processing", "8-done", "12-error"].contains(m.name) {
      let f = frame(m.script, at: m.t, reduceMotion: true)
      let size = CGSize(width: 280, height: 64)
      let img = Canvas.render(size: size, scale: 6) { ctx in
        ctx.translateBy(x: size.width / 2, y: 12)
        ctx.translateBy(x: -desk.anchor.x, y: -desk.anchor.y)
        desk.draw(in: ctx)
        BarRenderer(appearance: .dark,
                    backing: .emulated(blurred: desk.blurred, origin: .zero, size: desk.size),
                    scale: 6).draw(f, anchor: desk.anchor, in: ctx)
      }
      Render.savePNG(img, "\(dir)/reduce-motion-\(m.name)-6x.png")
    }
  }

  /// Today's bar and the new one, same scale, plus their transient extremes.
  static func sizeComparison(path: String) {
    let size = CGSize(width: 720, height: 420)
    let desk = Desktop(.neutral, size: CGSize(width: 960, height: 540), scale: 1, appearance: .dark)
    let speaking = frame(.hero, at: 2.55)
    let hint = frame(.hero, at: 19.2)
    let done = frame(.hero, at: 14.6)
    let img = Canvas.render(size: size, scale: 2) { ctx in
      Canvas.image(desk.wallpaper, in: CGRect(x: 0, y: 0, width: 960, height: 540), ctx: ctx)
      let white = CGColor(gray: 1, alpha: 0.9)
      let dim = CGColor(gray: 1, alpha: 0.55)
      Canvas.text("Same scale (3 px per pt). Both 128 × 28 pt at rest.", size: 13,
                  weight: .semibold, color: white, at: CGPoint(x: 24, y: 30), ctx: ctx)

      func place(_ x: Double, _ y: Double, zoom: Double, _ draw: (CGContext) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: zoom, y: zoom)
        draw(ctx)
        ctx.restoreGState()
      }
      func bar(_ f: BarFrame, x: Double, y: Double, zoom: Double) {
        place(x, y, zoom: zoom) { ctx in
          ctx.translateBy(x: -desk.anchor.x, y: -desk.anchor.y)
          BarRenderer(appearance: .dark,
                      backing: .emulated(blurred: desk.blurred, origin: .zero, size: desk.size),
                      scale: 2 * zoom).draw(f, anchor: desk.anchor, in: ctx)
        }
      }
      let z = 1.5
      Canvas.text("Today", size: 12, weight: .medium, color: dim, at: CGPoint(x: 180, y: 70),
                  ctx: ctx, align: 0.5)
      place(180, 80, zoom: z) { ctx in
        LegacyBar.draw(topCenter: .zero, level: 0.6, scale: 2 * z, in: ctx)
      }
      Canvas.text("New, speaking", size: 12, weight: .medium, color: dim,
                  at: CGPoint(x: 540, y: 70), ctx: ctx, align: 0.5)
      bar(speaking, x: 540, y: 80, zoom: z)
      for x in [180.0, 540.0] {
        // 128 pt dimension line.
        let half = 64 * z
        ctx.setStrokeColor(dim)
        ctx.setLineWidth(0.75)
        ctx.move(to: CGPoint(x: x - half, y: 136)); ctx.addLine(to: CGPoint(x: x + half, y: 136))
        ctx.move(to: CGPoint(x: x - half, y: 131)); ctx.addLine(to: CGPoint(x: x - half, y: 141))
        ctx.move(to: CGPoint(x: x + half, y: 131)); ctx.addLine(to: CGPoint(x: x + half, y: 141))
        ctx.strokePath()
        Canvas.text("128 × 28 pt", size: 10.5, color: dim, at: CGPoint(x: x, y: 154), ctx: ctx,
                    align: 0.5)
      }
      Canvas.text("Transient sizes of the new bar (then it settles back to 128 × 28)", size: 12,
                  weight: .medium, color: white, at: CGPoint(x: 24, y: 206), ctx: ctx)
      bar(done, x: 110, y: 226, zoom: z)
      Canvas.text("done · 44 × 28, ~1 s", size: 10.5, color: dim, at: CGPoint(x: 110, y: 290),
                  ctx: ctx, align: 0.5)
      bar(hint, x: 440, y: 226, zoom: z)
      Canvas.text("no-input hint · \(Int(hint.width.rounded())) × 28, up to 4 s", size: 10.5,
                  color: dim, at: CGPoint(x: 440, y: 290), ctx: ctx, align: 0.5)
      Canvas.text("At true size (2× pixels):", size: 11, color: dim, at: CGPoint(x: 24, y: 340),
                  ctx: ctx)
      place(300, 326, zoom: 1) { ctx in LegacyBar.draw(topCenter: .zero, level: 0.6, scale: 2, in: ctx) }
      bar(speaking, x: 460, y: 326, zoom: 1)
      Canvas.text("Window: today 220 × 120 pt, new 320 × 84 pt (both transparent, click-through"
                  + " except the buttons)", size: 10, color: dim, at: CGPoint(x: 24, y: 396),
                  ctx: ctx)
    }
    Render.savePNG(img, path)
  }
}
