import AppKit
import Combine

/// The floating dictation bar: top centre of the active screen, just under the menu bar,
/// on every Space. It follows the view model's recording state, status and audio level,
/// stays up through transcribing to show the outcome, and orders out once it has faded.
@MainActor
final class RecordingBarOverlayController {
  private let panel: NSPanel
  let barView = RecordingBarView()
  private var mapper = RecordingBarStateMapper()
  private var cancellables: Set<AnyCancellable> = []
  private weak var vm: DictationViewModel?
  /// Brings the panel on screen; tests count calls instead.
  private let orderFront: (NSPanel) -> Void

  init(orderFront: @escaping (NSPanel) -> Void = { $0.orderFrontRegardless() }) {
    self.orderFront = orderFront
    let rect = NSRect(origin: .zero, size: RecordingBarMetrics.canvasSize)
    let panel = NSPanel(
      contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false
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
    panel.ignoresMouseEvents = true
    panel.contentView = barView
    self.panel = panel

    barView.onCancel = { [weak self] in self?.vm?.cancel() }
    barView.onFinish = { [weak self] in self?.vm?.finish() }
    barView.onDidHide = { [weak self] in self?.panel.orderOut(nil) }
  }

  convenience init(
    viewModel: DictationViewModel,
    orderFront: @escaping (NSPanel) -> Void = { $0.orderFrontRegardless() }
  ) {
    self.init(orderFront: orderFront)
    vm = viewModel
    // Delivered on the next main-queue turn so showing the bar never runs inside the
    // hotkey's start path.
    viewModel.isRecordingPublisher
      .combineLatest(viewModel.statusPublisher)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] isRecording, status in
        self?.update(isRecording: isRecording, status: status)
      }
      .store(in: &cancellables)

    // Sent before the controller returns to Idle, so the tick is decided by then.
    viewModel.dictationInserted
      .sink { [weak self] in self?.mapper.dictationInserted() }
      .store(in: &cancellables)

    viewModel.dictationCancelled
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in
        guard let self else { return }
        self.apply(self.mapper.cancel())
      }
      .store(in: &cancellables)

    viewModel.audioLevelPublisher
      .sink { [weak self] level in self?.barView.setLevel(level) }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        Task { @MainActor in self?.positionAtTopCenter() }
      }
      .store(in: &cancellables)
  }

  private var shownState: RecordingBarState = .hidden

  func update(isRecording: Bool, status: String, now: TimeInterval = DictationClock.now()) {
    apply(mapper.update(isRecording: isRecording, status: status, now: now))
  }

  private func apply(_ state: RecordingBarState) {
    guard state != shownState else { return }
    shownState = state
    // Every new recording follows the frontmost window's screen, as the old overlay did; any
    // other drawn state (a late error after the bar has hidden) brings the panel back too.
    if state == .recording || (state != .hidden && !panel.isVisible) { positionAtTopCenter() }
    if state != .hidden, !panel.isVisible { orderFront(panel) }
    // Only Cancel and Finish take clicks, and only while recording; the panel is
    // click-through for the rest of its life (transcribing, outcome, fade).
    panel.ignoresMouseEvents = state != .recording
    if state != .recording {
      // With clicks off the pointer can leave unseen; a stale hover would keep the
      // controls (and the display link) up into the next recording.
      barView.model.hover = .none
      barView.model.pressed = nil
    }
    barView.setState(state)
  }

  private func positionAtTopCenter() {
    guard let screen = OverlayScreenResolver.activeScreen() else { return }
    let visible = screen.visibleFrame
    let size = panel.frame.size
    let x = screen.frame.midX - size.width / 2
    // The panel has transparent room around the pill for its shadow, so offset by that
    // padding to keep the pill itself just under the menu bar.
    let y = visible.maxY - size.height + RecordingBarMetrics.padding - RecordingBarMetrics.topGap
    panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
  }
}
