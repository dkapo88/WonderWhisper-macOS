import AppKit
import QuartzCore

/// The bar as a view: hosts the layer tree over a real blur, runs the display link only
/// while something is moving, and handles hover, clicks and accessibility.
///
/// Inputs are a state and an audio level, plus the Cancel and Finish callbacks.
@MainActor
final class RecordingBarView: NSView {
  let model: RecordingBarModel
  var onCancel: (() -> Void)?
  var onFinish: (() -> Void)?
  /// Called once the bar has completely faded out, so a host window can order out.
  var onDidHide: (() -> Void)?

  private let effectView = NSVisualEffectView()
  private let canvas = NSView()
  private let barLayer = RecordingBarLayer()
  private var link: CADisplayLink?
  private var clockTimer: Timer?
  private var lastTick: CFTimeInterval = 0
  private var sleptAt: CFTimeInterval = 0
  private var trackingArea: NSTrackingArea?
  private var lastMaskHeight: CGFloat = 0
  private lazy var cancelElement = ControlElement(label: "Cancel recording") { [weak self] in
    self?.onCancel?()
  }
  private lazy var finishElement = ControlElement(label: "Finish recording") { [weak self] in
    self?.onFinish?()
  }

  init(model: RecordingBarModel = RecordingBarModel()) {
    self.model = model
    super.init(frame: CGRect(origin: .zero, size: RecordingBarMetrics.canvasSize))
    model.options.measureMessage = { RecordingBarLayer.messageWidth($0) }

    effectView.blendingMode = .behindWindow
    effectView.state = .active
    effectView.material = .hudWindow
    effectView.isEmphasized = false
    effectView.alphaValue = 0
    addSubview(effectView)

    canvas.layer = CALayer()
    canvas.wantsLayer = true
    canvas.frame = bounds
    canvas.autoresizingMask = [.width, .height]
    // The layer tree draws in the canvas's coordinates, where hit testing and the blur
    // read `pillFrame`.
    barLayer.frame = canvas.bounds
    canvas.layer?.addSublayer(barLayer)
    addSubview(canvas)

    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Dictation")
    NSWorkspace.shared.notificationCenter.addObserver(
      self,
      selector: #selector(environmentChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil
    )
    refreshEnvironment()
    render()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var intrinsicContentSize: NSSize { RecordingBarMetrics.canvasSize }

  // MARK: - Inputs

  func setState(_ state: RecordingBarState) {
    catchUp()
    model.setState(state)
    setAccessibilityValue(model.phase.rawValue.capitalized)
    wake()
  }

  /// The app's meter level, 0...1.
  func setLevel(_ level: Float) {
    model.pushLevel(level)
    if link == nil, model.activity == .animating { wake() }
  }

  // MARK: - Environment

  @objc private func environmentChanged() { refreshEnvironment() }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshEnvironment()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    refreshEnvironment()
  }

  private func refreshEnvironment() {
    let workspace = NSWorkspace.shared
    let reduceMotion = workspace.accessibilityDisplayShouldReduceMotion
    let reduceTransparency = workspace.accessibilityDisplayShouldReduceTransparency
    if model.options.reduceMotion != reduceMotion { model.options.reduceMotion = reduceMotion }

    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let look: RecordingBarAppearance = isDark ? .dark : .light
    effectView.appearance = NSAppearance(named: look == .dark ? .darkAqua : .aqua)
    effectView.material = look == .dark ? .hudWindow : .popover
    effectView.isHidden = reduceTransparency
    barLayer.material = reduceTransparency ? .solid : .hostBlur
    barLayer.appearance = look
    barLayer.renderScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    wake()
  }

  // MARK: - Frames

  private func wake() {
    clockTimer?.invalidate()
    clockTimer = nil
    barLayer.stopBreathing()
    guard link == nil else { return }
    catchUp()
    let newLink = displayLink(target: self, selector: #selector(tick(_:)))
    // The handwriting reads the same at 60 Hz; on a 120 Hz display this halves the frames.
    newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    newLink.add(to: .main, forMode: .common)
    link = newLink
    lastTick = 0
  }

  /// Brings the model's clock up to now after the display link has been stopped, so
  /// the breath it resumes matches the one Core Animation was showing.
  private func catchUp() {
    guard link == nil, sleptAt > 0 else { return }
    let gap = CACurrentMediaTime() - sleptAt
    sleptAt = 0
    if gap > 0 { model.advance(by: gap) }
  }

  @objc private func tick(_ sender: CADisplayLink) {
    let dt = lastTick == 0 ? sender.duration : min(0.25, sender.timestamp - lastTick)
    lastTick = sender.timestamp
    model.advance(by: max(0, dt))
    render()

    switch model.activity {
    case .animating:
      break
    case .idle:
      pause()
      barLayer.startBreathing(
        period: RecordingBarModel.breathPeriod,
        phase: (model.time / RecordingBarModel.breathPeriod).truncatingRemainder(dividingBy: 1),
        base: model.makeFrame()
      )
      // Only the clock needs the app now: once a second.
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.idleSecond() }
      }
      RunLoop.main.add(timer, forMode: .common)
      clockTimer = timer
    case .asleep:
      pause()
      onDidHide?()
    }
  }

  private func idleSecond() {
    catchUp()
    sleptAt = CACurrentMediaTime()
    if model.activity != .idle {
      wake()
      return
    }
    let frame = model.makeFrame()
    barLayer.updateClock(frame)
  }

  private func pause() {
    link?.invalidate()
    link = nil
    sleptAt = CACurrentMediaTime()
  }

  private func render() {
    let frame = model.makeFrame()
    barLayer.apply(frame)

    // Keep the blur exactly under the pill, including its scale while it lands.
    let pill = barLayer.pillFrame
    let top = pill.maxY + frame.offsetY
    let size = CGSize(width: pill.width * frame.scale, height: pill.height * frame.scale)
    effectView.frame = CGRect(x: pill.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height)
    effectView.alphaValue = frame.alpha
    if abs(size.height - lastMaskHeight) > 0.25 {
      lastMaskHeight = size.height
      effectView.maskImage = Self.capsuleMask(height: size.height)
    }
  }

  private static func capsuleMask(height: CGFloat) -> NSImage {
    let h = max(2, height)
    let image = NSImage(size: NSSize(width: h + 1, height: h), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: 0, left: h / 2, bottom: 0, right: h / 2)
    image.resizingMode = .stretch
    return image
  }

  // MARK: - Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  private func control(at point: NSPoint) -> RecordingBarControl? {
    guard model.controlsAreReachable else { return nil }
    let pill = barLayer.pillFrame
    let local = CGPoint(x: point.x - pill.minX, y: point.y - pill.minY)
    for control in [RecordingBarControl.cancel, .finish]
    where model.controlRect(control).insetBy(dx: -2, dy: -2).contains(local) {
      return control
    }
    return nil
  }

  private func updateHover(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let hover: RecordingBarHover
    if let control = control(at: point) {
      hover = .control(control)
    } else if barLayer.pillFrame.insetBy(dx: -6, dy: -6).contains(point) {
      hover = .bar
    } else {
      hover = .none
    }
    guard hover != model.hover else { return }
    model.hover = hover
    wake()
  }

  override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
  override func mouseMoved(with event: NSEvent) { updateHover(with: event) }
  override func mouseExited(with event: NSEvent) {
    guard model.hover != .none else { return }
    model.hover = .none
    wake()
  }

  /// Only the two controls take clicks; the rest of the bar stays click-through.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    return control(at: local) == nil ? nil : self
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    model.pressed = control(at: convert(event.locationInWindow, from: nil))
    wake()
  }

  override func mouseUp(with event: NSEvent) {
    let pressed = model.pressed
    model.pressed = nil
    wake()
    guard let pressed, control(at: convert(event.locationInWindow, from: nil)) == pressed else { return }
    switch pressed {
    case .cancel: onCancel?()
    case .finish: onFinish?()
    }
  }

  // MARK: - Accessibility

  override func accessibilityChildren() -> [Any]? {
    guard model.controlsAreReachable else { return [] }
    let pill = barLayer.pillFrame
    for (element, control) in [(cancelElement, RecordingBarControl.cancel), (finishElement, .finish)] {
      let rect = model.controlRect(control).offsetBy(dx: pill.minX, dy: pill.minY)
      element.setAccessibilityParent(self)
      element.setAccessibilityFrameInParentSpace(rect)
    }
    return [cancelElement, finishElement]
  }
}

private final class ControlElement: NSAccessibilityElement {
  private let action: () -> Void

  init(label: String, action: @escaping () -> Void) {
    self.action = action
    super.init()
    setAccessibilityRole(.button)
    setAccessibilityLabel(label)
  }

  override func accessibilityPerformPress() -> Bool {
    action()
    return true
  }
}
