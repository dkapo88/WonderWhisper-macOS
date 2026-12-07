import AppKit
import QuartzCore

/// Live AppKit host for the bar: a real system material underneath, two CG-drawn layers on
/// top (chrome redraws only on geometry change, content per animated frame), and accessible
/// buttons. A display link drives the model and idles itself when nothing moves.
@MainActor
public final class RecordingBarView: NSView {
  public let model: RecordingBarModel
  public var onCancel: (() -> Void)?
  public var onStop: (() -> Void)?
  /// nil follows the system; set to force (demo).
  public var forcedAppearance: BarAppearance?
  /// nil follows the system Reduce Motion setting; set to force (demo).
  public var reduceMotionOverride: Bool?
  /// Where the capsule's top-centre sits, in this view's y-down coordinates.
  public var anchor: CGPoint { CGPoint(x: bounds.midX, y: 14) }

  private let material = NSVisualEffectView()
  private let canvas = NSView()
  private let chromeLayer = DrawLayer()
  /// Shadows are GPU-rendered from a path, so geometry springs never re-blur on the CPU.
  private let shadowLayers = [CALayer(), CALayer()]
  /// Shadows sit above the glass, so they are masked to outside the capsule.
  private let shadowHost = CALayer()
  private let shadowMask = CAShapeLayer()
  private let contentLayer = DrawLayer()
  /// The string is GPU-rasterised: a handful of shape layers whose paths change per frame.
  private let stringLayer = CALayer()
  private var strokeLayers: [CAShapeLayer] = []
  private let cancelButton = ControlButton(label: "Cancel dictation", control: .cancel)
  private let stopButton = ControlButton(label: "Stop and transcribe", control: .stop)
  private var link: CADisplayLink?
  private var lastTimestamp: CFTimeInterval = 0
  private var lastChromeKey: [Int] = []
  private var lastMaskHeight = 0.0
  private var frameData: BarFrame?
  private var lastStaticKey: [Double] = []
  private var lastLook: BarAppearance?
  /// Read once and on change, never per frame (it is not free).
  private static var reduceTransparency =
    NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
  private static var observer: NSObjectProtocol?

  public init(model: RecordingBarModel) {
    self.model = model
    super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 84))
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor

    material.material = .hudWindow
    material.blendingMode = .behindWindow
    material.state = .active
    material.alphaValue = 0
    addSubview(material)

    canvas.wantsLayer = true
    canvas.layer = CALayer()
    for l in shadowLayers { shadowHost.addSublayer(l) }
    shadowMask.fillRule = .evenOdd
    shadowHost.mask = shadowMask
    canvas.layer?.addSublayer(shadowHost)
    canvas.layer?.addSublayer(chromeLayer)
    canvas.layer?.addSublayer(contentLayer)
    stringLayer.masksToBounds = true
    stringLayer.cornerCurve = .continuous
    canvas.layer?.addSublayer(stringLayer)
    canvas.layer?.opacity = 0
    addSubview(canvas)

    for button in [cancelButton, stopButton] {
      addSubview(button)
      button.isHidden = true
      button.onHover = { [weak self] control, inside in
        self?.model.setHover(inside ? control : nil)
        self?.wake()
      }
      button.onPress = { [weak self] control in
        guard let self else { return }
        self.model.press(control)
        self.wake()
        control == .cancel ? self.onCancel?() : self.onStop?()
      }
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Dictation")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  public override var isFlipped: Bool { true }

  // Click-through everywhere except the two controls.
  public override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    for button in [cancelButton, stopButton] where !button.isHidden {
      if button.frame.contains(local) { return button }
    }
    return nil
  }

  public override func layout() {
    super.layout()
    canvas.frame = bounds
    chromeLayer.frame = bounds
    contentLayer.frame = bounds
    for l in shadowLayers { l.frame = bounds }
    lastChromeKey = []
    render()
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if Self.observer == nil {
      Self.observer = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil,
        queue: .main
      ) { _ in
        MainActor.assumeIsolated {
          RecordingBarView.reduceTransparency =
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        }
      }
    }
    let scale = window?.backingScaleFactor ?? 2
    chromeLayer.contentsScale = scale
    contentLayer.contentsScale = scale
    if window != nil, link == nil {
      let l = displayLink(target: self, selector: #selector(tick(_:)))
      l.add(to: .main, forMode: .common)
      link = l
      wake()
    }
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    systemLook = nil
    lastChromeKey = []
    wake()
  }

  // MARK: Inputs (same shape as today's overlay: a level stream and a state)

  public func setLevel(_ level: Float) {
    model.ingestLevel(level)
    if level > 0.02 { wake() }
  }

  public func setState(_ state: RecordingBarState) {
    model.reduceMotion = reduceMotionOverride
      ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    model.setState(state)
    let label: String
    switch state {
    case .hidden: label = "Dictation"
    case .listening: label = "Dictation: listening"
    case .paused: label = "Dictation: paused"
    case .processing: label = "Dictation: transcribing"
    case .done: label = "Dictation: done"
    case .error(let message): label = "Dictation error: \(message)"
    case .cancelled: label = "Dictation cancelled"
    }
    setAccessibilityLabel(label)
    wake()
  }

  public func wake() {
    link?.isPaused = false
  }

  // MARK: Frame loop

  /// Step the model and redraw. Returns how soon the next frame is wanted.
  @discardableResult
  public func advance(_ dt: Double) -> FrameDemand {
    model.step(dt)
    render()
    return model.frameDemand
  }

  /// Size the layers without a window (benchmark).
  public func prepareForOffscreen(scale: Double) {
    chromeLayer.contentsScale = scale
    contentLayer.contentsScale = scale
    canvas.frame = bounds
    chromeLayer.frame = bounds
    contentLayer.frame = bounds
  }

  /// Number of string shape layers currently shown (benchmark sanity check).
  public var visibleStrokeLayers: Int { strokeLayers.filter { !$0.isHidden }.count }

  public var hasDrawnContent: Bool { contentLayer.contents != nil && chromeLayer.contents != nil }

  @objc private func tick(_ l: CADisplayLink) {
    let now = l.timestamp
    let dt = lastTimestamp == 0 ? 1.0 / 60 : now - lastTimestamp
    lastTimestamp = now
    switch advance(dt) {
    case .none:
      l.isPaused = true
      lastTimestamp = 0
    case .low:
      l.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
    case .full:
      l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    }
  }

  private var systemLook: BarAppearance?
  private var appearanceNow: BarAppearance {
    if let forcedAppearance { return forcedAppearance }
    if let systemLook { return systemLook }
    let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    systemLook = dark ? .dark : .light
    return systemLook!
  }

  /// Draw the current model frame. Public so a benchmark can drive it without a window.
  public func render() {
    let f = model.frame()
    frameData = f
    let reduceTransparency = Self.reduceTransparency
    let look = appearanceNow
    let renderer = BarRenderer(
      appearance: look,
      backing: reduceTransparency ? .solid : .externalMaterial,
      scale: Double(chromeLayer.contentsScale)
    )
    let anchor = anchor
    let rect = BarRenderer.capsule(f, anchor: anchor)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if material.isHidden != reduceTransparency { material.isHidden = reduceTransparency }
    if abs(material.alphaValue - f.presence) > 0.001 { material.alphaValue = f.presence }
    if look != lastLook {
      lastLook = look
      material.appearance = NSAppearance(named: look == .dark ? .darkAqua : .aqua)
    }
    let flippedRect = rect
    if material.frame != flippedRect { material.frame = flippedRect }
    if canvas.layer?.opacity != Float(f.presence) { canvas.layer?.opacity = Float(f.presence) }
    if abs(lastMaskHeight - rect.height) > 0.2 {
      lastMaskHeight = rect.height
      material.maskImage = Self.capsuleMask(height: rect.height)
    }

    let key = [look == .dark ? 1 : 0, reduceTransparency ? 1 : 0, Int(rect.minX * 4),
               Int(rect.minY * 4), Int(rect.width * 4), Int(rect.height * 4)]
    if key != lastChromeKey {
      lastChromeKey = key
      chromeLayer.drawer = { ctx in
        renderer.drawChrome(f, anchor: anchor, in: ctx, includeShadow: false)
      }
      chromeLayer.setNeedsDisplay()
      let yUp = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width,
                       height: rect.height)
      let path = CGPath(roundedRect: yUp, cornerWidth: rect.height / 2,
                        cornerHeight: rect.height / 2, transform: nil)
      shadowHost.frame = bounds
      shadowMask.frame = bounds
      let cutout = CGMutablePath()
      cutout.addRect(bounds)
      cutout.addPath(path)
      shadowMask.path = cutout
      for (layer, shadow) in zip(shadowLayers, renderer.shadows) {
        layer.frame = bounds
        layer.shadowPath = path
        layer.shadowColor = shadow.color.copy(alpha: 1)
        layer.shadowOpacity = Float(shadow.color.alpha)
        // CA's radius is about half of CG's blur.
        layer.shadowRadius = shadow.blur / 2
        layer.shadowOffset = CGSize(width: 0, height: -shadow.offsetY)
      }
    }
    contentLayer.drawer = { ctx in
      renderer.drawContent(f, anchor: anchor, in: ctx, includeString: false)
    }
    // While someone talks only the string moves, and it lives in shape layers, so the CG
    // content is redrawn only when controls, text or geometry change.
    let staticKey = BarRenderer.staticKey(f)
    if staticKey != lastStaticKey || contentLayer.lastDirty != rect {
      contentLayer.invalidate(rect.insetBy(dx: -2, dy: -2))
      if let dirty = contentLayer.lastDirty, dirty != rect {
        contentLayer.invalidate(dirty.insetBy(dx: -2, dy: -2))
      }
    }
    lastStaticKey = staticKey
    contentLayer.lastDirty = rect
    if chromeLayer.needsDisplay() { chromeLayer.displayIfNeeded() }
    if contentLayer.needsDisplay() { contentLayer.displayIfNeeded() }
    updateString(renderer.stringStrokes(f, anchor: anchor), capsule: rect)
    CATransaction.commit()

    let controls = BarRenderer.controls(f, anchor: anchor)
    place(cancelButton, controls.cancel)
    place(stopButton, controls.stop)
  }

  private func updateString(_ strokes: [BarRenderer.StringStroke], capsule rect: CGRect) {
    // Container = the capsule (y-up layer space), clipping the halo to the glass.
    let frame = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width,
                       height: rect.height)
    if stringLayer.frame != frame { stringLayer.frame = frame }
    if stringLayer.cornerRadius != rect.height / 2 { stringLayer.cornerRadius = rect.height / 2 }
    while strokeLayers.count < strokes.count {
      let l = CAShapeLayer()
      l.fillColor = nil
      l.lineCap = .round
      l.lineJoin = .round
      stringLayer.addSublayer(l)
      strokeLayers.append(l)
    }
    var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -rect.minX, ty: rect.maxY)
    for (i, l) in strokeLayers.enumerated() {
      guard i < strokes.count else {
        if !l.isHidden { l.isHidden = true }
        continue
      }
      let s = strokes[i]
      l.isHidden = false
      l.path = s.path.copy(using: &flip)
      l.lineWidth = s.width
      l.strokeColor = s.color
      l.lineDashPattern = s.dotted ? [0.01, 4] : nil
    }
  }

  private func place(_ button: ControlButton, _ rect: CGRect?) {
    guard let rect else {
      if !button.isHidden { button.isHidden = true }
      return
    }
    if button.isHidden { button.isHidden = false }
    let r = rect.integral
    if button.frame != r { button.frame = r }
  }

  /// Capsule mask for the material. `capInsets` keep the ends round at any width.
  private static func capsuleMask(height: Double) -> NSImage {
    let h = max(2, height)
    let image = NSImage(size: NSSize(width: h + 1, height: h), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: h / 2, left: h / 2, bottom: h / 2, right: h / 2)
    image.resizingMode = .stretch
    return image
  }
}

/// A layer whose contents come from a closure, drawn in a y-down context.
final class DrawLayer: CALayer {
  var drawer: ((CGContext) -> Void)?
  var lastDirty: CGRect?

  override init() {
    super.init()
    needsDisplayOnBoundsChange = true
  }
  override init(layer: Any) { super.init(layer: layer) }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Mark a y-down rect dirty (the layer itself is y-up).
  func invalidate(_ rect: CGRect) {
    setNeedsDisplay(CGRect(x: rect.minX, y: bounds.height - rect.maxY,
                           width: rect.width, height: rect.height))
  }

  override func draw(in ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: 0, y: bounds.height)
    ctx.scaleBy(x: 1, y: -1)
    drawer?(ctx)
    ctx.restoreGState()
  }
}

/// Invisible, accessible button over a drawn control. Drawing stays in the renderer.
final class ControlButton: NSView {
  let control: BarControl
  var onHover: ((BarControl, Bool) -> Void)?
  var onPress: ((BarControl) -> Void)?
  private var tracking: NSTrackingArea?

  init(label: String, control: BarControl) {
    self.control = control
    super.init(frame: .zero)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(label)
    toolTip = label
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  override func mouseEntered(with event: NSEvent) { onHover?(control, true) }
  override func mouseExited(with event: NSEvent) { onHover?(control, false) }
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?(control) }
  }
  override func accessibilityPerformPress() -> Bool {
    onPress?(control)
    return true
  }
}
