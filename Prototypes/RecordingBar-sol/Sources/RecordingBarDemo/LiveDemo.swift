import AppKit
import QuartzCore
import SolRecordingBar

@MainActor
final class LiveDemo: NSObject, NSApplicationDelegate {
  private let bar = RecordingBarView()
  private var panel: NSPanel?
  private var timer: Timer?
  private var started = 0.0
  private var cue = 0
  private var overrideAt: Double?
  private var manualFinish = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    let padding = RecordingBarView.shadowPadding
    let frame = CGRect(origin: .zero, size: RecordingBarView.size)
      .insetBy(dx: -padding, dy: -padding)
    let panel = NSPanel(
      contentRect: CGRect(origin: .zero, size: frame.size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    panel.level = .statusBar
    panel.isOpaque = false
    panel.hasShadow = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.stationary, .canJoinAllSpaces, .ignoresCycle]
    panel.ignoresMouseEvents = true
    let content = NSView(frame: CGRect(origin: .zero, size: frame.size))
    bar.frame.origin = CGPoint(x: padding, y: padding)
    content.addSubview(bar)
    panel.contentView = content
    self.panel = panel

    bar.inputDeviceName = "Synthetic speech envelope"
    bar.onPresentationChange = { [weak self, weak panel] visible in
      if visible {
        self?.positionPanel()
        panel?.orderFrontRegardless()
      } else {
        panel?.orderOut(nil)
      }
    }
    bar.onCancel = { [weak self] in self?.override(finish: false) }
    bar.onFinish = { [weak self] in self?.override(finish: true) }

    let menu = NSMenu()
    let item = NSMenuItem()
    let actions = NSMenu(title: "Recording Bar Demo")
    let replayItem = NSMenuItem(title: "Replay", action: #selector(replay), keyEquivalent: "r")
    replayItem.target = self
    let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)),
                          keyEquivalent: "q")
    actions.addItem(replayItem)
    actions.addItem(quit)
    menu.addItem(item)
    item.submenu = actions
    NSApp.mainMenu = menu
    NSApp.activate()
    replay()
    let timer = Timer(timeInterval: 1 / 30, target: self, selector: #selector(tick),
                      userInfo: nil, repeats: true)
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func applicationWillTerminate(_ notification: Notification) { timer?.invalidate() }

  @objc private func replay() {
    started = CACurrentMediaTime()
    cue = 0
    overrideAt = nil
    bar.setState(.hidden)
    panel?.ignoresMouseEvents = true
  }

  private func positionPanel() {
    guard let panel, let screen = NSScreen.main else { return }
    let x = screen.frame.midX - panel.frame.width / 2
    let y = screen.visibleFrame.maxY - panel.frame.height + RecordingBarView.shadowPadding - 6
    panel.setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
  }

  private func override(finish: Bool) {
    guard bar.state.hasRecordingControls else { return }
    overrideAt = CACurrentMediaTime()
    manualFinish = finish
    bar.setState(finish ? .processing : .cancelled)
    panel?.ignoresMouseEvents = true
  }

  @objc private func tick() {
    let now = CACurrentMediaTime()
    if let overrideAt {
      let elapsed = now - overrideAt
      if manualFinish, elapsed >= 0.9 { bar.setState(.done) }
      if elapsed >= (manualFinish ? 2.1 : 1.2) { replay() }
      return
    }
    let time = now - started
    while cue < DemoScript.cues.count, time >= DemoScript.cues[cue].time {
      let next = DemoScript.cues[cue].state
      bar.setState(next)
      panel?.ignoresMouseEvents = !next.hasRecordingControls
      cue += 1
    }
    bar.receiveLevel(DemoScript.level(at: time))
    if time >= DemoScript.duration { replay() }
  }
}
