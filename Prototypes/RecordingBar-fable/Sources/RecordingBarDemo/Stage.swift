import AppKit
import CoreImage
import QuartzCore
import RecordingBar

/// Procedural wallpapers: nothing here comes from the user's machine.
enum Backdrop: String, CaseIterable {
  case neutral, bright, dark, busy

  static let menuBarHeight: CGFloat = 24

  var isDark: Bool { self == .dark }

  /// Draws the wallpaper, with a plain menu bar strip along the top.
  func image(size: CGSize, scale: CGFloat) -> CGImage {
    let width = Int(size.width * scale)
    let height = Int(size.height * scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { fatalError("no bitmap context") }
    context.scaleBy(x: scale, y: scale)
    var random = Lehmer(seed: 0xB0BA)

    func gradient(_ top: (CGFloat, CGFloat, CGFloat), _ bottom: (CGFloat, CGFloat, CGFloat)) {
      let colours = [
        CGColor(srgbRed: bottom.0, green: bottom.1, blue: bottom.2, alpha: 1),
        CGColor(srgbRed: top.0, green: top.1, blue: top.2, alpha: 1)
      ] as CFArray
      if let g = CGGradient(colorsSpace: space, colors: colours, locations: [0, 1]) {
        context.drawLinearGradient(
          g, start: .zero, end: CGPoint(x: size.width * 0.2, y: size.height),
          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
      }
    }
    func blob(_ centre: CGPoint, _ radius: CGFloat, _ colour: (CGFloat, CGFloat, CGFloat, CGFloat)) {
      let colours = [
        CGColor(srgbRed: colour.0, green: colour.1, blue: colour.2, alpha: colour.3),
        CGColor(srgbRed: colour.0, green: colour.1, blue: colour.2, alpha: 0)
      ] as CFArray
      if let g = CGGradient(colorsSpace: space, colors: colours, locations: [0, 1]) {
        context.drawRadialGradient(g, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: radius, options: [])
      }
    }

    switch self {
    case .neutral:
      gradient((0.72, 0.76, 0.83), (0.52, 0.57, 0.68))
      blob(CGPoint(x: size.width * 0.2, y: size.height * 0.75), size.width * 0.5, (0.86, 0.82, 0.88, 0.5))
      blob(CGPoint(x: size.width * 0.85, y: size.height * 0.3), size.width * 0.45, (0.45, 0.55, 0.72, 0.5))
    case .bright:
      gradient((1.0, 0.995, 0.98), (0.95, 0.97, 1.0))
      blob(CGPoint(x: size.width * 0.3, y: size.height * 0.9), size.width * 0.4, (1.0, 0.93, 0.80, 0.7))
      blob(CGPoint(x: size.width * 0.75, y: size.height * 0.5), size.width * 0.4, (0.88, 0.94, 1.0, 0.8))
    case .dark:
      gradient((0.035, 0.035, 0.055), (0.07, 0.06, 0.11))
      blob(CGPoint(x: size.width * 0.7, y: size.height * 0.8), size.width * 0.4, (0.16, 0.12, 0.30, 0.5))
    case .busy:
      gradient((0.95, 0.35, 0.25), (0.15, 0.25, 0.75))
      for _ in 0..<Int(size.width * size.height / 500) {
        let w = 8 + random.unit() * 60
        let h = 6 + random.unit() * 34
        let x = random.unit() * size.width - 20
        let y = random.unit() * size.height - 10
        let hue = random.unit()
        let bright = random.unit() < 0.3 ? (random.unit() < 0.5 ? 0.06 : 0.98) : 0.55 + 0.4 * random.unit()
        let colour = NSColor(hue: hue, saturation: bright < 0.1 || bright > 0.97 ? 0 : 0.85, brightness: bright, alpha: 1)
        context.setFillColor(colour.usingColorSpace(.sRGB)?.cgColor ?? colour.cgColor)
        if random.unit() < 0.35 {
          context.fillEllipse(in: CGRect(x: x, y: y, width: h, height: h))
        } else {
          context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
      }
      // A page of "text" right where the bar sits, the hardest case for legibility.
      context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
      let page = CGRect(x: size.width / 2 - 70, y: size.height - 86, width: 110, height: 70)
      context.fill(page)
      context.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1))
      var y = page.maxY - 8
      while y > page.minY + 4 {
        context.fill(CGRect(x: page.minX + 6, y: y, width: 40 + random.unit() * 55, height: 2.2))
        y -= 5.5
      }
    }

    // Menu bar
    let bar = CGRect(x: 0, y: size.height - Self.menuBarHeight, width: size.width, height: Self.menuBarHeight)
    context.setFillColor(isDark
      ? CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 0.72)
      : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: self == .busy ? 0.78 : 0.5))
    context.fill(bar)
    let ink: CGFloat = isDark ? 1 : 0
    context.setFillColor(CGColor(srgbRed: ink, green: ink, blue: ink, alpha: 0.5))
    var x: CGFloat = 16
    for w in [14.0, 46, 26, 28, 34, 44, 30] as [CGFloat] where x + w < size.width / 2 - 100 {
      context.fill(CGRect(x: x, y: bar.midY - 2.5, width: w, height: 5))
      x += w + 16
    }
    x = size.width - 16
    for w in [52.0, 14, 14, 14] as [CGFloat] where x - w > size.width / 2 + 100 {
      context.fill(CGRect(x: x - w, y: bar.midY - 2.5, width: w, height: 5))
      x -= w + 14
    }
    guard let image = context.makeImage() else { fatalError("no image") }
    return image
  }

  /// What a blur material would show behind the bar: heavy blur plus a lift in saturation.
  static func blurred(_ image: CGImage, radius: CGFloat) -> CGImage {
    let input = CIImage(cgImage: image)
    let blurred = input.clampedToExtent()
      .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
      .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.6])
      .cropped(to: input.extent)
    let context = CIContext(options: [.workingColorSpace: NSNull()])
    return context.createCGImage(blurred, from: input.extent) ?? image
  }
}

struct Lehmer {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func unit() -> CGFloat {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return CGFloat(state >> 40) / CGFloat(1 << 24)
  }
}

/// A patch of desktop with the bar where it lives: top centre, just under the menu bar.
final class World {
  let layer = CALayer()
  let bar = RecordingBarLayer()
  private let cursor = CAShapeLayer()
  private let size: CGSize

  /// Centre of the resting pill, in the world's coordinates.
  var pillCentre: CGPoint {
    CGPoint(
      x: size.width / 2,
      y: size.height - Backdrop.menuBarHeight - CGFloat(RecordingBarMetrics.topGap) - CGFloat(RecordingBarMetrics.height) / 2
    )
  }

  init(
    size: CGSize, wallpaper: CGImage, blurred: CGImage, appearance: RecordingBarAppearance,
    renderScale: CGFloat, solid: Bool = false
  ) {
    self.size = size
    layer.anchorPoint = .zero
    layer.bounds = CGRect(origin: .zero, size: size)
    layer.contents = wallpaper
    layer.contentsGravity = .resize
    layer.masksToBounds = true

    let canvas = RecordingBarMetrics.canvasSize
    let pillTop = size.height - Backdrop.menuBarHeight - CGFloat(RecordingBarMetrics.topGap)
    bar.anchorPoint = .zero
    bar.position = CGPoint(
      x: (size.width - canvas.width) / 2,
      y: pillTop - (canvas.height - CGFloat(RecordingBarMetrics.padding))
    )
    bar.appearance = appearance
    bar.renderScale = renderScale
    let worldInBar = CGRect(origin: CGPoint(x: -bar.position.x, y: -bar.position.y), size: size)
    bar.material = solid ? .solid : .image(blurred, worldInBar)
    layer.addSublayer(bar)

    // A plain arrow pointer for the hover and click beats.
    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 0, y: 0))
    arrow.addLine(to: CGPoint(x: 0, y: -15.5))
    arrow.addLine(to: CGPoint(x: 3.6, y: -12.2))
    arrow.addLine(to: CGPoint(x: 6.2, y: -18))
    arrow.addLine(to: CGPoint(x: 8.6, y: -17))
    arrow.addLine(to: CGPoint(x: 6.1, y: -11.3))
    arrow.addLine(to: CGPoint(x: 11, y: -11.3))
    arrow.closeSubpath()
    cursor.path = arrow
    cursor.fillColor = NSColor.black.cgColor
    cursor.strokeColor = NSColor.white.cgColor
    cursor.lineWidth = 1
    cursor.lineJoin = .round
    cursor.shadowOpacity = 0.3
    cursor.shadowRadius = 1.5
    cursor.shadowOffset = CGSize(width: 0, height: -1)
    cursor.contentsScale = renderScale
    cursor.isHidden = true
    cursor.actions = ["position": NSNull(), "hidden": NSNull(), "transform": NSNull()]
    layer.addSublayer(cursor)
  }

  func update(frame: RecordingBarFrame, pointer: CGPoint?, pressed: Bool) {
    bar.apply(frame)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let pointer {
      cursor.isHidden = false
      cursor.position = CGPoint(x: pillCentre.x + pointer.x, y: pillCentre.y + pointer.y)
      let s: CGFloat = pressed ? 0.88 : 1
      cursor.transform = CATransform3DMakeScale(s, s, 1)
    } else {
      cursor.isHidden = true
    }
    CATransaction.commit()
  }
}

/// A re-drawing of today's overlay from the values in `WaveformOverlayController`, used
/// only for the size comparison.
enum LegacyBar {
  static let size = CGSize(width: 128, height: 28)

  static func make(renderScale: CGFloat) -> CALayer {
    let host = CALayer()
    host.bounds = CGRect(origin: .zero, size: size)
    let shadow = CALayer()
    shadow.frame = host.bounds
    shadow.shadowColor = NSColor.black.cgColor
    shadow.shadowOpacity = 0.30
    shadow.shadowRadius = 11
    shadow.shadowOffset = CGSize(width: 0, height: -5)
    shadow.shadowPath = CGPath(roundedRect: host.bounds, cornerWidth: 14, cornerHeight: 14, transform: nil)
    host.addSublayer(shadow)

    let body = CAGradientLayer()
    body.frame = host.bounds
    body.colors = [
      CGColor(srgbRed: 0.16, green: 0.17, blue: 0.20, alpha: 0.97),
      CGColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 0.97)
    ]
    body.startPoint = CGPoint(x: 0.5, y: 1)
    body.endPoint = CGPoint(x: 0.5, y: 0)
    body.cornerRadius = 14
    body.cornerCurve = .continuous
    body.borderColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
    body.borderWidth = 0.5
    body.masksToBounds = true
    host.addSublayer(body)

    let button: CGFloat = 19
    let cancel = CAShapeLayer()
    cancel.frame = CGRect(x: 5, y: 4.5, width: button, height: button)
    cancel.backgroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
    cancel.cornerRadius = button / 2
    let cross = CGMutablePath()
    let inset: CGFloat = 6.27
    cross.move(to: CGPoint(x: inset, y: inset))
    cross.addLine(to: CGPoint(x: button - inset, y: button - inset))
    cross.move(to: CGPoint(x: button - inset, y: inset))
    cross.addLine(to: CGPoint(x: inset, y: button - inset))
    cancel.path = cross
    cancel.strokeColor = NSColor.white.cgColor
    cancel.lineWidth = 1.7
    cancel.lineCap = .round
    body.addSublayer(cancel)

    let finish = CAShapeLayer()
    finish.frame = CGRect(x: size.width - 5 - button, y: 4.5, width: button, height: button)
    finish.backgroundColor = CGColor(srgbRed: 0.42, green: 0.60, blue: 0.98, alpha: 0.78)
    finish.cornerRadius = button / 2
    let side: CGFloat = 6.08
    let square = CGRect(x: (button - side) / 2, y: (button - side) / 2, width: side, height: side)
    finish.path = CGPath(roundedRect: square, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
    finish.fillColor = NSColor.white.cgColor
    body.addSublayer(finish)

    // The symmetric equaliser at a mid speaking level.
    let ramp = CAGradientLayer()
    ramp.frame = host.bounds
    ramp.colors = [
      CGColor(srgbRed: 1.00, green: 0.82, blue: 0.35, alpha: 1),
      CGColor(srgbRed: 1.00, green: 0.58, blue: 0.31, alpha: 1),
      CGColor(srgbRed: 0.99, green: 0.40, blue: 0.42, alpha: 1)
    ]
    ramp.startPoint = CGPoint(x: 0, y: 0)
    ramp.endPoint = CGPoint(x: 1, y: 1)
    let bars = CAShapeLayer()
    bars.frame = host.bounds
    let area = CGRect(x: 34, y: 4, width: 60, height: 20)
    let count = 15
    let pitch = area.width / CGFloat(count)
    let barWidth = pitch * 0.52
    let path = CGMutablePath()
    let level: CGFloat = 0.55
    for index in 0..<count {
      let distance = abs(CGFloat(index) - 7) / 7
      let reach = min(1, max(0, level * (1.35 - 0.85 * distance)))
      let wobble = 1 + 0.12 * sin(CGFloat(index) * 2.3)
      let h = barWidth + (area.height - barWidth) * min(1, reach * wobble)
      let x = area.minX + pitch * CGFloat(index) + (pitch - barWidth) / 2
      path.addRoundedRect(
        in: CGRect(x: x, y: area.midY - h / 2, width: barWidth, height: h),
        cornerWidth: barWidth / 2, cornerHeight: barWidth / 2
      )
    }
    bars.path = path
    bars.fillColor = NSColor.black.cgColor
    ramp.mask = bars
    body.addSublayer(ramp)

    func visit(_ layer: CALayer) {
      layer.contentsScale = renderScale
      layer.sublayers?.forEach(visit)
      layer.mask.map(visit)
    }
    visit(host)
    return host
  }
}

enum Label {
  static func make(
    _ string: String, size: CGFloat, weight: NSFont.Weight = .regular, colour: NSColor,
    alignment: CATextLayerAlignmentMode = .center, scale: CGFloat, mono: Bool = false
  ) -> CATextLayer {
    let layer = CATextLayer()
    layer.contentsScale = scale
    layer.alignmentMode = alignment
    layer.actions = ["contents": NSNull(), "string": NSNull(), "position": NSNull(), "bounds": NSNull()]
    set(layer, string, size: size, weight: weight, colour: colour, mono: mono)
    return layer
  }

  static func set(
    _ layer: CATextLayer, _ string: String, size: CGFloat, weight: NSFont.Weight = .regular,
    colour: NSColor, mono: Bool = false
  ) {
    let font = mono
      ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
      : NSFont.systemFont(ofSize: size, weight: weight)
    layer.string = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: colour])
  }
}
