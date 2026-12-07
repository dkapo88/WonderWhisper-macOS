import AppKit
import QuartzCore

/// The host supplies normalized meter updates and a dictation state on the main actor.
/// Keep the view at its intrinsic size and leave room around it for the shadow.
@MainActor
public final class RecordingBarView: NSView {
  public static let size = RecordingBarLayers.size
  public static let shadowPadding: CGFloat = 18

  public var onCancel: (() -> Void)?
  public var onFinish: (() -> Void)?
  /// True before the panel should order in, false once the dismissal has finished.
  public var onPresentationChange: ((Bool) -> Void)?
  public var inputDeviceName: String? {
    didSet {
      let hint = inputDeviceName.map { "Input: \($0)" }
      clockHint.toolTip = hint
      clockHint.setAccessibilityHelp(hint)
    }
  }
  public var state: RecordingBarState { model.state }

  private var model = RecordingBarModel(at: CACurrentMediaTime())
  private let artwork = RecordingBarLayers(scale: 2, dark: true, opaque: false)
  private let surface = NSView(frame: RecordingBarLayers.bounds)
  private let material = NSVisualEffectView(frame: RecordingBarLayers.bounds)
  private let paint = NSView(frame: RecordingBarLayers.bounds)
  private let clockHint = NSView(frame: RecordingBarLayers.clockHit)
  private let cancelButton = HitButton(frame: RecordingBarLayers.cancelHit)
  private let finishButton = HitButton(frame: RecordingBarLayers.finishHit)
  private let displayTarget = DisplayTarget()
  private var displayLink: CADisplayLink?
  private var clockTimer: Timer?
  private var presented = false

  public init() {
    super.init(frame: RecordingBarLayers.bounds)
    wantsLayer = true
    surface.wantsLayer = true
    surface.layer?.shadowPath = RecordingBarLayers.shellPath
    surface.layer?.shadowColor = NSColor.black.cgColor
    surface.layer?.shadowOpacity = 0.32
    surface.layer?.shadowRadius = 7
    surface.layer?.shadowOffset = CGSize(width: 0, height: -2)
    addSubview(surface)

    material.material = .popover
    material.blendingMode = .behindWindow
    material.state = .active
    material.maskImage = NSImage(size: Self.size, flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()
      return true
    }
    surface.addSubview(material)
    paint.wantsLayer = true
    artwork.layer.frame = RecordingBarLayers.bounds
    paint.layer?.addSublayer(artwork.layer)
    surface.addSubview(paint)

    configure(cancelButton, title: "Cancel recording", action: #selector(cancel))
    configure(finishButton, title: "Finish recording", action: #selector(finish))
    clockHint.setAccessibilityElement(true)
    clockHint.setAccessibilityRole(.staticText)
    clockHint.setAccessibilityLabel("Elapsed recording time")
    surface.addSubview(clockHint)

    setAccessibilityRole(.group)
    setAccessibilityElement(true)
    displayTarget.view = self
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(applyAppearance),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
    )
    applyAppearance()
  }

  public required init?(coder: NSCoder) { nil }

  deinit {
    displayLink?.invalidate()
    clockTimer?.invalidate()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }

  public override var intrinsicContentSize: NSSize { Self.size }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    displayLink?.invalidate()
    displayLink = nil
    if window != nil {
      let link = displayLink(target: displayTarget, selector: #selector(DisplayTarget.tick(_:)))
      link.add(to: .main, forMode: .common)
      displayLink = link
      configureRefreshRate()
    }
    applyAppearance()
    scheduleClock()
  }

  public override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    configureRefreshRate()
    applyAppearance()
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyAppearance()
  }

  public func setState(_ state: RecordingBarState) {
    guard state != model.state else { return }
    model.setState(state, at: CACurrentMediaTime())
    if state != .hidden && !presented {
      presented = true
      onPresentationChange?(true)
    }
    setAccessibilityLabel(state.accessibilityLabel)
    scheduleClock()
    update()
  }

  public func receiveLevel(_ level: Float) {
    guard model.state == .recording else { return }
    let now = CACurrentMediaTime()
    let audible = level.isFinite && level > RecordingBarModel.levelGate
    if audible, displayLink?.isPaused == true {
      // Start the attack at this input sample after a stretch without frame callbacks.
      model.advance(to: now)
    }
    model.receiveLevel(level, at: now)
    if audible { displayLink?.isPaused = false }
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    if !cancelButton.isHidden, cancelButton.frame.contains(local) { return cancelButton }
    if !finishButton.isHidden, finishButton.frame.contains(local) { return finishButton }
    return nil
  }

  fileprivate func update() {
    model.advance(to: CACurrentMediaTime())
    let geometry = RecordingBarLayers.geometry(model)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    surface.layer?.transform = CATransform3DScale(
      CATransform3DMakeTranslation(0, geometry.lift, 0), geometry.x, geometry.y, 1
    )
    surface.layer?.opacity = Float(model.opacity)
    artwork.update(model)
    CATransaction.commit()
    let controlProgress = model.progress(.recording) + model.progress(.paused)
    let controlsVisible = model.state.hasRecordingControls
      && model.opacity >= 0.92 && controlProgress >= 0.86
    cancelButton.isHidden = !controlsVisible
    finishButton.isHidden = !controlsVisible
    clockHint.isHidden = !controlsVisible
    displayLink?.isPaused = !model.needsFrames
    if model.state == .hidden, model.opacity == 0, presented {
      presented = false
      onPresentationChange?(false)
    }
  }

  @objc private func applyAppearance() {
    let workspace = NSWorkspace.shared
    model.reduceMotion = workspace.accessibilityDisplayShouldReduceMotion
    let opaque = workspace.accessibilityDisplayShouldReduceTransparency
    let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    material.isHidden = opaque
    artwork.applyAppearance(dark: dark, opaque: opaque, scale: window?.backingScaleFactor ?? 2)
    update()
  }

  private func configureRefreshRate() {
    let maximum = Float(window?.screen?.maximumFramesPerSecond ?? 120)
    displayLink?.preferredFrameRateRange = CAFrameRateRange(
      minimum: min(60, maximum), maximum: maximum, preferred: maximum
    )
  }

  fileprivate func scheduleClock() {
    clockTimer?.invalidate()
    clockTimer = nil
    let now = CACurrentMediaTime()
    let label = model.elapsedLabel(at: now)
    artwork.updateClock(label)
    clockHint.setAccessibilityValue(label)
    guard window != nil, model.state == .recording else { return }
    let elapsed = model.elapsed(at: now)
    let timer = Timer(
      timeInterval: max(0.02, floor(elapsed) + 1 - elapsed), target: displayTarget,
      selector: #selector(DisplayTarget.clockTick), userInfo: nil, repeats: false
    )
    timer.tolerance = 0.02
    RunLoop.main.add(timer, forMode: .common)
    clockTimer = timer
  }

  @objc private func cancel() { onCancel?() }
  @objc private func finish() { onFinish?() }

  private func configure(_ button: HitButton, title: String, action: Selector) {
    button.title = ""
    button.isBordered = false
    button.focusRingType = .exterior
    button.isHidden = true
    button.target = self
    button.action = action
    button.toolTip = title
    button.setAccessibilityLabel(title)
    button.onHover = { [weak self] in
      guard let self else { return }
      self.artwork.setHover(cancel: self.cancelButton.hovered, finish: self.finishButton.hovered)
    }
    surface.addSubview(button)
  }
}

@MainActor
private final class DisplayTarget: NSObject {
  weak var view: RecordingBarView?

  @objc func tick(_ link: CADisplayLink) { view?.update() }
  @objc func clockTick() { view?.scheduleClock() }
}

@MainActor
private final class HitButton: NSButton {
  private var area: NSTrackingArea?
  private(set) var hovered = false
  var onHover: (() -> Void)?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area { removeTrackingArea(area) }
    let next = NSTrackingArea(
      rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
      owner: self, userInfo: nil
    )
    addTrackingArea(next)
    area = next
  }

  override func mouseEntered(with event: NSEvent) {
    hovered = true
    onHover?()
  }

  override func mouseExited(with event: NSEvent) {
    hovered = false
    onHover?()
  }

  override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 3, dy: 4) }

  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 7, yRadius: 7).fill()
  }
}

private extension RecordingBarState {
  var accessibilityLabel: String {
    switch self {
    case .hidden: "Dictation"
    case .recording: "Recording dictation"
    case .paused: "Dictation paused"
    case .processing: "Finishing dictation"
    case .done: "Dictation complete"
    case .error: "Dictation couldn’t finish"
    case .cancelled: "Dictation cancelled"
    }
  }
}
