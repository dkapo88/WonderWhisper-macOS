import AppKit
import CoreText

/// Draws one `BarFrame` with Core Graphics. The live layer and the offscreen video renderer
/// both call this, so what the videos show is exactly what ships.
///
/// The context must be y-down (origin top-left) in points; `scale` is the backing scale, needed
/// only because CG shadow offsets and blurs are specified in device pixels.
public struct BarRenderer {
  public enum Backing {
    /// Live: an NSVisualEffectView sits underneath; the renderer only tints.
    case externalMaterial
    /// Offscreen: emulate the material from a pre-blurred image of what is behind the bar.
    /// `origin` is where the image's top-left sits in the context.
    case emulated(blurred: CGImage, origin: CGPoint, size: CGSize)
    /// Reduce Transparency: an opaque body.
    case solid
  }

  public var appearance: BarAppearance
  public var backing: Backing
  public var scale: Double

  public init(appearance: BarAppearance, backing: Backing, scale: Double) {
    self.appearance = appearance
    self.backing = backing
    self.scale = scale
  }

  /// The capsule rect for a frame whose top-centre anchor is `anchor`.
  public static func capsule(_ f: BarFrame, anchor: CGPoint) -> CGRect {
    let w = f.width, h = f.height
    return CGRect(x: anchor.x + f.shakeX - w / 2, y: anchor.y + f.yOffset, width: w, height: h)
  }

  // MARK: Entry

  /// Whole bar in one pass, faded by `presence` (offscreen renderer).
  public func draw(_ f: BarFrame, anchor: CGPoint, in ctx: CGContext) {
    guard f.presence > 0.002 else { return }
    ctx.saveGState()
    ctx.setAlpha(f.presence)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    drawChrome(f, anchor: anchor, in: ctx)
    drawContent(f, anchor: anchor, in: ctx)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
  }

  /// Shadow, body and hairlines. Live, this layer only redraws when the geometry changes.
  public func drawChrome(_ f: BarFrame, anchor: CGPoint, in ctx: CGContext,
                         includeShadow: Bool = true) {
    let rect = Self.capsule(f, anchor: anchor)
    let radius = rect.height / 2
    let capsule = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius,
                         transform: nil)
    drawChrome(rect: rect, capsule: capsule, palette: BarPalette.of(appearance), in: ctx,
               includeShadow: includeShadow)
  }

  /// The two shadows as (colour, blur in points, y offset in points), for a CA shadow layer.
  public var shadows: [(color: CGColor, blur: Double, offsetY: Double)] {
    let p = BarPalette.of(appearance)
    return [(p.shadow.cg, 14, 4), (p.contact.cg, 1.5, 0.5)]
  }

  /// The string, controls and text, clipped to the capsule. Redrawn every animated frame.
  public func drawContent(_ f: BarFrame, anchor: CGPoint, in ctx: CGContext,
                          includeString: Bool = true) {
    let rect = Self.capsule(f, anchor: anchor)
    let radius = rect.height / 2
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius,
                       transform: nil))
    ctx.clip()
    drawContent(f, rect: rect, palette: BarPalette.of(appearance), in: ctx,
                includeString: includeString)
    ctx.restoreGState()
  }

  /// The string's area: the only part that changes while someone is talking.
  public static func stringRect(_ f: BarFrame, anchor: CGPoint) -> CGRect {
    let rect = capsule(f, anchor: anchor)
    return CGRect(x: rect.minX + RecordingBarModel.Metrics.pad + f.cancelSlot, y: rect.minY,
                  width: f.stringRegion, height: rect.height)
  }

  /// Everything except the string, for deciding whether a frame needs more than the string.
  public static func staticKey(_ f: BarFrame) -> [Double] {
    [f.width, f.height, f.yOffset, f.shakeX, f.cancelSlot, f.stopSlot, f.timerSlot, f.textSlot,
     f.stringRegion, f.cancelAlpha, f.stopAlpha, f.timerAlpha, f.textAlpha, f.hoverCancel,
     f.hoverStop, f.pressCancel, f.pressStop, Double(f.timerText.hashValue),
     Double(f.message.hashValue)]
  }

  /// Centres and hit rects of the two controls, for the live view's buttons.
  public static func controls(_ f: BarFrame, anchor: CGPoint)
    -> (cancel: CGRect?, stop: CGRect?) {
    typealias M = RecordingBarModel.Metrics
    let rect = capsule(f, anchor: anchor)
    let size = M.button + 4
    var cancel: CGRect?
    var stop: CGRect?
    if f.cancelAlpha > 0.5 && f.cancelSlot > M.slot * 0.6 {
      let cx = rect.minX + M.pad + max(0, f.cancelSlot - 5) / 2
      cancel = CGRect(x: cx - size / 2, y: rect.midY - size / 2, width: size, height: size)
    }
    if f.stopAlpha > 0.5 && f.stopSlot > M.slot * 0.6 {
      let x = rect.minX + M.pad + f.cancelSlot + f.stringRegion + f.textSlot + f.timerSlot
      let cx = x + 5 + max(0, f.stopSlot - 5) / 2
      stop = CGRect(x: cx - size / 2, y: rect.midY - size / 2, width: size, height: size)
    }
    return (cancel, stop)
  }

  // MARK: Chrome

  private func drawChrome(rect: CGRect, capsule: CGPath, palette p: BarPalette, in ctx: CGContext,
                          includeShadow: Bool) {
    // Two shadows: a soft lift and a tight contact line that separates the bar from bright
    // wallpaper. Drawn by filling the capsule, then clearing the inside.
    if includeShadow { drawShadows(capsule: capsule, palette: p, in: ctx) }
    drawBody(rect: rect, capsule: capsule, palette: p, in: ctx)
  }

  private func drawShadows(capsule: CGPath, palette p: BarPalette, in ctx: CGContext) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4 * scale), blur: 14 * scale,
                  color: p.shadow.cg)
    ctx.addPath(capsule)
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -0.5 * scale), blur: 1.5 * scale,
                  color: p.contact.cg)
    ctx.addPath(capsule)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(capsule)
    ctx.setBlendMode(.clear)
    ctx.fillPath()
    ctx.restoreGState()
  }

  private func drawBody(rect: CGRect, capsule: CGPath, palette p: BarPalette, in ctx: CGContext) {

    ctx.saveGState()
    ctx.addPath(capsule)
    ctx.clip()
    switch backing {
    case .externalMaterial:
      // The system material already darkens/lightens; add only enough tint for contrast.
      ctx.setFillColor(p.tint.alpha(0.55).cg)
      ctx.fill(rect)
    case .emulated(let image, let origin, let size):
      // Image is y-up; flip locally to place it in the y-down context.
      ctx.saveGState()
      ctx.translateBy(x: origin.x, y: origin.y + size.height)
      ctx.scaleBy(x: 1, y: -1)
      ctx.draw(image, in: CGRect(origin: .zero, size: size))
      ctx.restoreGState()
      ctx.setFillColor(p.tint.cg)
      ctx.fill(rect)
    case .solid:
      ctx.setFillColor(p.solid.cg)
      ctx.fill(rect)
    }
    // Sheen: light catching the top edge of the glass.
    let sheen = CGGradient(colorsSpace: nil, colors: [p.sheen.cg, p.sheen.alpha(0).cg] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: rect.minY),
                           end: CGPoint(x: 0, y: rect.midY), options: [])
    ctx.restoreGState()

    // Hairlines: dark outside for separation, light inside for the glass edge.
    ctx.saveGState()
    ctx.setLineWidth(1)
    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: -0.5, dy: -0.5),
                       cornerWidth: rect.height / 2 + 0.5, cornerHeight: rect.height / 2 + 0.5,
                       transform: nil))
    ctx.setStrokeColor(p.outerStroke.cg)
    ctx.strokePath()
    ctx.setLineWidth(0.5)
    let inner = rect.insetBy(dx: 0.25, dy: 0.25)
    ctx.addPath(CGPath(roundedRect: inner, cornerWidth: inner.height / 2,
                       cornerHeight: inner.height / 2, transform: nil))
    ctx.setStrokeColor(p.innerStroke.cg)
    ctx.strokePath()
    ctx.restoreGState()
  }

  // MARK: Content

  private func drawContent(_ f: BarFrame, rect: CGRect, palette p: BarPalette, in ctx: CGContext,
                           includeString: Bool = true) {
    typealias M = RecordingBarModel.Metrics
    let cy = rect.midY
    let dirty = ctx.boundingBoxOfClipPath
    func visible(_ x0: Double, _ w: Double) -> Bool {
      dirty.intersects(CGRect(x: x0 - 2, y: rect.minY, width: w + 4, height: rect.height))
    }
    var x = rect.minX + M.pad
    // Cancel.
    if f.cancelAlpha > 0.01 && f.cancelSlot > 1 && visible(x, f.cancelSlot) {
      let k = min(1, f.cancelSlot / M.slot)
      let c = CGPoint(x: x + max(0, f.cancelSlot - 5) / 2, y: cy)
      drawCancel(at: c, scale: k * (1 - 0.1 * f.pressCancel), hover: f.hoverCancel,
                 alpha: f.cancelAlpha, palette: p, in: ctx)
    }
    x += f.cancelSlot
    let stringRect = CGRect(x: x, y: rect.minY, width: f.stringRegion, height: rect.height)
    x += f.stringRegion
    if f.textAlpha > 0.01 && f.textSlot > 4 && visible(x, f.textSlot) {
      // Laid out at its final width and revealed by the growing slot (no ellipsis flicker).
      ctx.saveGState()
      ctx.clip(to: CGRect(x: x, y: rect.minY, width: f.textSlot, height: rect.height))
      drawText(f.message, font: BarStyle.messageFont, x: x + 4, maxWidth: f.messageWidth,
               cy: cy, color: p.glyph.alpha(f.textAlpha * 1.45), in: ctx)
      ctx.restoreGState()
    }
    x += f.textSlot
    if f.timerAlpha > 0.01 && f.timerSlot > 4 && visible(x, f.timerSlot) {
      let tw = BarStyle.measure(f.timerText, font: BarStyle.timerFont)
      drawText(f.timerText, font: BarStyle.timerFont, x: x + f.timerSlot - tw - 1,
               maxWidth: f.timerSlot, cy: cy, color: p.secondary.alpha(f.timerAlpha), in: ctx)
    }
    x += f.timerSlot
    if f.stopAlpha > 0.01 && f.stopSlot > 1 && visible(x, f.stopSlot + 5) {
      let k = min(1, f.stopSlot / M.slot)
      let c = CGPoint(x: x + 5 + max(0, f.stopSlot - 5) / 2, y: cy)
      drawStop(at: c, scale: k * (1 - 0.1 * f.pressStop), hover: f.hoverStop,
               alpha: f.stopAlpha, tint: stringColor(f, p), palette: p, in: ctx)
    }
    if includeString { drawString(f, in: stringRect, palette: p, ctx: ctx) }
  }

  // MARK: The string

  /// Colour temperature follows sustained loudness: pale for a whisper, amber for speech,
  /// coral for a shout. State tints take over for processing, done and error.
  private func stringColor(_ f: BarFrame, _ p: BarPalette) -> RGBA {
    let loud = min(1, f.loudness * 1.25)
    var speech = loud < 0.5 ? p.whisper.mix(p.warm, loud / 0.5) : p.warm.mix(p.hot, (loud - 0.5) / 0.5)
    let live = min(1, f.energy * 3.2)
    speech = p.rest.mix(speech, live)
    var c = speech.mix(p.processing, f.tintProcessing)
    c = c.mix(p.done, f.tintDone)
    c = c.mix(p.error, f.tintError)
    return c
  }

  /// One stroke of the string (round caps and joins). The string is a short list of these:
  /// fading ghosts, two halo strokes for the glow, the line itself.
  public struct StringStroke {
    public var path: CGPath
    public var width: Double
    public var color: CGColor
    public var dotted: Bool = false
  }

  /// The string for this frame, as strokes in the same y-down space as the rest of the bar.
  /// Live, these go to CAShapeLayers (GPU); offscreen, CG strokes them.
  public func stringStrokes(_ f: BarFrame, anchor: CGPoint) -> [StringStroke] {
    stringStrokes(f, in: Self.stringRect(f, anchor: anchor), palette: BarPalette.of(appearance))
  }

  private func drawString(_ f: BarFrame, in region: CGRect, palette p: BarPalette, ctx: CGContext) {
    let strokes = stringStrokes(f, in: region, palette: p)
    guard !strokes.isEmpty else { return }
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for s in strokes {
      ctx.addPath(s.path)
      ctx.setLineWidth(s.width)
      ctx.setStrokeColor(s.color)
      ctx.setLineDash(phase: 0, lengths: s.dotted ? [0.01, 4] : [])
      ctx.strokePath()
    }
    ctx.restoreGState()
  }

  private func stringStrokes(_ f: BarFrame, in region: CGRect, palette p: BarPalette)
    -> [StringStroke] {
    var out: [StringStroke] = []
    guard f.stringDraw > 0.01, region.width > 2 else { return out }
    let inset = 3.0
    let fullLen = max(0, region.width - inset * 2)
    let len = fullLen * min(1, f.stringDraw)
    guard len > 0.5 else { return out }
    let x0 = region.midX - len / 2
    let cy = region.midY
    let amp = region.height / 2 - 4.5
    var color = stringColor(f, p)

    // Brightness: dim at rest with a slow breath, full when the voice drives it.
    let breath = 0.5 + 0.5 * sin(f.time * 2 * .pi / 3.4)
    var alpha = 1.0
    if f.state == .listening || f.state == .paused {
      alpha *= 1 + 0.22 * f.breath * (breath - 0.5)
    }
    if f.paused > 0.01 { color = color.mix(p.rest, f.paused) }
    if f.reduceMotion && f.processing > 0.01 {
      alpha *= 1 - f.processing * 0.35 * (0.5 + 0.5 * sin(f.time * 2.6))
    }
    let width = 1.5 + 0.9 * min(1, f.energy * 1.6) + 0.55 * f.check

    let motion = !f.reduceMotion
    let check = motion ? f.check : 0
    let sag = motion ? f.sag : 0

    func point(_ u: Double, disp: Double) -> CGPoint {
      var px = x0 + u * len
      var py = cy + (motion ? disp * amp : 0)
      py += sag * 5.5 * sin(.pi * u)
      if motion && f.processing > 0.001 {
        py += f.processing * packet(u, f.time)
      }
      if check > 0.001 {
        let cp = checkPoint(u, cx: region.midX, cy: cy, w: min(17, fullLen))
        px += (cp.x - px) * check
        py += (cp.y - py) * check
      }
      return CGPoint(x: px, y: py)
    }

    func path(_ disp: [Double], from u0: Double, to u1: Double, curl: Double, curlEnd: Double)
      -> CGPath {
      let n = disp.count
      let path = CGMutablePath()
      var started = false
      for i in 0..<n {
        let u = Double(i) / Double(n - 1)
        guard u >= u0 - 1e-9 && u <= u1 + 1e-9 else { continue }
        var pt = point(u, disp: disp[i])
        if curl != 0 {
          let d = abs(u - curlEnd) / max(0.001, u1 - u0)
          pt.y -= curl * pow(max(0, 1 - d), 2.2)
        }
        if started { path.addLine(to: pt) } else { path.move(to: pt); started = true }
      }
      return path
    }

    // Pieces: one string, or two recoiling halves after a cancel snap.
    var pieces: [(CGPath, [Double])] = []
    func build(_ disp: [Double]) -> [CGPath] {
      if f.snapCut > 0.001 && motion {
        let c = min(1, f.snapCut)
        let half = 0.5 * (1 - c)
        let curl = 7 * sin(.pi * min(1, c * 1.3))
        return [path(disp, from: 0, to: half, curl: curl, curlEnd: half),
                path(disp, from: 1 - half, to: 1, curl: curl, curlEnd: 1 - half)]
      }
      return [path(disp, from: 0, to: 1, curl: 0, curlEnd: 0)]
    }
    for piece in build(f.displacement) { pieces.append((piece, f.displacement)) }
    let pieceAlpha = motion ? 1 - min(1, f.snapCut) * 0.85 : 1 - min(1, f.snapCut)

    // Persistence of vision: earlier poses as fading ghosts behind the live string.
    if motion && f.snapCut < 0.01 && f.check < 0.02 {
      for (i, ghost) in f.ghosts.dropFirst().enumerated() {
        guard ghost.contains(where: { abs($0) > 0.002 }) else { continue }
        let ga = [0.22, 0.11, 0.05][min(2, i)]
        for g in build(ghost) {
          out.append(StringStroke(path: g, width: width * 0.8, color: color.alpha(ga * alpha).cg))
        }
      }
    }

    // Reduce Motion: the state shapes cross-fade instead of morphing.
    let rmCheck = f.reduceMotion ? f.check : 0
    let rmSag = f.reduceMotion ? f.sag : 0
    let lineAlpha = alpha * pieceAlpha * (1 - rmCheck) * (1 - rmSag)

    let glow = p.glowStrength * pow(min(1, f.energy * 1.7), 1.3)
      + p.glowStrength * 0.45 * (f.tintDone + f.tintError + f.processing * 0.6)
    for (piece, _) in pieces {
      stroke(piece, width: width, color: color.alpha(lineAlpha), glow: glow, into: &out)
    }
    if rmCheck > 0.01 || rmSag > 0.01 {
      let shape = CGMutablePath()
      if rmCheck > 0.01 {
        for i in 0...20 {
          let cp = checkPoint(Double(i) / 20, cx: region.midX, cy: cy, w: min(17, fullLen))
          if i == 0 { shape.move(to: cp) } else { shape.addLine(to: cp) }
        }
      } else {
        for i in 0...20 {
          let u = Double(i) / 20
          let pt = CGPoint(x: x0 + u * len, y: cy + 5.5 * sin(.pi * u))
          if i == 0 { shape.move(to: pt) } else { shape.addLine(to: pt) }
        }
      }
      stroke(shape, width: width, color: color.alpha(alpha * max(rmCheck, rmSag)), glow: glow,
             into: &out)
    }
    // Paused: the string becomes a dotted line, a universal "on hold".
    if f.paused > 0.01 {
      out.append(StringStroke(path: pieces[0].0, width: width + 0.6,
                              color: p.rest.alpha(f.paused).cg, dotted: true))
    }
    return out
  }

  private func stroke(_ path: CGPath, width: Double, color: RGBA, glow: Double,
                      into out: inout [StringStroke]) {
    guard color.a > 0.005 else { return }
    // Glow as two soft halo strokes: reads like a blur at this size, and stays cheap.
    if glow > 0.02 {
      let g = min(1, glow)
      for (extra, a) in [(6.0, 0.10), (2.6, 0.22)] {
        out.append(StringStroke(path: path, width: width + extra, color: color.alpha(a * g).cg))
      }
    }
    out.append(StringStroke(path: path, width: width, color: color.cg))
  }

  /// Processing: a wave packet runs down the string again and again, like the words being
  /// carried off to be transcribed.
  private func packet(_ u: Double, _ t: Double) -> Double {
    let period = 1.15
    let c = (t / period).truncatingRemainder(dividingBy: 1) * 1.5 - 0.25
    let d = (u - c) / 0.17
    let envelope = exp(-d * d)
    return 2.6 * envelope * sin(2 * .pi * (u * 3 - t * 1.6))
  }

  /// The tick the string ties itself into. `u` runs along the stroke.
  private func checkPoint(_ u: Double, cx: Double, cy: Double, w: Double) -> CGPoint {
    let h = w * 0.66
    let a = CGPoint(x: cx - w * 0.48, y: cy + h * 0.02)
    let b = CGPoint(x: cx - w * 0.14, y: cy + h * 0.40)
    let c = CGPoint(x: cx + w * 0.50, y: cy - h * 0.50)
    let split = 0.34
    if u < split {
      let t = u / split
      return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
    let t = (u - split) / (1 - split)
    return CGPoint(x: b.x + (c.x - b.x) * t, y: b.y + (c.y - b.y) * t)
  }

  // MARK: Controls

  private func drawCancel(at c: CGPoint, scale k: Double, hover: Double, alpha: Double,
                          palette p: BarPalette, in ctx: CGContext) {
    ctx.saveGState()
    let r = RecordingBarModel.Metrics.button / 2 * k
    if hover > 0.01 {
      ctx.setFillColor(p.hoverDisc.alpha(hover * alpha).cg)
      ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    }
    let arm = 3.4 * k
    ctx.setLineCap(.round)
    ctx.setLineWidth(1.5)
    ctx.setStrokeColor(p.glyph.mix(p.glyph.alpha(1.55), hover).alpha(alpha).cg)
    ctx.move(to: CGPoint(x: c.x - arm, y: c.y - arm))
    ctx.addLine(to: CGPoint(x: c.x + arm, y: c.y + arm))
    ctx.move(to: CGPoint(x: c.x + arm, y: c.y - arm))
    ctx.addLine(to: CGPoint(x: c.x - arm, y: c.y + arm))
    ctx.strokePath()
    ctx.restoreGState()
  }

  private func drawStop(at c: CGPoint, scale k: Double, hover: Double, alpha: Double, tint: RGBA,
                        palette p: BarPalette, in ctx: CGContext) {
    ctx.saveGState()
    let r = RecordingBarModel.Metrics.button / 2 * k
    ctx.setFillColor(p.stopDisc.alpha((1 + hover * 0.8) * alpha).cg)
    ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    let s = 6.5 * k
    let square = CGRect(x: c.x - s / 2, y: c.y - s / 2, width: s, height: s)
    ctx.addPath(CGPath(roundedRect: square, cornerWidth: 1.6 * k, cornerHeight: 1.6 * k,
                       transform: nil))
    ctx.setFillColor(p.stopSquare.alpha(alpha).cg)
    ctx.fillPath()
    ctx.restoreGState()
  }

  private func drawText(_ text: String, font: NSFont, x: Double, maxWidth: Double, cy: Double,
                        color: RGBA, in ctx: CGContext) {
    let attr = NSAttributedString(string: text, attributes: [
      .font: font, .foregroundColor: NSColor(cgColor: color.cg) ?? .white
    ])
    var line = CTLineCreateWithAttributedString(attr)
    if CTLineGetTypographicBounds(line, nil, nil, nil) > maxWidth {
      let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
        .font: font, .foregroundColor: NSColor(cgColor: color.cg) ?? .white
      ]))
      line = CTLineCreateTruncatedLine(line, maxWidth, .end, token) ?? line
    }
    ctx.saveGState()
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    let baseline = cy + (font.capHeight) / 2
    ctx.textPosition = CGPoint(x: x, y: baseline)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
  }
}
