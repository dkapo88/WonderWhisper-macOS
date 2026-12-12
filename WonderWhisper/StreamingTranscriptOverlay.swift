import AppKit
import Combine

/// A floating overlay that displays live streaming transcript text.
/// Black background with white text, positioned at top center of screen.
/// Used for Soniox real-time transcription preview.
@MainActor
final class StreamingTranscriptOverlay {
  private let window: NSWindow
  private let contentView: TranscriptContentView
  private var cancellables: Set<AnyCancellable> = []
  private weak var vm: DictationViewModel?

  // Track visibility state
  private var isVisible: Bool = false
  // Auto-dismiss for an error flash; cancelled if a newer error arrives.
  private var errorDismissTask: Task<Void, Never>?

  init(viewModel: DictationViewModel) {
    self.vm = viewModel

    // Create content view
    contentView = TranscriptContentView()

    // Create window
    let size = NSSize(width: 400, height: 80)
    let rect = NSRect(origin: .zero, size: size)
    let w = NSPanel(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
    w.isOpaque = false
    w.backgroundColor = .clear
    w.level = .statusBar
    w.hasShadow = true
    w.hidesOnDeactivate = false
    w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    w.ignoresMouseEvents = true // Click-through
    w.contentView = contentView
    self.window = w

    // Start hidden and off screen: the panel is ordered in only while it shows, so idle it
    // keeps no window-server surface or shadow on every Space.
    window.alphaValue = 0
    positionAtTopCenter()

    // Drive visibility and text directly from the view model, independent of any SwiftUI
    // view lifecycle. Previously these were `.onReceive` modifiers on ContentView, so the
    // overlay silently stopped showing whenever the main window was closed (while the
    // waveform, which self-subscribes like this, kept working). Single predicate so a
    // mid-session engine switch (or a non-live engine) also hides correctly.
    Self.bind(
      isRecording: viewModel.$isRecording,
      engine: viewModel.$simpleVoiceEngine,
      parakeetLive: viewModel.$parakeetLiveActive,
      previewText: viewModel.sonioxPreviewTextPublisher,
      dictationError: viewModel.$dictationError,
      visibility: { [weak self] shouldShow in
        guard let self else { return }
        if shouldShow { self.show() } else { self.hide() }
      },
      text: { [weak self] text in self?.updateText(text) },
      error: { [weak self] message in self?.flashError(message) }
    ).forEach { cancellables.insert($0) }

    // Reposition on screen changes (routed through cancellables so it is not leaked)
    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        guard let self else { return }
        Task { @MainActor in self.positionAtTopCenter() }
      }
      .store(in: &cancellables)
  }

  /// The overlay's subscriptions to the view model, split out so tests can check the wiring
  /// without creating the window (or setting `isRecording`, which arms the Escape tap).
  static func bind(
    isRecording: some Publisher<Bool, Never>,
    engine: some Publisher<SimpleVoiceEngine, Never>,
    parakeetLive: some Publisher<Bool, Never>,
    previewText: some Publisher<String, Never>,
    dictationError: some Publisher<String?, Never>,
    visibility: @escaping (Bool) -> Void,
    text: @escaping (String) -> Void,
    error: @escaping (String) -> Void
  ) -> [AnyCancellable] {
    [
      isRecording
        .combineLatest(engine, parakeetLive)
        .map(Self.isShown)
        .removeDuplicates()
        .sink(receiveValue: visibility),
      previewText.sink(receiveValue: text),
      // Failures must outlive the recording: the visibility predicate hides the overlay the
      // moment recording stops, which is exactly when an empty-transcript failure is found.
      dictationError.compactMap { $0 }.sink(receiveValue: error),
    ]
  }

  nonisolated static func isShown(_ on: Bool, _ engine: SimpleVoiceEngine, _ live: Bool) -> Bool {
    on && (engine.showsLiveTranscript || live)
  }

  /// Show the overlay with animation
  func show() {
    guard !isVisible else { return }
    isVisible = true
    // A new session supersedes any error still on screen from the previous one.
    errorDismissTask?.cancel()
    errorDismissTask = nil

    positionAtTopCenter()
    contentView.setText("")
    // The window keeps whatever height the previous session grew to, so without an
    // explicit reset the overlay reappears full-size before a single token arrives.
    resizeToFitContent(force: true)
    positionAtTopCenter()

    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0.25
      ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.34, 1.56, 0.64, 1)
      ctx.allowsImplicitAnimation = true
      window.animator().alphaValue = 1
    }
    window.orderFrontRegardless()
  }

  /// Hide the overlay with animation
  func hide() {
    guard isVisible else { return }
    isVisible = false

    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = 0.2
      ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
      ctx.allowsImplicitAnimation = true
      window.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      guard let self else { return }
      // Clear stale preview so it can't flash on the next session before the first token.
      self.contentView.setText("")
      // A show or error flash that began during the fade keeps the panel on screen.
      if !self.isVisible { self.window.orderOut(nil) }
    })
  }

  /// Show a failure message on its own, independent of the recording-visibility predicate,
  /// and dismiss it after a few seconds. Dictation failures are only discovered at stop, when
  /// the normal preview overlay is already hiding.
  func flashError(_ message: String) {
    errorDismissTask?.cancel()
    isVisible = true
    positionAtTopCenter()
    contentView.setText("⚠︎ \(message)")
    resizeToFitContent(force: true)
    positionAtTopCenter()
    window.alphaValue = 1
    window.orderFrontRegardless()

    errorDismissTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  /// Update the displayed transcript text
  func updateText(_ text: String) {
    // Skip redundant work when the preview hasn't changed (provider can re-emit identical text).
    guard contentView.setText(text) else { return }

    resizeToFitContent()
  }

  /// Auto-resize based on content. Use animate:false for live token updates — animating a
  /// setFrame on every token is janky and O(n^2) over a sentence; reserve animation for show/hide.
  /// `force` bypasses the change threshold, which exists to avoid churn on every token
  /// but would otherwise leave a small stale height difference in place at show time.
  private func resizeToFitContent(force: Bool = false) {
    let newHeight = contentView.preferredHeight()
    guard force || abs(window.frame.height - newHeight) > 10 else { return }
    guard abs(window.frame.height - newHeight) > 0.5 else { return }
    var frame = window.frame
    let heightDiff = newHeight - frame.height
    frame.size.height = newHeight
    frame.origin.y -= heightDiff // Keep top position stable
    window.setFrame(frame, display: true, animate: false)
  }

  private func positionAtTopCenter() {
    guard let screen = OverlayScreenResolver.activeScreen() else { return }
    let vf = screen.visibleFrame
    let x = screen.frame.midX - window.frame.width / 2
    // Position below menu bar with some padding
    let y = vf.origin.y + vf.height - window.frame.height - 40
    window.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
  }
}

// MARK: - Content View

final class TranscriptContentView: NSView {
  private let textView: NSTextView
  private let scrollView: NSScrollView
  private var currentText: String = ""
  private var hasRendered = false

  // Built once; identical for every token render.
  private static let textAttributes: [NSAttributedString.Key: Any] = {
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.lineSpacing = 4
    paragraphStyle.alignment = .left
    return [
      .font: NSFont.systemFont(ofSize: 15, weight: .medium),
      .foregroundColor: NSColor.white,
      .paragraphStyle: paragraphStyle
    ]
  }()

  override init(frame frameRect: NSRect) {
    // Create scroll view for text
    scrollView = NSScrollView(frame: .zero)
    scrollView.hasVerticalScroller = false
    scrollView.hasHorizontalScroller = false
    scrollView.borderType = .noBorder
    scrollView.drawsBackground = false

    // Create text view
    textView = NSTextView(frame: .zero)
    textView.isEditable = false
    textView.isSelectable = false
    textView.drawsBackground = false
    textView.textContainerInset = NSSize(
      width: DesignTokens.Spacing.medium,
      height: DesignTokens.Spacing.small
    )
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.textContainer?.widthTracksTextView = true
    textView.textContainer?.lineFragmentPadding = 0

    scrollView.documentView = textView

    super.init(frame: frameRect)

    wantsLayer = true
    // Translucent enough to sit *on top of* the content rather than blanking it out,
    // while staying dark enough to keep white text legible over a bright background.
    layer?.backgroundColor = OverlayPalette.textBackdrop.cgColor
    layer?.cornerRadius = DesignTokens.Radius.panel
    layer?.cornerCurve = .continuous

    // Subtle border
    layer?.borderColor = OverlayPalette.textBackdropStroke.cgColor
    layer?.borderWidth = OverlayPalette.hairlineWidth

    addSubview(scrollView)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    scrollView.frame = bounds
  }

  /// Renders the text. Returns false (and does nothing) when the text is unchanged.
  @discardableResult
  func setText(_ text: String) -> Bool {
    guard !hasRendered || text != currentText else { return false }
    hasRendered = true
    currentText = text

    let displayText = text.isEmpty ? "Listening…" : text
    let attrString = NSAttributedString(string: displayText, attributes: Self.textAttributes)

    textView.textStorage?.setAttributedString(attrString)

    // Scroll to end
    textView.scrollToEndOfDocument(nil)
    return true
  }

  func preferredHeight() -> CGFloat {
    guard let layoutManager = textView.layoutManager,
          let textContainer = textView.textContainer else {
      return 80
    }

    layoutManager.ensureLayout(for: textContainer)
    let textHeight = layoutManager.usedRect(for: textContainer).height

    // Add padding and constrain
    let totalHeight = textHeight + DesignTokens.Spacing.small * 2 // inset top + bottom
    return min(max(60, totalHeight), 200) // Min 60, max 200
  }
}
