import AppKit
import Combine

/// Drop-in AppKit floating panel controller designed to replace `WaveformOverlayController`
/// in WonderWhisper using the exact same inputs (audio level stream + lifecycle state + cancel/finish actions).
@MainActor
public final class RecordingBarOverlayController {
    public enum PlacementEdge: Sendable {
        case topCenter
        case bottomCenter
    }

    public let model: RecordingBarModel
    public let barView: RecordingBarView
    private let panel: NSPanel
    private var dismissTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    public var placementEdge: PlacementEdge = .topCenter {
        didSet { positionPanel() }
    }

    public var onCancel: (() -> Void)? {
        didSet { barView.onCancel = onCancel }
    }

    public var onFinish: (() -> Void)? {
        didSet { barView.onFinish = onFinish }
    }

    public init(
        model: RecordingBarModel = RecordingBarModel(),
        placementEdge: PlacementEdge = .topCenter
    ) {
        self.model = model
        self.placementEdge = placementEdge
        self.barView = RecordingBarView(model: model)

        let size = NSSize(width: RecordingBarMetrics.hostWidth, height: RecordingBarMetrics.hostHeight)
        let rect = NSRect(origin: .zero, size: size)
        let panel = NSPanel(
            contentRect: rect,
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
        panel.ignoresMouseEvents = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        barView.frame = rect
        panel.contentView = barView
        self.panel = panel

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.positionPanel()
                }
            }
            .store(in: &cancellables)
    }

    /// Drop-in audio meter feed (`0...1`), identical to `DictationViewModel.$audioLevel`.
    public func setAudioLevel(_ level: Float) {
        model.pushAudioLevel(Double(level))
        barView.wakeIfNeeded()
    }

    /// Optional FFT spectrum feed for future audio pipelines.
    public func setAudioSpectrum(_ bands: [Double]) {
        model.pushAudioSpectrum(bands)
        barView.wakeIfNeeded()
    }

    /// Interruptible state transition — calling this mid-animation smoothly redirects all springs.
    public func setState(_ state: RecordingBarState, mode: RecordingBarMode? = nil) {
        dismissTask?.cancel()
        dismissTask = nil

        model.transition(to: state, mode: mode)

        switch state {
        case .hidden:
            barView.stopDisplayLink()
            panel.orderOut(nil)
        case .dismissing:
            barView.wakeIfNeeded()
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(340))
                guard !Task.isCancelled, let self, self.model.state == .dismissing else { return }
                self.model.transition(to: .hidden)
                self.barView.stopDisplayLink()
                self.panel.orderOut(nil)
            }
        default:
            positionPanel()
            panel.orderFrontRegardless()
            barView.wakeIfNeeded()
        }
    }

    private func positionPanel() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        let x = screen.frame.midX - panel.frame.width * 0.5
        let y: CGFloat
        switch placementEdge {
        case .topCenter:
            // Matches WaveformOverlayController's exact 6 pt inset beneath the menu bar.
            y = vf.origin.y + vf.height - panel.frame.height + RecordingBarMetrics.shadowPadding - 6
        case .bottomCenter:
            y = vf.origin.y - RecordingBarMetrics.shadowPadding + 14
        }
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }
}
