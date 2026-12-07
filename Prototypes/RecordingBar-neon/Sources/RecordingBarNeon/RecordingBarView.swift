import AppKit
import QuartzCore

/// Native AppKit host view for the Acoustic Filament Recording Bar.
///
/// Features:
/// - Adaptive macOS vibrancy (`NSVisualEffectView` masked to the live spring capsule when
///   Reduce Transparency is off; crisp opaque surface when Reduce Transparency is on).
/// - `CADisplayLink` synchronized with display refresh (60 Hz / 120 Hz ProMotion), automatically
///   throttling to low cadence during silent listening and pausing when hidden (near-zero idle CPU).
/// - Click-through everywhere except the interactive Cancel / Finish controls and hover region.
/// - Full VoiceOver accessibility elements for Cancel, Finish, and live dictation status.
@MainActor
public final class RecordingBarView: NSView {
    public let model: RecordingBarModel
    public let renderer = RecordingBarRenderer()

    public var onCancel: (() -> Void)?
    public var onFinish: (() -> Void)?

    /// Optional appearance override (used by demos/previews). When `nil`, tracks live macOS system settings.
    public var appearanceOverride: RecordingBarAppearance? {
        didSet {
            syncSystemAppearance()
            requestRedraw()
        }
    }

    private var displayLink: CADisplayLink?
    private var lastTickTime: CFTimeInterval = 0
    private var accumulatedThrottleTime: CFTimeInterval = 0
    private var trackingArea: NSTrackingArea?
    private var cachedFrames = RecordingBarRenderer.ButtonFrames()

    // Native macOS behind-window vibrancy masked via a 9-slice capsule maskImage (avoids rectangular ghosting).
    private let vibrancyView: NSVisualEffectView = {
        let v = NSVisualEffectView(frame: .zero)
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.isEmphasized = false
        v.maskImage = RecordingBarView.makeCapsuleMaskImage(diameter: RecordingBarMetrics.restingHeight)
        return v
    }()

    private static func makeCapsuleMaskImage(diameter: CGFloat) -> NSImage {
        let r = diameter * 0.5
        let size = NSSize(width: diameter + 2, height: diameter)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    // Accessibility proxy elements for interactive controls
    private lazy var cancelAXElement: NSAccessibilityElement = {
        let el = NSAccessibilityElement.element(
            withRole: .button,
            frame: .zero,
            label: "Cancel recording",
            parent: self
        ) as! NSAccessibilityElement
        return el
    }()

    private lazy var finishAXElement: NSAccessibilityElement = {
        let el = NSAccessibilityElement.element(
            withRole: .button,
            frame: .zero,
            label: "Finish recording",
            parent: self
        ) as! NSAccessibilityElement
        return el
    }()

    private final class CanvasOverlayView: NSView {
        var drawHandler: ((CGContext, CGRect) -> Void)?
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            drawHandler?(ctx, bounds)
        }
    }

    private let canvasView = CanvasOverlayView()

    public init(model: RecordingBarModel = RecordingBarModel()) {
        self.model = model
        super.init(frame: CGRect(x: 0, y: 0, width: RecordingBarMetrics.hostWidth, height: RecordingBarMetrics.hostHeight))
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(vibrancyView)
        canvasView.frame = bounds
        canvasView.autoresizingMask = [.width, .height]
        canvasView.wantsLayer = true
        canvasView.layer?.isOpaque = false
        canvasView.layer?.backgroundColor = NSColor.clear.cgColor
        canvasView.drawHandler = { [weak self] ctx, rect in
            guard let self else { return }
            // Live NSView uses GPU CALayer.shadowPath on the host layer (0 ms CPU); skip software shadow blit.
            self.renderer.draw(in: ctx, bounds: rect, model: self.model, drawGlassBody: true, drawShadow: false)
            self.updateAccessibilityFrames()
        }
        addSubview(canvasView)
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = NSSize(width: 0, height: -5)
        layer?.shadowRadius = 12
        syncSystemAppearance()
        observeAccessibilityChanges()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { false }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncSystemAppearance()
        requestRedraw()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
            canvasView.layer?.contentsScale = scale
        }
        syncSystemAppearance()
    }

    public func requestRedraw() {
        let prevPill = cachedFrames.pillFrame
        cachedFrames = renderer.layoutFrames(for: model, in: bounds)
        syncVibrancyBacking()
        let union = prevPill.isEmpty ? bounds : prevPill.union(cachedFrames.pillFrame).insetBy(dx: -32, dy: -32)
        canvasView.setNeedsDisplay(union)
    }

    // MARK: - Display Link Lifecycle

    public func startDisplayLink() {
        guard displayLink == nil else { return }
        lastTickTime = 0
        accumulatedThrottleTime = 0
        let link = displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    public func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTickTime = 0
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTickTime == 0 ? (1.0 / 60.0) : min(0.05, max(0.001, now - lastTickTime))
        lastTickTime = now

        let targetFPS = model.preferredFrameRate
        if targetFPS == 0 {
            stopDisplayLink()
            return
        }

        // Power optimization: throttle redraw cadence during settled silence/idle states.
        if targetFPS < 60 {
            accumulatedThrottleTime += dt
            let minInterval = 1.0 / Double(targetFPS)
            if accumulatedThrottleTime < minInterval {
                return
            }
            let stepDT = accumulatedThrottleTime
            accumulatedThrottleTime = 0
            model.step(dt: stepDT)
        } else {
            accumulatedThrottleTime = 0
            model.step(dt: dt)
        }

        requestRedraw()
    }

    /// Ensures the display link wakes up whenever a state change or audio input arrives.
    public func wakeIfNeeded() {
        if model.state != .hidden && displayLink == nil {
            startDisplayLink()
        }
        requestRedraw()
    }

    // MARK: - Drawing

    private func syncVibrancyBacking() {
        let opacity = Float(max(0, min(1, model.opacitySpring.value)))
        let pill = cachedFrames.pillFrame
        let shadowAlpha: Float = model.appearance.colorScheme == .dark ? 0.34 : 0.18
        layer?.shadowOpacity = opacity * shadowAlpha
        if opacity > 0.01 && pill.width > 1 && pill.height > 1 {
            layer?.shadowPath = CGPath(
                roundedRect: pill,
                cornerWidth: pill.height * 0.5,
                cornerHeight: pill.height * 0.5,
                transform: nil
            )
        } else {
            layer?.shadowPath = nil
        }

        let shouldShowVibrancy = !model.appearance.reduceTransparency
            && model.opacitySpring.value > 0.04
            && abs(model.scaleSpring.value - 1.0) < 0.04
            && abs(model.heightSpring.value - Double(RecordingBarMetrics.restingHeight)) < 1.5
        vibrancyView.isHidden = !shouldShowVibrancy
        if shouldShowVibrancy {
            vibrancyView.frame = pill
            vibrancyView.alphaValue = CGFloat(opacity)
            vibrancyView.material = model.appearance.colorScheme == .dark ? .hudWindow : .popover
        }
    }

    // MARK: - Pointer Interaction (Click-Through Outside Capsule)

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let frames = renderer.layoutFrames(for: model, in: bounds)
        // Stay click-through outside the pill so users can click underlying apps effortlessly.
        if frames.pillFrame.insetBy(dx: -4, dy: -4).contains(local) && model.opacitySpring.value > 0.1 {
            return self
        }
        return nil
    }

    public override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        model.interaction.isBarHovered = false
        model.interaction.isCancelHovered = false
        model.interaction.isFinishHovered = false
        wakeIfNeeded()
    }

    public override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let frames = renderer.layoutFrames(for: model, in: bounds)
        if canClickCancel && frames.cancelFrame.insetBy(dx: -3, dy: -3).contains(p) {
            model.interaction.isCancelPressed = true
        } else if canClickFinish && frames.finishFrame.insetBy(dx: -3, dy: -3).contains(p) {
            model.interaction.isFinishPressed = true
        }
        wakeIfNeeded()
    }

    public override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let frames = renderer.layoutFrames(for: model, in: bounds)
        let wasCancel = model.interaction.isCancelPressed
        let wasFinish = model.interaction.isFinishPressed
        model.interaction.isCancelPressed = false
        model.interaction.isFinishPressed = false

        if wasCancel && canClickCancel && frames.cancelFrame.insetBy(dx: -4, dy: -4).contains(p) {
            onCancel?()
        } else if wasFinish && canClickFinish && frames.finishFrame.insetBy(dx: -4, dy: -4).contains(p) {
            onFinish?()
        }
        wakeIfNeeded()
    }

    private var canClickCancel: Bool {
        model.state.showsCaptureControls || model.state.showsCancelOnly
    }

    private var canClickFinish: Bool {
        model.state.showsCaptureControls
    }

    private func updateHover(at local: NSPoint) {
        let frames = renderer.layoutFrames(for: model, in: bounds)
        let overPill = frames.pillFrame.insetBy(dx: -4, dy: -4).contains(local)
        model.interaction.isBarHovered = overPill
        model.interaction.isCancelHovered = canClickCancel && frames.cancelFrame.insetBy(dx: -2, dy: -2).contains(local)
        model.interaction.isFinishHovered = canClickFinish && frames.finishFrame.insetBy(dx: -2, dy: -2).contains(local)
        wakeIfNeeded()
    }

    // MARK: - Accessibility & System Settings

    public override func accessibilityChildren() -> [Any]? {
        var elements: [NSAccessibilityElement] = []
        if canClickCancel { elements.append(cancelAXElement) }
        if canClickFinish { elements.append(finishAXElement) }
        return elements
    }

    public override func accessibilityLabel() -> String? {
        switch model.state {
        case .hidden: return nil
        case .appearing, .listening: return "Dictation listening, \(model.mode.displayLabel)"
        case .speaking: return "Dictation recording, \(model.formattedElapsedTime)"
        case .paused: return "Dictation paused"
        case .processing(let label): return label
        case .done(let label): return "Dictation \(label)"
        case .error(let msg): return "Dictation error: \(msg)"
        case .cancelled: return "Dictation cancelled"
        case .dismissing: return nil
        }
    }

    private func updateAccessibilityFrames() {
        guard let window else { return }
        let cancelInWindow = convert(cachedFrames.cancelFrame, to: nil)
        cancelAXElement.setAccessibilityFrame(window.convertToScreen(cancelInWindow))
        let finishInWindow = convert(cachedFrames.finishFrame, to: nil)
        finishAXElement.setAccessibilityFrame(window.convertToScreen(finishInWindow))
    }

    private func observeAccessibilityChanges() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSystemAppearance()
                self?.requestRedraw()
            }
        }
    }

    private func syncSystemAppearance() {
        if let override = appearanceOverride {
            model.appearance = override
            return
        }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        model.appearance = RecordingBarAppearance(
            colorScheme: isDark ? .dark : .light,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
    }
}
