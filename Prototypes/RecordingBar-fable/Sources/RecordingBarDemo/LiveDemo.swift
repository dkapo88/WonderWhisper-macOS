import AppKit
import RecordingBar

/// The live window: the real view, the real blur, driven by synthetic audio.
/// Nothing here touches the microphone.
@MainActor
final class LiveDemo: NSObject, NSApplicationDelegate {
  private var window: NSWindow?
  private let stage = NSImageView()
  private let bar = RecordingBarView()
  private var overlay: RecordingBarOverlay?
  private let stats = NSTextField(labelWithString: "")
  private let levelSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
  private let speechBox = NSButton(checkboxWithTitle: "Synthetic speech", target: nil, action: nil)
  private let floatBox = NSButton(checkboxWithTitle: "Also float over the desktop (top centre)", target: nil, action: nil)
  private let motionBox = NSButton(checkboxWithTitle: "Reduce Motion", target: nil, action: nil)
  private let transparencyBox = NSButton(checkboxWithTitle: "Reduce Transparency", target: nil, action: nil)
  private let wallpaperMenu = NSPopUpButton()
  private let lookMenu = NSPopUpButton()

  private var meter: Timer?
  private var clock = 0.0
  private var script: DemoDriver.Script?
  private var scriptSpeech: SyntheticSpeech?
  private var scriptTime = 0.0
  private var scriptIndex = 0
  private let loopSpeech: SyntheticSpeech = {
    var phrases: [SyntheticSpeech.Phrase] = []
    var start = 0.3
    for (index, loud) in [0.46, 0.5, 0.11, 0.98, 0.5, 0.42, 0.12, 0.55].enumerated() {
      let length = loud > 0.9 ? 0.9 : 2.4
      phrases.append(.init(start: start, duration: length, loudness: loud, pace: index % 2 == 0 ? 1 : 1.12))
      start += length + 0.9
    }
    return SyntheticSpeech(phrases: phrases)
  }()
  private let loopLength = 24.0
  private var frames = 0
  private var work = 0.0
  private var lastCPU = 0.0
  private var lastStats = CACurrentMediaTime()
  private var pendingWork: DispatchWorkItem?

  static func run() {
    let app = NSApplication.shared
    let delegate = LiveDemo()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let stageSize = CGSize(width: 720, height: 250)
    stage.frame = CGRect(origin: .zero, size: stageSize)
    stage.imageScaling = .scaleAxesIndependently
    stage.wantsLayer = true
    setWallpaper(.neutral)

    let canvas = RecordingBarMetrics.canvasSize
    let pillTop = stageSize.height - Backdrop.menuBarHeight - CGFloat(RecordingBarMetrics.topGap)
    bar.frame = CGRect(
      x: (stageSize.width - canvas.width) / 2,
      y: pillTop - (canvas.height - CGFloat(RecordingBarMetrics.padding)),
      width: canvas.width, height: canvas.height
    )
    bar.blursWithinWindow = true
    stage.addSubview(bar)
    wire(bar)
    bar.onFrame = { [weak self] seconds in
      self?.frames += 1
      self?.work += seconds
    }

    func button(_ title: String, _ action: Selector) -> NSButton {
      let b = NSButton(title: title, target: self, action: action)
      b.bezelStyle = .rounded
      return b
    }
    let states = NSStackView(views: [
      button("Record", #selector(record)), button("Finish", #selector(finish)),
      button("Done", #selector(done)), button("Error", #selector(fail)),
      button("Cancel", #selector(cancel)), button("Hide", #selector(hide)),
      button("Play full script", #selector(playScript))
    ])
    states.spacing = 8

    speechBox.state = .on
    levelSlider.controlSize = .small
    levelSlider.widthAnchor.constraint(equalToConstant: 150).isActive = true
    for backdrop in Backdrop.allCases { wallpaperMenu.addItem(withTitle: backdrop.rawValue.capitalized) }
    wallpaperMenu.target = self
    wallpaperMenu.action = #selector(wallpaperChanged)
    for title in ["System", "Dark", "Light"] { lookMenu.addItem(withTitle: title) }
    lookMenu.target = self
    lookMenu.action = #selector(environmentChanged)
    for box in [motionBox, transparencyBox] {
      box.target = self
      box.action = #selector(environmentChanged)
    }
    floatBox.target = self
    floatBox.action = #selector(floatChanged)

    let audio = NSStackView(views: [
      speechBox, NSTextField(labelWithString: "or level"), levelSlider,
      NSTextField(labelWithString: "Wallpaper"), wallpaperMenu,
      NSTextField(labelWithString: "Look"), lookMenu
    ])
    audio.spacing = 8
    let access = NSStackView(views: [motionBox, transparencyBox, floatBox])
    access.spacing = 14
    stats.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    stats.textColor = .secondaryLabelColor
    let hint = NSTextField(labelWithString: "Hover the bar for Cancel and Finish. Audio is synthetic; the microphone is never used.")
    hint.font = .systemFont(ofSize: 11)
    hint.textColor = .secondaryLabelColor

    let column = NSStackView(views: [stage, states, audio, access, hint, stats])
    column.orientation = .vertical
    column.alignment = .leading
    column.spacing = 10
    column.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 14, right: 0)
    for view in [states, audio, access, hint, stats] {
      view.translatesAutoresizingMaskIntoConstraints = false
      view.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16).isActive = true
    }
    stage.translatesAutoresizingMaskIntoConstraints = false
    stage.widthAnchor.constraint(equalToConstant: stageSize.width).isActive = true
    stage.heightAnchor.constraint(equalToConstant: stageSize.height).isActive = true

    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: stageSize.width, height: 420),
      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false
    )
    window.title = "Recording bar"
    window.contentView = column
    window.acceptsMouseMovedEvents = true
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    self.window = window

    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.meterTick() }
    }
    RunLoop.main.add(timer, forMode: .common)
    meter = timer
    lastCPU = Self.cpuSeconds()
    record()
  }

  // MARK: - Driving

  private func wire(_ view: RecordingBarView) {
    view.onFinish = { [weak self] in self?.finish() }
    view.onCancel = { [weak self] in self?.cancel() }
  }

  private func apply(_ state: RecordingBarState) {
    bar.setState(state)
    overlay?.setState(state)
  }

  private func stopScript() {
    script = nil
    pendingWork?.cancel()
    pendingWork = nil
  }

  @objc private func record() {
    stopScript()
    apply(.recording)
  }

  @objc private func finish() {
    stopScript()
    apply(.processing)
    // What the app would do: transcribe, then report the outcome.
    let work = DispatchWorkItem { [weak self] in self?.apply(.done) }
    pendingWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
  }

  @objc private func done() {
    stopScript()
    apply(.done)
  }

  @objc private func fail() {
    stopScript()
    apply(.error(message: "No connection"))
  }

  @objc private func cancel() {
    stopScript()
    apply(.cancelled)
  }

  @objc private func hide() {
    stopScript()
    apply(.hidden)
  }

  @objc private func playScript() {
    stopScript()
    apply(.hidden)
    let hero = DemoDriver.Script.hero()
    script = hero
    scriptSpeech = SyntheticSpeech(phrases: hero.phrases)
    scriptTime = 0
    scriptIndex = 0
  }

  private func meterTick() {
    clock += 1.0 / 30
    var level: Float = 0
    if let script, let scriptSpeech {
      scriptTime += 1.0 / 30
      while scriptIndex < script.events.count, script.events[scriptIndex].time <= scriptTime {
        switch script.events[scriptIndex].action {
        case .state(let state): apply(state)
        case .click(.finish): apply(.processing)
        case .click(.cancel): apply(.cancelled)
        case .caption: break
        }
        scriptIndex += 1
      }
      level = scriptSpeech.meter(at: scriptTime)
      if scriptTime > script.duration { self.script = nil }
    } else if speechBox.state == .on {
      level = loopSpeech.meter(at: clock.truncatingRemainder(dividingBy: loopLength))
    } else {
      level = Float(levelSlider.doubleValue)
    }
    bar.setLevel(level)
    overlay?.setLevel(level)
    updateStats()
  }

  // MARK: - Options

  private func setWallpaper(_ backdrop: Backdrop) {
    let size = stage.frame.size
    let scale = NSScreen.main?.backingScaleFactor ?? 2
    stage.image = NSImage(cgImage: backdrop.image(size: size, scale: scale), size: size)
  }

  @objc private func wallpaperChanged() {
    setWallpaper(Backdrop.allCases[max(0, wallpaperMenu.indexOfSelectedItem)])
  }

  @objc private func environmentChanged() {
    let look: RecordingBarAppearance? = [nil, .dark, .light][max(0, lookMenu.indexOfSelectedItem)]
    for view in [bar, overlay?.view].compactMap({ $0 }) {
      view.appearanceOverride = look
      view.reduceMotionOverride = motionBox.state == .on ? true : nil
      view.reduceTransparencyOverride = transparencyBox.state == .on ? true : nil
    }
  }

  @objc private func floatChanged() {
    if floatBox.state == .on {
      let floating = RecordingBarOverlay()
      wire(floating.view)
      overlay = floating
      environmentChanged()
      floating.setState(bar.model.state)
    } else {
      overlay?.setState(.hidden)
      overlay = nil
    }
  }

  // MARK: - Stats

  private static func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
      + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
  }

  private func updateStats() {
    let now = CACurrentMediaTime()
    let span = now - lastStats
    guard span >= 1 else { return }
    let cpu = Self.cpuSeconds()
    let percent = (cpu - lastCPU) / span * 100
    let rate = Double(frames) / span
    let each = frames > 0 ? work / Double(frames) * 1000 : 0
    stats.stringValue = String(
      format: "%@  ·  %.0f frames/s  ·  %.2f ms of work per frame  ·  %.1f%% of one core (whole demo, incl. the 30 Hz meter)",
      bar.model.phase.rawValue, rate, each, percent
    )
    frames = 0
    work = 0
    lastCPU = cpu
    lastStats = now
  }
}
