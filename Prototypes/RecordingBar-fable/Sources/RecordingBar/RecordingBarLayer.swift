import AppKit
import QuartzCore

/// The bar as a plain Core Animation layer tree.
///
/// It draws whatever `RecordingBarFrame` it is given and owns no timing, so the same
/// tree serves the live view (driven by a display link) and offscreen rendering.
/// While speaking, the only per-frame work is rebuilding two small paths and moving
/// the nib; colours, text and geometry are touched only when they change.
public final class RecordingBarLayer: CALayer {
  public enum Material {
    /// Nothing behind the tint: the host puts a real blur view underneath.
    case hostBlur
    /// A pre-blurred copy of what is behind the bar, with its frame in this layer's
    /// coordinates. Used for offscreen rendering, where there is no window server blur.
    case image(CGImage, CGRect)
    /// Opaque fill, for Reduce Transparency.
    case solid
  }

  public var appearance: RecordingBarAppearance = .dark {
    didSet {
      palette = .make(appearance)
      invalidateStyle()
    }
  }

  public var material: Material = .hostBlur { didSet { invalidateStyle() } }

  /// Pixels per point of the surface this is drawn on (times any zoom applied above it).
  public var renderScale: CGFloat = 2 {
    didSet { applyRenderScale() }
  }

  /// The pill's rectangle in this layer's coordinates as of the last frame.
  public private(set) var pillFrame: CGRect = .zero

  private var palette = RecordingBarPalette.make(.dark)
  private let body = CALayer()
  private let shadowFar = CALayer()
  private let shadowNear = CALayer()
  private let shadowMaskFar = CAShapeLayer()
  private let shadowMaskNear = CAShapeLayer()
  private let pill = CALayer()
  private let backdrop = CALayer()
  private let tint = CALayer()
  private let sheen = CAGradientLayer()
  private let glowGradient = CAGradientLayer()
  private let glowMask = CAShapeLayer()
  private let inkGradient = CAGradientLayer()
  private let guide = CAShapeLayer()
  private let inkMask = CALayer()
  private let ribbonShape = CAShapeLayer()
  private let lineShape = CAShapeLayer()
  private let nib = CALayer()
  private let timerText = CATextLayer()
  private let hintIcon = CALayer()
  private let hintMask = CALayer()
  private let cancelButton = CALayer()
  private let cancelGlyph = CAShapeLayer()
  private let finishButton = CALayer()
  private let finishGlyph = CAShapeLayer()
  private let check = CAShapeLayer()
  private let errorGlyph = CAShapeLayer()
  private let messageText = CATextLayer()

  private var lastWidth: Double = -1
  private var lastTimer = ""
  private var lastMessage = ""
  private var lastGradientKey: [Double] = []
  private var lastInkVersion: [Double] = []
  private var styleIsDirty = true
  private var lastFrame = RecordingBarFrame()
  private var breathing = false

  private static let nibAngle = 38.0 * Double.pi / 180
  private static let gradientStops = 30
  static let timerFont: NSFont = {
    let base = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    let features: [[NSFontDescriptor.FeatureKey: Int]] = [[
      .typeIdentifier: kNumberSpacingType,
      .selectorIdentifier: kMonospacedNumbersSelector
    ]]
    var descriptor = base.fontDescriptor.addingAttributes([.featureSettings: features])
    if let rounded = descriptor.withDesign(.rounded) { descriptor = rounded }
    return NSFont(descriptor: descriptor, size: 10.5) ?? base
  }()
  static let messageFont = NSFont.systemFont(ofSize: 11, weight: .medium)

  /// Width of an error message as this layer will draw it.
  public static func messageWidth(_ text: String) -> Double {
    let size = (text as NSString).size(withAttributes: [.font: messageFont])
    return Double(size.width.rounded(.up)) + 1
  }

  override public init() {
    super.init()
    build()
  }

  override public init(layer: Any) {
    super.init(layer: layer)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  // MARK: - Build

  private func build() {
    let canvas = RecordingBarMetrics.canvasSize
    bounds = CGRect(origin: .zero, size: canvas)
    actions = Self.noActions

    body.anchorPoint = CGPoint(x: 0.5, y: 1)
    body.actions = Self.noActions
    addSublayer(body)

    for (shadow, mask) in [(shadowFar, shadowMaskFar), (shadowNear, shadowMaskNear)] {
      shadow.actions = Self.noActions
      shadow.shadowColor = NSColor.black.cgColor
      mask.fillRule = .evenOdd
      mask.fillColor = NSColor.black.cgColor
      mask.actions = Self.noActions
      shadow.mask = mask
      body.addSublayer(shadow)
    }
    shadowFar.shadowRadius = 10
    shadowFar.shadowOffset = CGSize(width: 0, height: -4.5)
    shadowNear.shadowRadius = 1.4
    shadowNear.shadowOffset = CGSize(width: 0, height: -0.6)

    pill.anchorPoint = .zero
    pill.cornerCurve = .continuous
    pill.masksToBounds = true
    pill.actions = Self.noActions
    body.addSublayer(pill)

    backdrop.anchorPoint = .zero
    backdrop.contentsGravity = .resize
    sheen.startPoint = CGPoint(x: 0.5, y: 1)
    sheen.endPoint = CGPoint(x: 0.5, y: 0)
    sheen.locations = [0, 0.55]

    for gradient in [glowGradient, inkGradient] {
      gradient.startPoint = CGPoint(x: 0, y: 0.5)
      gradient.endPoint = CGPoint(x: 1, y: 0.5)
      gradient.anchorPoint = .zero
    }
    glowMask.fillColor = nil
    glowMask.strokeColor = NSColor.white.cgColor
    glowMask.lineCap = .round
    glowMask.lineJoin = .round
    glowMask.shadowColor = NSColor.white.cgColor
    glowMask.shadowOpacity = 1
    glowMask.shadowRadius = 2.6
    glowMask.shadowOffset = .zero
    glowMask.anchorPoint = .zero
    glowGradient.mask = glowMask

    ribbonShape.fillColor = NSColor.white.cgColor
    ribbonShape.strokeColor = nil
    lineShape.fillColor = nil
    lineShape.strokeColor = NSColor.white.cgColor
    lineShape.lineCap = .round
    lineShape.lineJoin = .round
    inkMask.anchorPoint = .zero
    ribbonShape.anchorPoint = .zero
    lineShape.anchorPoint = .zero
    inkMask.addSublayer(ribbonShape)
    inkMask.addSublayer(lineShape)
    inkGradient.mask = inkMask

    nib.shadowOffset = .zero
    nib.shadowRadius = 4.5

    guide.fillColor = nil
    guide.lineWidth = 1
    guide.lineCap = .round
    guide.lineDashPattern = [0.01, 4.2]
    guide.anchorPoint = .zero

    timerText.alignmentMode = .right
    timerText.truncationMode = .none
    messageText.alignmentMode = .left
    messageText.truncationMode = .end
    messageText.anchorPoint = CGPoint(x: 0, y: 0.5)

    hintMask.contentsGravity = .resizeAspect
    hintIcon.mask = hintMask
    if let symbol = Self.symbolImage("mic.slash.fill", pointSize: 10.5) {
      hintMask.contents = symbol
    }

    let size = RecordingBarMetrics.buttonSize
    for (button, glyph) in [(cancelButton, cancelGlyph), (finishButton, finishGlyph)] {
      button.bounds = CGRect(x: 0, y: 0, width: size, height: size)
      button.cornerRadius = size / 2
      glyph.frame = button.bounds
      glyph.actions = Self.noActions
      button.addSublayer(glyph)
    }
    let cross = CGMutablePath()
    let arm = 3.1
    let c = size / 2
    cross.move(to: CGPoint(x: c - arm, y: c - arm))
    cross.addLine(to: CGPoint(x: c + arm, y: c + arm))
    cross.move(to: CGPoint(x: c - arm, y: c + arm))
    cross.addLine(to: CGPoint(x: c + arm, y: c - arm))
    cancelGlyph.path = cross
    cancelGlyph.fillColor = nil
    cancelGlyph.lineWidth = 1.6
    cancelGlyph.lineCap = .round
    let square = CGRect(x: c - 3.2, y: c - 3.2, width: 6.4, height: 6.4)
    finishGlyph.path = CGPath(roundedRect: square, cornerWidth: 1.6, cornerHeight: 1.6, transform: nil)
    finishGlyph.strokeColor = nil

    let glyphBox = CGRect(x: 0, y: 0, width: 18, height: 18)
    let tick = CGMutablePath()
    tick.move(to: CGPoint(x: 3.6, y: 9.2))
    tick.addLine(to: CGPoint(x: 7.4, y: 5.2))
    tick.addLine(to: CGPoint(x: 14.6, y: 13.2))
    check.bounds = glyphBox
    check.path = tick
    check.fillColor = nil
    check.lineWidth = 2.2
    check.lineCap = .round
    check.lineJoin = .round

    let bang = CGMutablePath()
    bang.move(to: CGPoint(x: 9, y: 14.2))
    bang.addLine(to: CGPoint(x: 9, y: 8.2))
    bang.move(to: CGPoint(x: 9, y: 4.1))
    bang.addLine(to: CGPoint(x: 9, y: 4.1))
    errorGlyph.bounds = glyphBox
    errorGlyph.path = bang
    errorGlyph.fillColor = nil
    errorGlyph.lineWidth = 2.3
    errorGlyph.lineCap = .round

    let content: [CALayer] = [
      backdrop, tint, sheen, guide, glowGradient, inkGradient, nib, timerText, hintIcon,
      cancelButton, finishButton, check, errorGlyph, messageText
    ]
    for layer in content {
      layer.actions = Self.noActions
      pill.addSublayer(layer)
    }
    for layer in [glowMask, inkMask, ribbonShape, lineShape, hintMask] as [CALayer] {
      layer.actions = Self.noActions
    }
    applyRenderScale()
  }

  private static let noActions: [String: CAAction] = {
    let keys = [
      "bounds", "position", "frame", "opacity", "transform", "path", "contents", "hidden",
      "backgroundColor", "borderColor", "shadowPath", "shadowOpacity", "cornerRadius",
      "colors", "locations", "strokeEnd", "strokeColor", "fillColor", "lineWidth",
      "sublayerTransform", "string", "foregroundColor", "shadowRadius", "shadowColor"
    ]
    return Dictionary(uniqueKeysWithValues: keys.map { ($0, NSNull() as CAAction) })
  }()

  private static func symbolImage(_ name: String, pointSize: CGFloat) -> CGImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: pointSize * 4, weight: .semibold)
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(configuration) else { return nil }
    var rect = CGRect(origin: .zero, size: image.size)
    return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
  }

  private func applyRenderScale() {
    func visit(_ layer: CALayer) {
      layer.contentsScale = renderScale
      layer.sublayers?.forEach(visit)
      if let mask = layer.mask { visit(mask) }
    }
    visit(self)
  }

  private func invalidateStyle() {
    styleIsDirty = true
    lastGradientKey = []
    lastInkVersion = []
    lastTimer = ""
    lastMessage = "\u{0}"
    lastWidth = -1
    apply(lastFrame)
  }

  // MARK: - Frame

  public func apply(_ frame: RecordingBarFrame) {
    lastFrame = frame
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let height = RecordingBarMetrics.height
    let width = frame.width
    let canvas = bounds.size
    let top = canvas.height - RecordingBarMetrics.padding

    // Body: position, scale, fade
    body.bounds = CGRect(x: 0, y: 0, width: width, height: height)
    body.position = CGPoint(x: canvas.width / 2 + frame.offsetX, y: top + frame.offsetY)
    body.transform = CATransform3DMakeScale(frame.scale, frame.scale, 1)
    body.opacity = Float(frame.alpha)
    body.isHidden = frame.alpha < 0.002
    pillFrame = CGRect(x: canvas.width / 2 + frame.offsetX - width / 2, y: top - height, width: width, height: height)
    if body.isHidden { return }

    if styleIsDirty { applyStyle() }
    if width != lastWidth { layoutPill(width: width, height: height) }

    if case .image(_, let rect) = material {
      backdrop.frame = rect.offsetBy(dx: -pillFrame.minX, dy: -pillFrame.minY - frame.offsetY)
    }

    // Border picks up the outcome colour.
    var border = palette.border
    border = border.mixed(palette.success.alpha(0.55), frame.successMix)
    border = border.mixed(palette.failure.alpha(0.6), frame.errorMix)
    pill.borderColor = border.cgColor

    guide.isHidden = frame.guideAlpha < 0.003 || frame.guideEnd - frame.guideStart < 4
    if !guide.isHidden {
      let line = CGMutablePath()
      line.move(to: CGPoint(x: frame.guideEnd, y: frame.guideY))
      line.addLine(to: CGPoint(x: frame.guideStart, y: frame.guideY))
      guide.path = line
      guide.opacity = Float(frame.guideAlpha)
    }
    applyInk(frame, width: width, height: height)
    applyNib(frame)
    applySlot(frame, width: width, height: height)
    applyControls(frame)
    applyOutcome(frame, height: height)
  }

  private func applyStyle() {
    styleIsDirty = false
    pill.borderWidth = max(0.5, 1 / renderScale)
    shadowFar.shadowOpacity = palette.shadowOpacity
    shadowNear.shadowOpacity = palette.shadowOpacity * 0.8
    switch material {
    case .hostBlur:
      backdrop.isHidden = true
      tint.backgroundColor = palette.glassTint.faded(0.55).cgColor
    case .image(let image, _):
      backdrop.isHidden = false
      backdrop.contents = image
      tint.backgroundColor = palette.glassTint.cgColor
    case .solid:
      backdrop.isHidden = true
      tint.backgroundColor = palette.solidFill.cgColor
      pill.borderWidth = max(1, 1 / renderScale)
    }
    sheen.colors = [palette.sheenTop.cgColor, palette.sheenTop.alpha(0).cgColor]
    glowGradient.isHidden = !palette.glows
    guide.strokeColor = palette.secondaryText.faded(0.42).cgColor
    nib.shadowColor = palette.nibGlow.alpha(1).cgColor
    hintIcon.backgroundColor = palette.hint.cgColor
    cancelGlyph.strokeColor = palette.cancelGlyph.cgColor
    finishGlyph.fillColor = palette.finishGlyph.cgColor
    check.strokeColor = palette.success.cgColor
    errorGlyph.strokeColor = palette.failure.cgColor
  }

  private func layoutPill(width: Double, height: Double) {
    lastWidth = width
    let rect = CGRect(x: 0, y: 0, width: width, height: height)
    pill.bounds = rect
    pill.position = .zero
    pill.cornerRadius = height / 2
    tint.frame = rect
    sheen.frame = rect
    for layer in [glowGradient, inkGradient, glowMask, inkMask, ribbonShape, lineShape] as [CALayer] {
      layer.bounds = rect
      layer.position = .zero
    }

    let capsule = CGPath(roundedRect: rect, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil)
    let outer = rect.insetBy(dx: -60, dy: -60)
    for (shadow, mask) in [(shadowFar, shadowMaskFar), (shadowNear, shadowMaskNear)] {
      shadow.frame = rect
      shadow.shadowPath = capsule
      // Knock the pill's own shape out of its shadow so glass stays clear.
      let hole = CGMutablePath()
      hole.addRect(outer)
      hole.addPath(capsule)
      mask.frame = rect
      mask.path = hole
    }
  }

  private func applyInk(_ frame: RecordingBarFrame, width: Double, height: Double) {
    let visible = frame.inkAlpha > 0.003 && !frame.strokes.isEmpty
    inkGradient.isHidden = !visible
    glowGradient.isHidden = !visible || !palette.glows || frame.inkGlow < 0.01
    guard visible else { return }

    if frame.inkVersion != lastInkVersion || frame.inkVersion.isEmpty {
      lastInkVersion = frame.inkVersion
      rebuildInkPaths(frame)
    }
    lineShape.lineWidth = frame.inkLineWidth
    if !glowGradient.isHidden {
      glowMask.lineWidth = frame.inkLineWidth + 0.5
      glowGradient.opacity = Float(0.5 * frame.inkGlow)
    }
    applyInkColours(frame, width: width)
  }

  private func rebuildInkPaths(_ frame: RecordingBarFrame) {
    let line = CGMutablePath()
    let ribbon = CGMutablePath()
    let nx = CGFloat(cos(Self.nibAngle))
    let ny = CGFloat(sin(Self.nibAngle))
    let drawRibbon = frame.ribbon > 0.01
    for stroke in frame.strokes {
      let points = stroke.points
      guard points.count > 1 else { continue }
      line.addLines(between: points)
      guard drawRibbon else { continue }
      let halves = stroke.halves
      var edge = [CGPoint](repeating: .zero, count: points.count * 2)
      let last = points.count * 2 - 1
      for index in 0..<points.count {
        let p = points[index]
        let h = halves[index]
        edge[index] = CGPoint(x: p.x + nx * h, y: p.y + ny * h)
        edge[last - index] = CGPoint(x: p.x - nx * h, y: p.y - ny * h)
      }
      ribbon.addLines(between: edge)
      ribbon.closeSubpath()
    }
    lineShape.path = line
    ribbonShape.path = drawRibbon ? ribbon : nil
    if palette.glows { glowMask.path = line }
  }

  private func applyInkColours(_ frame: RecordingBarFrame, width: Double) {
    let key = [
      width, frame.nibRestX, frame.fadeStart, frame.wipeEdge.isFinite ? frame.wipeEdge : -1,
      frame.typeMix, frame.shimmer, frame.shimmerPhase * frame.typeMix, frame.neutralMix,
      frame.inkAlpha
    ].map { ($0 * 500).rounded() }
    guard key != lastGradientKey else { return }
    lastGradientKey = key

    let count = Self.gradientStops
    var colours: [CGColor] = []
    colours.reserveCapacity(count)
    let sweepStart = frame.fadeStart - 26
    let sweepEnd = frame.nibRestX + 30
    let bandCentre = sweepStart + (sweepEnd - sweepStart) * frame.shimmerPhase
    for index in 0..<count {
      let x = width * Double(index) / Double(count - 1)
      var colour = palette.ink(behindNib: frame.nibRestX + 2 - x)
      if frame.typeMix > 0.001 {
        let offset = (x - bandCentre) / 13
        let band = exp(-offset * offset) * frame.shimmer
        colour = colour.mixed(palette.type.mixed(palette.typeBright, band), frame.typeMix)
      }
      if frame.neutralMix > 0.001 {
        colour = colour.mixed(palette.neutral.alpha(colour.a * 0.8), frame.neutralMix)
      }
      var alpha = smoothstep(frame.fadeStart, frame.fadeEnd, x) * frame.inkAlpha
      if frame.wipeEdge.isFinite { alpha *= 1 - smoothstep(frame.wipeEdge - 9, frame.wipeEdge, x) }
      colours.append(colour.faded(alpha).cgColor)
    }
    inkGradient.colors = colours
    glowGradient.colors = colours
  }

  private func applyNib(_ frame: RecordingBarFrame) {
    nib.isHidden = frame.nibAlpha < 0.003
    guard !nib.isHidden else { return }
    let size = frame.nibSize
    nib.bounds = CGRect(origin: .zero, size: size)
    nib.position = frame.nibCenter
    nib.cornerRadius = min(size.width, size.height) / 2
    nib.opacity = Float(frame.nibAlpha)
    let colour = palette.nib
      .mixed(palette.typeBright, frame.typeMix)
      .mixed(palette.hint, frame.hintMix)
    nib.backgroundColor = colour.cgColor
    nib.shadowPath = CGPath(ellipseIn: nib.bounds, transform: nil)
    nib.shadowOpacity = Float(frame.nibGlow * (palette.glows ? 0.95 : 0.4))
  }

  private func applySlot(_ frame: RecordingBarFrame, width: Double, height: Double) {
    timerText.isHidden = frame.timerAlpha < 0.003
    if !timerText.isHidden {
      if frame.timerText != lastTimer {
        lastTimer = frame.timerText
        timerText.string = NSAttributedString(string: frame.timerText, attributes: [
          .font: Self.timerFont,
          .foregroundColor: NSColor(cgColor: palette.secondaryText.cgColor) ?? .white
        ])
      }
      let lineHeight = 13.0
      timerText.frame = CGRect(x: width - 10 - 48, y: (height - lineHeight) / 2 + 0.25, width: 48, height: lineHeight)
      timerText.opacity = Float(frame.timerAlpha)
    }
    hintIcon.isHidden = frame.hintAlpha < 0.003
    if !hintIcon.isHidden {
      let side = 13.0
      hintIcon.frame = CGRect(x: width - 10 - 17, y: (height - side) / 2, width: side, height: side)
      hintMask.frame = hintIcon.bounds
      hintIcon.opacity = Float(frame.hintAlpha)
    }
  }

  private func applyControls(_ frame: RecordingBarFrame) {
    let pairs: [(CALayer, RecordingBarFrame.Button, Ink, Ink)] = [
      (cancelButton, frame.cancel, palette.cancelFill, palette.cancelFill.faded(1.7)),
      (finishButton, frame.finish, palette.finishFill.faded(0.92), palette.finishFill)
    ]
    for (layer, button, rest, lit) in pairs {
      layer.isHidden = button.alpha < 0.003
      guard !layer.isHidden else { continue }
      layer.position = button.center
      layer.opacity = Float(button.alpha)
      layer.transform = CATransform3DMakeScale(button.scale, button.scale, 1)
      layer.backgroundColor = rest.mixed(lit, button.highlight).cgColor
    }
  }

  private func applyOutcome(_ frame: RecordingBarFrame, height: Double) {
    check.isHidden = frame.checkAlpha < 0.003
    if !check.isHidden {
      check.position = CGPoint(x: frame.glyphX, y: height / 2)
      check.strokeEnd = frame.checkProgress
      check.opacity = Float(frame.checkAlpha)
      check.transform = CATransform3DMakeScale(frame.checkScale, frame.checkScale, 1)
    }
    errorGlyph.isHidden = frame.errorAlpha < 0.003
    if !errorGlyph.isHidden {
      errorGlyph.position = CGPoint(x: frame.glyphX, y: height / 2)
      errorGlyph.opacity = Float(frame.errorAlpha)
      errorGlyph.transform = CATransform3DMakeScale(frame.errorScale, frame.errorScale, 1)
    }
    messageText.isHidden = frame.messageAlpha < 0.003 || frame.message.isEmpty
    if !messageText.isHidden {
      if frame.message != lastMessage {
        lastMessage = frame.message
        messageText.string = NSAttributedString(string: frame.message, attributes: [
          .font: Self.messageFont,
          .foregroundColor: NSColor(cgColor: palette.primaryText.cgColor) ?? .white
        ])
      }
      messageText.bounds = CGRect(x: 0, y: 0, width: frame.messageWidth, height: 14)
      messageText.position = CGPoint(x: frame.messageX, y: height / 2 + 0.25)
      messageText.opacity = Float(frame.messageAlpha)
    }
  }

  /// Updates only the timer, for the once-a-second tick while the display link is off.
  public func updateClock(_ frame: RecordingBarFrame) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    applySlot(frame, width: frame.width, height: RecordingBarMetrics.height)
    CATransaction.commit()
  }

  // MARK: - Idle breath

  /// Hands the nib's breath to Core Animation so the host can stop its display link.
  /// `phase` is where the breath is in its cycle (0...1 of the period) right now.
  public func startBreathing(period: Double, phase: Double, base: RecordingBarFrame) {
    guard !breathing else { return }
    breathing = true
    let samples = 24
    var scales: [Double] = []
    var alphas: [Double] = []
    var glows: [Double] = []
    for index in 0...samples {
      let breath = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(samples))
      scales.append(1 + 0.2 * breath)
      alphas.append(1 - 0.3 * (1 - breath))
      glows.append(0.5 * (1 - 0.4 * (1 - breath)) * (palette.glows ? 0.95 : 0.4))
    }
    // The model's frame already has the breath baked in; rest the layer at breath 0
    // and let the animation supply the rest.
    let dot = 4.2
    nib.bounds = CGRect(x: 0, y: 0, width: dot, height: dot)
    nib.cornerRadius = dot / 2
    nib.shadowPath = CGPath(ellipseIn: nib.bounds, transform: nil)
    let now = nib.convertTime(CACurrentMediaTime(), from: nil)
    for (keyPath, values) in [("transform.scale", scales), ("opacity", alphas), ("shadowOpacity", glows)] {
      let animation = CAKeyframeAnimation(keyPath: keyPath)
      animation.values = values
      animation.duration = period
      animation.repeatCount = .infinity
      animation.calculationMode = .linear
      animation.beginTime = now - phase * period
      nib.add(animation, forKey: "breath." + keyPath)
    }
  }

  public func stopBreathing() {
    guard breathing else { return }
    breathing = false
    nib.removeAllAnimations()
  }
}
