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

  convenience init(viewModel: DictationViewModel) {
    self.init()
    vm = viewModel
    // Delivered on the next main-queue turn so showing the bar never runs inside the
    // hotkey's start path (the published values fire before they are stored).
    viewModel.$isRecording
      .combineLatest(viewModel.$status)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] isRecording, status in
        self?.update(isRecording: isRecording, status: status)
      }
      .store(in: &cancellables)

    // Every dictation saves a history entry; an empty output means nothing was pasted.
    viewModel.history.$entries
      .map(\.first)
      .removeDuplicates { $0?.id == $1?.id }
      .dropFirst()
      .compactMap { $0 }
      .receive(on: DispatchQueue.main)
      .sink { [weak self] entry in
        guard let self else { return }
        let hasText = !entry.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.apply(self.mapper.dictationSaved(hasText: hasText))
      }
      .store(in: &cancellables)

    viewModel.dictationCancelled
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in
        guard let self else { return }
        self.apply(self.mapper.cancel())
      }
      .store(in: &cancellables)

    viewModel.$audioLevel
      .sink { [weak self] level in self?.barView.setLevel(level) }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        Task { @MainActor in self?.positionAtTopCenter() }
      }
      .store(in: &cancellables)
  }

  private var shownState: RecordingBarState = .hidden

  func update(isRecording: Bool, status: String) {
    apply(mapper.update(isRecording: isRecording, status: status))
    guard mapper.isWaitingForSave, mapper.state == .processing else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self else { return }
      self.apply(self.mapper.saveTimedOut())
    }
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
