import AppKit
import Combine
import RecordingBar
import SwiftUI

/// The real bar in its real place (top-centre, under the menu bar) plus a small control
/// window. Synthetic voice only: no microphone, no permissions.
@MainActor
final class DemoDriver: ObservableObject {
  @Published var state: RecordingBarState = .hidden
  @Published var syntheticVoice = true
  @Published var appearance = 0 { didSet { applyLook() } }
  @Published var reduceMotion = 0 { didSet { applyLook() } }
  let levels = PassthroughSubject<Float, Never>()
  var panel: RecordingBarPanel?
  private var timer: Timer?
  private var voiceStart = Date()
  private var pending: [DispatchWorkItem] = []
  private let loopVoice = SyntheticVoice([
    .init(at: 0.6, seconds: 2.6, loudness: 0.55),
    .init(at: 4.0, seconds: 1.0, loudness: 0.95, rate: 0.85),
    .init(at: 5.6, seconds: 1.8, loudness: 0.18),
    .init(at: 8.2, seconds: 2.4, loudness: 0.6),
  ])
  private var heroVoice: SyntheticVoice?

  func boot() {
    panel = RecordingBarPanel(
      levels: levels.eraseToAnyPublisher(),
      state: $state.eraseToAnyPublisher(),
      onCancel: { [weak self] in self?.cancel() },
      onStop: { [weak self] in self?.stop() }
    )
    panel?.view.model.inputDeviceName = "MacBook Pro Microphone"
    timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.feed() }
    }
  }

  private func feed() {
    guard state == .listening else { return }
    let t = Date().timeIntervalSince(voiceStart)
    if let heroVoice {
      levels.send(heroVoice.meter(t, window: 1 / 30))
    } else if syntheticVoice {
      levels.send(loopVoice.meter(t.truncatingRemainder(dividingBy: 11.5), window: 1 / 30))
    } else {
      levels.send(0)
    }
  }

  private func clearPending() { pending.forEach { $0.cancel() }; pending.removeAll() }
  private func later(_ s: Double, _ body: @escaping () -> Void) {
    let item = DispatchWorkItem(block: body)
    pending.append(item)
    DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: item)
  }

  func start() { clearPending(); heroVoice = nil; voiceStart = Date(); state = .listening }
  func stop() {
    clearPending()
    state = .processing
    later(1.4) { self.state = .done }
  }
  func cancel() { clearPending(); state = .cancelled }
  func fail() {
    clearPending()
    state = .processing
    later(1.2) { self.state = .error("Transcription failed") }
  }
  func togglePause() { state = state == .paused ? .listening : .paused }
  func hide() { clearPending(); state = .hidden }

  /// Replays the exact script used for the hero video.
  func playHero() {
    clearPending()
    state = .hidden
    let script = Script.hero
    heroVoice = script.voice
    voiceStart = Date()
    for (t, s) in script.states { later(t) { self.state = s } }
    later(script.duration) { self.heroVoice = nil }
  }

  private func applyLook() {
    panel?.view.forcedAppearance = [nil, .dark, .light][appearance]
    panel?.view.reduceMotionOverride = [nil, true, false][reduceMotion]
    panel?.view.wake()
  }
}

struct ControlsView: View {
  @ObservedObject var driver: DemoDriver
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Recording bar · Opus take").font(.headline)
      HStack {
        Button("Start") { driver.start() }
        Button("Stop") { driver.stop() }
        Button("Cancel") { driver.cancel() }
      }
      HStack {
        Button("Error") { driver.fail() }
        Button("Pause") { driver.togglePause() }
        Button("Hide") { driver.hide() }
      }
      Button("Play the hero script") { driver.playHero() }
      Toggle("Synthetic voice while listening", isOn: $driver.syntheticVoice)
      Picker("Appearance", selection: $driver.appearance) {
        Text("System").tag(0); Text("Dark").tag(1); Text("Light").tag(2)
      }
      Picker("Reduce Motion", selection: $driver.reduceMotion) {
        Text("System").tag(0); Text("On").tag(1); Text("Off").tag(2)
      }
      Text("Turn voice off and wait 2.5 s to see the no-input hint. Timer shows after 10 s.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .padding(16)
    .frame(width: 340)
  }
}

enum LiveDemo {
  @MainActor static func run() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let driver = DemoDriver()
    driver.boot()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 300),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "Recording bar demo"
    window.contentView = NSHostingView(rootView: ControlsView(driver: driver))
    window.center()
    window.makeKeyAndOrderFront(nil)
    let delegate = CloseDelegate()
    window.delegate = delegate
    app.activate()
    withExtendedLifetime((driver, delegate)) { app.run() }
  }
}

final class CloseDelegate: NSObject, NSWindowDelegate {
  func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}
