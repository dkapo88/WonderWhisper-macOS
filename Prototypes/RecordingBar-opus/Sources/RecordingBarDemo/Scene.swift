import AppKit
import CoreImage
import CoreText
import RecordingBar

enum Backdrop: String, CaseIterable {
  case neutral, bright, dark, busy
}

/// A fake desktop (wallpaper + menu bar), generated, no external images.
struct Desktop {
  let size: CGSize          // points
  let scale: Double
  let appearance: BarAppearance
  let wallpaper: CGImage
  let blurred: CGImage
  static let menuBar = 24.0

  init(_ kind: Backdrop, size: CGSize, scale: Double, appearance: BarAppearance) {
    self.size = size
    self.scale = scale
    self.appearance = appearance
    wallpaper = Self.makeWallpaper(kind, size: size, scale: scale)
    blurred = Self.blur(wallpaper, radius: 26 * scale)
  }

  /// Bar anchor: top-centre of the capsule, 6 pt under the menu bar (as in the app).
  var anchor: CGPoint { CGPoint(x: size.width / 2, y: Self.menuBar + 6) }

  func draw(in ctx: CGContext) {
    Canvas.image(wallpaper, in: CGRect(origin: .zero, size: size), ctx: ctx)
    // Menu bar: frosted strip with placeholder items.
    let bar = CGRect(x: 0, y: 0, width: size.width, height: Self.menuBar)
    ctx.saveGState()
    ctx.clip(to: bar)
    Canvas.image(blurred, in: CGRect(origin: .zero, size: size), ctx: ctx)
    let dark = appearance == .dark
    ctx.setFillColor(dark ? CGColor(gray: 0.08, alpha: 0.5) : CGColor(gray: 1, alpha: 0.55))
    ctx.fill(bar)
    ctx.restoreGState()
    let ink = dark ? CGColor(gray: 1, alpha: 0.72) : CGColor(gray: 0, alpha: 0.6)
    ctx.setFillColor(ink)
    var x = 14.0
    for w in [12.0, 34, 26, 30, 24, 40] {
      ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: 9, width: w, height: 6), cornerWidth: 3,
                         cornerHeight: 3, transform: nil))
      x += w + 14
    }
    ctx.fillPath()
    Canvas.text("Tue 9:41", size: 12, weight: .medium, color: ink,
                at: CGPoint(x: size.width - 66, y: 16.5), ctx: ctx)
  }

  static func blur(_ image: CGImage, radius: Double) -> CGImage {
    let input = CIImage(cgImage: image).clampedToExtent()
    let blurred = input
      .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
      .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.6])
      .cropped(to: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let context = CIContext(options: [.useSoftwareRenderer: false])
    return context.createCGImage(blurred, from: blurred.extent)!
  }

  static func makeWallpaper(_ kind: Backdrop, size: CGSize, scale: Double) -> CGImage {
    Canvas.render(size: size, scale: scale) { ctx in
      let full = CGRect(origin: .zero, size: size)
      switch kind {
      case .neutral:
        Canvas.linear(ctx, full, [(0.33, 0.35, 0.40), (0.20, 0.21, 0.25)], vertical: true)
        Canvas.radial(ctx, CGPoint(x: size.width * 0.3, y: size.height * 0.2), size.width * 0.6,
                      (0.45, 0.47, 0.53, 0.35))
      case .bright:
        Canvas.linear(ctx, full, [(0.99, 0.98, 0.95), (0.90, 0.95, 1.0)], vertical: true)
        Canvas.radial(ctx, CGPoint(x: size.width * 0.52, y: 10), size.width * 0.35,
                      (1, 1, 1, 1))
      case .dark:
        Canvas.linear(ctx, full, [(0.02, 0.025, 0.05), (0.0, 0.0, 0.01)], vertical: true)
        var rng = Rng(seed: 3)
        for _ in 0..<90 {
          let p = CGPoint(x: rng.unit() * size.width, y: rng.unit() * size.height)
          let r = 0.3 + rng.unit() * 0.7
          ctx.setFillColor(CGColor(gray: 1, alpha: 0.15 + rng.unit() * 0.4))
          ctx.fillEllipse(in: CGRect(x: p.x, y: p.y, width: r, height: r))
        }
      case .busy:
        busy(ctx, size)
      }
    }
  }

  /// Deliberately hostile: saturated shapes, hard edges and text-like stripes right behind
  /// where the bar sits.
  private static func busy(_ ctx: CGContext, _ size: CGSize) {
    var rng = Rng(seed: 11)
    Canvas.linear(ctx, CGRect(origin: .zero, size: size),
                  [(0.98, 0.55, 0.20), (0.25, 0.10, 0.55)], vertical: false)
    let hues: [(Double, Double, Double)] = [
      (0.10, 0.75, 0.95), (1.0, 0.85, 0.10), (0.95, 0.20, 0.45), (0.15, 0.85, 0.45),
      (1, 1, 1), (0.05, 0.05, 0.08), (0.55, 0.30, 0.95)
    ]
    for i in 0..<70 {
      let c = hues[i % hues.count]
      ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 0.55 + rng.unit() * 0.45))
      let w = 20 + rng.unit() * 180, h = 10 + rng.unit() * 120
      let r = CGRect(x: rng.unit() * size.width - 40, y: rng.unit() * size.height - 20,
                     width: w, height: h)
      if i % 3 == 0 {
        ctx.fillEllipse(in: r)
      } else {
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.fillPath()
      }
    }
    // A "document" with text lines right under the bar's position.
    let doc = CGRect(x: size.width / 2 - 150, y: 18, width: 300, height: 140)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.92))
    ctx.addPath(CGPath(roundedRect: doc, cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.fillPath()
    ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.85))
    for row in 0..<11 {
      var x = doc.minX + 14
      while x < doc.maxX - 30 {
        let w = 8 + rng.unit() * 34
        ctx.fill(CGRect(x: x, y: doc.minY + 12 + Double(row) * 11.5, width: min(w, doc.maxX - 14 - x),
                        height: 5))
        x += w + 5
      }
    }
    for _ in 0..<14 {
      ctx.setStrokeColor(CGColor(srgbRed: rng.unit(), green: rng.unit(), blue: rng.unit(), alpha: 1))
      ctx.setLineWidth(2 + rng.unit() * 5)
      ctx.move(to: CGPoint(x: rng.unit() * size.width, y: rng.unit() * size.height))
      ctx.addLine(to: CGPoint(x: rng.unit() * size.width, y: rng.unit() * size.height))
      ctx.strokePath()
    }
  }
}

/// Small y-down Core Graphics helpers.
enum Canvas {
  static func context(pixels: (Int, Int)) -> CGContext {
    CGContext(data: nil, width: pixels.0, height: pixels.1, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  }

  /// A context whose user space is y-down points at `scale` pixels per point.
  static func flipped(_ ctx: CGContext, heightPx: Int, scale: Double) {
    ctx.translateBy(x: 0, y: CGFloat(heightPx))
    ctx.scaleBy(x: scale, y: -scale)
  }

  static func render(size: CGSize, scale: Double, _ body: (CGContext) -> Void) -> CGImage {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    let ctx = context(pixels: (w, h))
    flipped(ctx, heightPx: h, scale: scale)
    body(ctx)
    return ctx.makeImage()!
  }

  static func image(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: rect.minX, y: rect.maxY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
    ctx.restoreGState()
  }

  static func linear(_ ctx: CGContext, _ rect: CGRect, _ colors: [(Double, Double, Double)],
                     vertical: Bool) {
    let cg = colors.map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) }
    let g = CGGradient(colorsSpace: nil, colors: cg as CFArray, locations: nil)!
    ctx.saveGState()
    ctx.clip(to: rect)
    ctx.drawLinearGradient(g, start: rect.origin,
                           end: vertical ? CGPoint(x: rect.minX, y: rect.maxY)
                                         : CGPoint(x: rect.maxX, y: rect.maxY), options: [])
    ctx.restoreGState()
  }

  static func radial(_ ctx: CGContext, _ c: CGPoint, _ r: Double,
                     _ color: (Double, Double, Double, Double)) {
    let inner = CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: color.3)
    let outer = CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 0)
    let g = CGGradient(colorsSpace: nil, colors: [inner, outer] as CFArray, locations: nil)!
    ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
  }

  @discardableResult
  static func text(_ s: String, size: Double, weight: NSFont.Weight = .regular, color: CGColor,
                   at p: CGPoint, ctx: CGContext, align: Double = 0, mono: Bool = false) -> Double {
    let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                    : NSFont.systemFont(ofSize: size, weight: weight)
    let attr = NSAttributedString(string: s, attributes: [
      .font: font, .foregroundColor: NSColor(cgColor: color) ?? .white
    ])
    let line = CTLineCreateWithAttributedString(attr)
    let w = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.saveGState()
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = CGPoint(x: p.x - w * align, y: p.y)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
    return w
  }
}
