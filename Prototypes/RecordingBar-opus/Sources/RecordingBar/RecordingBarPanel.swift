import AppKit
import Combine

/// Drop-in replacement for today's `WaveformOverlayController`: same inputs (a level stream
/// and a state), same placement (top-centre, just under the menu bar), same click-through
/// panel. The app maps `isRecording`/`status`/`dictationError` to `RecordingBarState`.
@MainActor
public final class RecordingBarPanel {
  public let view: RecordingBarView
  private let window: NSPanel
  private var cancellables: Set<AnyCancellable> = []
  /// Gap between the menu bar and the capsule's top edge (today's bar uses 6).
  public static let topGap: CGFloat = 6

  public init(
    levels: AnyPublisher<Float, Never>,
    state: AnyPublisher<RecordingBarState, Never>,
    onCancel: @escaping () -> Void,
    onStop: @escaping () -> Void,
    screen: @escaping () -> NSScreen? = { NSScreen.main }
  ) {
    let model = RecordingBarModel()
    view = RecordingBarView(model: model)
    let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    panel.becomesKeyOnlyIfNeeded = true
    panel.contentView = view
    window = panel
    view.onCancel = onCancel
    view.onStop = onStop

    levels
      .receive(on: DispatchQueue.main)
      .sink { [weak self] level in self?.view.setLevel(level) }
      .store(in: &cancellables)

    state
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] next in
        guard let self else { return }
        if next != .hidden {
          self.position(on: screen())
          self.window.orderFrontRegardless()
        }
        self.view.setState(next)
      }
      .store(in: &cancellables)

    // The model dismisses itself after done/error/cancel; order out once fully faded.
    model.onStateChange = { [weak self] next in
      guard next == .hidden else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
        guard let self, self.view.model.state == .hidden else { return }
        self.window.orderOut(nil)
      }
    }

    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in self?.position(on: screen()) }
      .store(in: &cancellables)
  }

  public func position(on screen: NSScreen?) {
    guard let screen else { return }
    let visible = screen.visibleFrame
    let size = window.frame.size
    let x = screen.frame.midX - size.width / 2
    // Capsule top = view.anchor.y below the window's top edge.
    let top = visible.maxY - Self.topGap + view.anchor.y
    window.setFrameOrigin(NSPoint(x: x.rounded(), y: (top - size.height).rounded()))
  }
}
