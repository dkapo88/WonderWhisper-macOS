import AppKit
import QuartzCore

/// The bar as a view: hosts the layer tree over a real blur, runs the display link only
/// while something is moving, and handles hover, clicks and accessibility.
///
/// Inputs are the same two the current overlay has, a state and an audio level, plus
/// the same two callbacks.
@MainActor
public final class RecordingBarView: NSView {
  public let model: RecordingBarModel
  public var onCancel: (() -> Void)?
  public var onFinish: (() -> Void)?
  /// Called once the bar has completely faded out, so a host window can order out.
  public var onDidHide: (() -> Void)?
  /// Called after every rendered frame with the time the frame's work took.
  public var onFrame: ((_ workSeconds: Double) -> Void)?

  /// Force an appearance instead of following the system.
  public var appearanceOverride: RecordingBarAppearance? { didSet { refreshEnvironment() } }
  /// Force the accessibility settings instead of following the system.
  public var reduceMotionOverride: Bool? { didSet { refreshEnvironment() } }
  public var reduceTransparencyOverride: Bool? { didSet { refreshEnvironment() } }
  /// Blur what is inside the same window rather than what is behind it. Only for
  /// hosting the bar on an in-window stage; the floating overlay blurs the desktop.
  public var blursWithinWindow = false {
    didSet { effectView.blendingMode = blursWithinWindow ? .withinWindow : .behindWindow }
  }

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

  public init(model: RecordingBarModel = RecordingBarModel()) {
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

  override public var intrinsicContentSize: NSSize { RecordingBarMetrics.canvasSize }

  // MARK: - Inputs

  public func setState(_ state: RecordingBarState) {
    catchUp()
    model.setState(state)
    setAccessibilityValue(model.phase.rawValue.capitalized)
    wake()
  }

  /// The app's meter level, 0...1.
  public func setLevel(_ level: Float) {
    model.pushLevel(level)
    if link == nil, model.activity == .animating { wake() }
  }

  // MARK: - Environment

  @objc private func environmentChanged() { refreshEnvironment() }

  override public func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refreshEnvironment()
  }

  override public func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    refreshEnvironment()
  }

  private func refreshEnvironment() {
    let workspace = NSWorkspace.shared
    let reduceMotion = reduceMotionOverride ?? workspace.accessibilityDisplayShouldReduceMotion
    let reduceTransparency = reduceTransparencyOverride
      ?? workspace.accessibilityDisplayShouldReduceTransparency
    if model.options.reduceMotion != reduceMotion { model.options.reduceMotion = reduceMotion }

    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let look = appearanceOverride ?? (isDark ? .dark : .light)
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
    let started = CACurrentMediaTime()
    let dt = lastTick == 0 ? sender.duration : min(0.25, sender.timestamp - lastTick)
    lastTick = sender.timestamp
    model.advance(by: max(0, dt))
    render()
    onFrame?(CACurrentMediaTime() - started)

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

  override public func updateTrackingAreas() {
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

  override public func mouseEntered(with event: NSEvent) { updateHover(with: event) }
  override public func mouseMoved(with event: NSEvent) { updateHover(with: event) }
  override public func mouseExited(with event: NSEvent) {
    guard model.hover != .none else { return }
    model.hover = .none
    wake()
  }

  /// Only the two controls take clicks; the rest of the bar stays click-through.
  override public func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    return control(at: local) == nil ? nil : self
  }

  override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override public func mouseDown(with event: NSEvent) {
    model.pressed = control(at: convert(event.locationInWindow, from: nil))
    wake()
  }

  override public func mouseUp(with event: NSEvent) {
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

  override public func accessibilityChildren() -> [Any]? {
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

/// A floating panel that puts the bar where today's overlay lives: top centre, just
/// under the menu bar. Drop-in shape for the app: a state, a level, two callbacks.
@MainActor
public final class RecordingBarOverlay {
  public let view = RecordingBarView()
  /// Which screen to appear on; the app passes its frontmost-window resolver.
  public var screenProvider: () -> NSScreen? = { NSScreen.main }
  private let panel: NSPanel

  public init() {
    let size = RecordingBarMetrics.canvasSize
    panel = NSPanel(
      contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    panel.becomesKeyOnlyIfNeeded = true
    panel.isMovableByWindowBackground = false
    panel.acceptsMouseMovedEvents = true
    panel.contentView = view
    view.onDidHide = { [weak self] in self?.panel.orderOut(nil) }
  }

  public func setState(_ state: RecordingBarState) {
    if state != .hidden, !panel.isVisible {
      position()
      panel.orderFrontRegardless()
    }
    view.setState(state)
  }

  public func setLevel(_ level: Float) { view.setLevel(level) }

  public func position() {
    guard let screen = screenProvider() else { return }
    let visible = screen.visibleFrame
    let size = panel.frame.size
    let x = screen.frame.midX - size.width / 2
    let y = visible.maxY - size.height + RecordingBarMetrics.padding - RecordingBarMetrics.topGap
    panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
  }
}
