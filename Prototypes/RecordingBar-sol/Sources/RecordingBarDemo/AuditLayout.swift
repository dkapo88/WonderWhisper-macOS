import AppKit
import CoreText
import QuartzCore
import SolRecordingBar

/// The render uses the production-sized layer tree. A pigment underlay stands in
/// for the behind-window material, which WindowServer only produces on screen.
@MainActor
final class AuditLayout {
  enum Format: String, CaseIterable {
    case hero, wallpapers, reduced
  }

  static let size = CGSize(width: 720, height: 450)
  static let scale = 2
  private let format: Format
  private let darkBar: RecordingBarLayers
  private let lightBar: RecordingBarLayers
  private let backdrop: CGImage
  private let dark: Bool

  init(format: Format) throws {
    self.format = format
    dark = format != .reduced
    let barScale: CGFloat = format == .wallpapers ? 2 : 8
    darkBar = RecordingBarLayers(scale: barScale, dark: true, opaque: format == .reduced)
    lightBar = RecordingBarLayers(scale: barScale, dark: false, opaque: format == .reduced)

    let base = try Bitmap(size: Self.size, scale: Self.scale)
    if format == .wallpapers {
      Self.wallpapers(in: base.context)
    } else {
      Self.stage(in: base.context, dark: dark)
    }
    backdrop = try base.image()
  }

  func draw(_ model: RecordingBarModel, at time: Double, in c: CGContext) {
    c.draw(backdrop, in: CGRect(origin: .zero, size: Self.size))
    darkBar.update(model)
    lightBar.update(model)
    if format == .wallpapers {
      for row in 0..<3 {
        let y = 326.0 - Double(row) * 103
        Self.drawBar(darkBar, model: model, center: CGPoint(x: 518, y: y),
                     zoom: 1, dark: true, in: c)
        Self.drawBar(lightBar, model: model, center: CGPoint(x: 202, y: y),
                     zoom: 1, dark: false, in: c)
      }
    } else {
      let bar = dark ? darkBar : lightBar
      Self.drawBar(bar, model: model, center: CGPoint(x: 360, y: 406), zoom: 1,
                   dark: dark, in: c)
      Self.drawBar(bar, model: model, center: CGPoint(x: 360, y: 198), zoom: 4,
                   dark: dark, in: c)
    }

    let chapter = DemoScript.chapters.last(where: { $0.time <= time }) ?? DemoScript.chapters[0]
    let foreground: UInt32 = format == .wallpapers ? 0x252321 : dark ? 0xFFFAF2 : 0x302821
    let secondary: UInt32 = format == .wallpapers ? 0x625B54 : dark ? 0xC8C1B9 : 0x65584D
    let compact = format == .wallpapers
    c.type(chapter.title, x: 49, y: compact ? 49 : 79, size: compact ? 14 : 22,
           color: foreground, weight: .semibold)
    let captionX: CGFloat = compact ? 160 : 50
    c.type(chapter.caption, x: captionX, y: compact ? 49 : 58, size: 11.5, color: secondary)
    let timecode = String(format: "%05.2f / %.0fs", time, DemoScript.duration)
    c.type(timecode, x: 670, y: compact ? 49 : 59, size: 10, color: secondary,
           align: .right, mono: true)
    let trackY: CGFloat = compact ? 33 : 30
    let length = CGFloat(620 * time / DemoScript.duration)
    c.fill(CGRect(x: 50, y: trackY, width: 620, height: 1), color: secondary, alpha: 0.29)
    c.fill(CGRect(x: 50, y: trackY, width: length, height: 1.5),
           color: dark && !compact ? 0xE9AC77 : 0xA65332)
  }

  private static func stage(in c: CGContext, dark: Bool) {
    let paper = CGRect(origin: .zero, size: size)
    c.gradient(paper, top: dark ? 0x343234 : 0xF4F1EB, bottom: dark ? 0x242325 : 0xE4E0D8)
    c.fill(CGRect(x: 0, y: 426, width: 720, height: 24), color: dark ? 0x1E1D1F : 0xEFECE6)
    let main: UInt32 = dark ? 0xF6EDE2 : 0x302821
    let soft: UInt32 = dark ? 0xC8C1B9 : 0x665A50
    c.type("WonderWhisper", x: 24, y: 435, size: 10.5, color: main, weight: .semibold)
    c.type("Actual size · 124 × 28 pt", x: 360, y: 371, size: 10.5, color: soft,
           align: .center, mono: true)
    c.type("Sol", x: 47, y: 325, size: 35, color: main, serif: true)
    c.type("Recording bar", x: 110, y: 327, size: 12, color: soft)
    if !dark {
      c.type("Reduce Motion + Reduce Transparency", x: 670, y: 326, size: 10.5,
             color: soft, align: .right)
    }

    let inset = CGRect(x: 49, y: 112, width: 622, height: 192)
    c.saveGState()
    c.addPath(CGPath(roundedRect: inset, cornerWidth: 12, cornerHeight: 12, transform: nil))
    c.clip()
    c.gradient(inset, top: dark ? 0x3F3B3A : 0xE7E0D5, bottom: dark ? 0x323031 : 0xDFD8CD)
    c.restoreGState()
    c.rounded(inset, radius: 12, stroke: dark ? 0x57504D : 0xCEC5BA)
    c.type("4× detail", x: 65, y: 283, size: 10.5, color: soft, mono: true)
  }

  private static func wallpapers(in c: CGContext) {
    c.gradient(CGRect(origin: .zero, size: size), top: 0xF3F0EB, bottom: 0xE7E1D7)
    c.type("Sol on desktop backgrounds", x: 49, y: 413, size: 25,
           color: 0x302821, serif: true)
    c.type("Light appearance", x: 49, y: 382, size: 12, color: 0x554A3D, weight: .semibold)
    c.type("Dark appearance", x: 365, y: 382, size: 12, color: 0x554A3D, weight: .semibold)

    for row in 0..<3 {
      for column in 0..<2 {
        let rect = CGRect(x: 49 + column * 316, y: 281 - row * 103, width: 306, height: 90)
        c.saveGState()
        c.addPath(CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
        c.clip()
        switch row {
        case 0:
          c.gradient(rect, top: 0xFAFAF8, bottom: 0xFFFFFF)
          c.type("Bright", x: rect.minX + 10, y: rect.minY + 9, size: 10.5, color: 0x52483D)
        case 1:
          c.gradient(rect, top: 0x14171C, bottom: 0x080A0C)
          c.type("Dark", x: rect.minX + 10, y: rect.minY + 9, size: 10.5, color: 0xE0DAD4)
        default:
          wallpaper(rect, in: c)
          c.type("Busy", x: rect.minX + 10, y: rect.minY + 9, size: 10.5,
                 color: 0xFFFAF1, weight: .semibold)
        }
        c.restoreGState()
        c.rounded(rect, radius: 8, stroke: 0x30271E, alpha: 0.24)
      }
    }
  }

  private static func wallpaper(_ rect: CGRect, in c: CGContext) {
    c.gradient(rect, top: 0x3E797C, bottom: 0x24293C)
    c.saveGState()
    c.translateBy(x: rect.minX, y: rect.minY)
    for (index, color) in [
      UInt32(0xB4D3C1), 0xFBD6A6, 0xD97A59, 0x9F586C, 0x304D60, 0x1E3544
    ].enumerated() {
      let y = CGFloat(index * 16)
      let path = CGMutablePath()
      path.move(to: CGPoint(x: -10, y: 108 - y))
      path.addCurve(to: CGPoint(x: 316, y: 63 - y),
                    control1: CGPoint(x: 88, y: 22 - y), control2: CGPoint(x: 182, y: 167 - y))
      path.addLines(between: [CGPoint(x: 316, y: -20), CGPoint(x: -10, y: -20)])
      path.closeSubpath()
      c.setFillColor(sRGB(color))
      c.addPath(path)
      c.fillPath()
    }
    c.setStrokeColor(sRGB(0xFFF5DD, 0.30))
    c.setLineWidth(0.5)
    for index in 0..<40 {
      let x = CGFloat(index * 8)
      c.move(to: CGPoint(x: x - 32, y: 0))
      c.addLine(to: CGPoint(x: x + 22, y: 94))
    }
    c.strokePath()
    c.restoreGState()
  }

  static func drawBar(
    _ artwork: RecordingBarLayers, model: RecordingBarModel,
    center: CGPoint, zoom: CGFloat, dark: Bool, in c: CGContext
  ) {
    guard model.opacity > 0.001 else { return }
    let geometry = RecordingBarLayers.geometry(model)
    let bounds = RecordingBarLayers.bounds
    c.saveGState()
    c.translateBy(x: center.x, y: center.y + zoom * geometry.lift)
    c.scaleBy(x: zoom * geometry.x, y: zoom * geometry.y)
    c.translateBy(x: -bounds.midX, y: -bounds.midY)
    c.clip(to: bounds.insetBy(dx: -16, dy: -16))
    c.setAlpha(model.opacity)
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.setShadow(offset: CGSize(width: 0, height: -2 * zoom), blur: 7 * zoom,
                color: sRGB(0x100B08, 0.4))
    c.setFillColor(dark ? sRGB(0x2C2829, 0.68) : sRGB(0xF0E9DE, 0.68))
    c.addPath(RecordingBarLayers.shellPath)
    c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    artwork.layer.render(in: c)
    c.endTransparencyLayer()
    c.restoreGState()
  }

  func resolutionCheck(_ model: RecordingBarModel, in c: CGContext) {
    c.fill(CGRect(x: 0, y: 0, width: 480, height: 110), color: 0x514F50)
    c.type("1× display", x: 240, y: 80, size: 12, color: 0xFFFAF1, align: .center)
    for (dark, x) in [(false, 147.0), (true, 333.0)] {
      let artwork = RecordingBarLayers(scale: 1, dark: dark, opaque: false)
      artwork.update(model)
      Self.drawBar(artwork, model: model, center: CGPoint(x: x, y: 42), zoom: 1,
                   dark: dark, in: c)
    }
  }

  func comparison(_ model: RecordingBarModel, in c: CGContext) {
    let board = CGRect(origin: .zero, size: Self.size)
    c.gradient(board, top: 0x383436, bottom: 0x262426)
    c.type("Recording bar footprint", x: 49, y: 397, size: 32, color: 0xFBF3E9, serif: true)
    c.type("Current", x: 204, y: 353, size: 15, color: 0xF9F0E7, align: .center)
    c.type("Sol", x: 516, y: 353, size: 15, color: 0xF9F0E7, align: .center)
    c.type("128 × 28 pt", x: 204, y: 333, size: 11, color: 0xD1C1B4,
           align: .center, mono: true)
    c.type("124 × 28 pt", x: 516, y: 333, size: 11, color: 0xD1C1B4,
           align: .center, mono: true)
    c.fill(CGRect(x: 49, y: 312, width: 622, height: 1), color: 0xFFFFFF, alpha: 0.18)
    c.type("Actual size", x: 49, y: 288, size: 11, color: 0xD1C1B4)
    drawOriginal(center: CGPoint(x: 204, y: 252), zoom: 1, level: 0.62, in: c)
    darkBar.update(model)
    Self.drawBar(darkBar, model: model, center: CGPoint(x: 516, y: 252), zoom: 1,
                 dark: true, in: c)
    c.fill(CGRect(x: 49, y: 205, width: 622, height: 1), color: 0xFFFFFF, alpha: 0.13)
    c.type("2× detail", x: 49, y: 181, size: 11, color: 0xD1C1B4)
    drawOriginal(center: CGPoint(x: 204, y: 124), zoom: 2, level: 0.62, in: c)
    Self.drawBar(darkBar, model: model, center: CGPoint(x: 516, y: 124), zoom: 2,
                 dark: true, in: c)
    c.type("Current appearance redrawn from the shipping overlay’s source.",
           x: 49, y: 42, size: 11, color: 0xD1C1B4)
  }

  private func drawOriginal(center: CGPoint, zoom: CGFloat, level: CGFloat, in c: CGContext) {
    c.saveGState()
    c.translateBy(x: center.x, y: center.y)
    c.scaleBy(x: zoom, y: zoom)
    c.translateBy(x: -64, y: -14)
    let pill = CGRect(x: 0, y: 0, width: 128, height: 28)
    let path = CGPath(roundedRect: pill, cornerWidth: 14, cornerHeight: 14, transform: nil)
    c.setShadow(offset: CGSize(width: 0, height: -5 * zoom), blur: 11 * zoom,
                color: sRGB(0, 0.30))
    c.setFillColor(sRGB(0x17171B, 0.97))
    c.addPath(path)
    c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.gradient(pill, top: 0x292B33, bottom: 0x121217)
    c.restoreGState()
    c.rounded(pill, radius: 14, stroke: 0xFFFFFF, alpha: 0.14, width: 0.5)

    let band = CGMutablePath()
    let pitch = 60.0 / 15
    let width = pitch * 0.52
    for index in 0..<15 {
      let distance = abs(CGFloat(index - 7)) / 7
      let height = width + (20 - width) * min(1, level * (1.35 - 0.85 * distance))
      let rect = CGRect(x: 34 + (CGFloat(index) + 0.5) * pitch - width / 2,
                        y: 14 - height / 2, width: width, height: height)
      band.addRoundedRect(in: rect, cornerWidth: width / 2, cornerHeight: width / 2)
    }
    c.saveGState()
    c.addPath(band)
    c.clip()
    c.gradient(pill, top: 0xFD686B, bottom: 0xFFD159)
    c.restoreGState()
    c.setFillColor(sRGB(0xFFFFFF, 0.12))
    c.fillEllipse(in: CGRect(x: 5, y: 4.5, width: 19, height: 19))
    c.setFillColor(sRGB(0x6B99FA, 0.78))
    c.fillEllipse(in: CGRect(x: 104, y: 4.5, width: 19, height: 19))
    c.setStrokeColor(sRGB(0xFFFFFF))
    c.setLineWidth(1.7)
    c.setLineCap(.round)
    c.move(to: CGPoint(x: 11.5, y: 17))
    c.addLine(to: CGPoint(x: 17.5, y: 11))
    c.move(to: CGPoint(x: 11.5, y: 11))
    c.addLine(to: CGPoint(x: 17.5, y: 17))
    c.strokePath()
    c.setFillColor(sRGB(0xFFFFFF))
    c.addPath(CGPath(roundedRect: CGRect(x: 110.5, y: 11, width: 6, height: 6),
                     cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
    c.fillPath()
    c.restoreGState()
  }
}

func sRGB(_ value: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
          green: CGFloat((value >> 8) & 255) / 255,
          blue: CGFloat(value & 255) / 255, alpha: alpha)
}

@MainActor
private extension CGContext {
  enum Alignment { case left, center, right }

  func type(
    _ title: String, x: CGFloat, y: CGFloat, size: CGFloat, color: UInt32,
    align: Alignment = .left, weight: NSFont.Weight = .regular, mono: Bool = false,
    serif: Bool = false
  ) {
    let system = NSFont.systemFont(ofSize: size, weight: weight)
    let font: NSFont
    if mono {
      font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    } else if serif, let descriptor = system.fontDescriptor.withDesign(.serif) {
      font = NSFont(descriptor: descriptor, size: size) ?? system
    } else {
      font = system
    }
    let line = CTLineCreateWithAttributedString(NSAttributedString(
      string: title, attributes: [.font: font, .foregroundColor: sRGB(color)]
    ))
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    let inset = align == .center ? width / 2 : (align == .right ? width : 0)
    textMatrix = .identity
    textPosition = CGPoint(x: x - inset, y: y)
    CTLineDraw(line, self)
  }

  func fill(_ rect: CGRect, color: UInt32, alpha: CGFloat = 1) {
    setFillColor(sRGB(color, alpha))
    fill(rect)
  }

  func gradient(_ rect: CGRect, top: UInt32, bottom: UInt32) {
    let colors = [sRGB(bottom), sRGB(top)] as CFArray
    guard let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 1]) else {
      return
    }
    saveGState()
    clip(to: rect)
    drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.minY),
                       end: CGPoint(x: 0, y: rect.maxY), options: [])
    restoreGState()
  }

  func rounded(_ rect: CGRect, radius: CGFloat, stroke: UInt32, alpha: CGFloat = 1,
               width: CGFloat = 1) {
    addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    setStrokeColor(sRGB(stroke, alpha))
    setLineWidth(width)
    strokePath()
  }
}
