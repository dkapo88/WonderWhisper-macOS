import Foundation
import AppKit

extension Notification.Name {
  /// Posted when something needs the microphone back now (a meeting starting): a warm dictation
  /// microphone is released.
  static let dictationMicrophoneRelease = Notification.Name("WonderWhisper.dictationMicrophoneRelease")
}

/// Holds the last dictation's running capture engine for the "Keep microphone warm" time
/// (`DictationMicrophoneWarmth`). It only owns the engine: it never sees audio. It releases the
/// engine when the time runs out, on sleep, screen lock, a display change (lid closed), a meeting
/// starting, a change to the microphone settings, and app quit; the recorder releases it on a
/// route change. Every method runs on `queue` (the recorder's audio queue); observers exist only
/// while an engine is held.
final class DictationMicrophoneLinger<Engine: AnyObject> {
  /// What the next dictation must resolve to for the warm engine to be reused.
  struct Key: Equatable {
    var uid: String
    /// Bound to the device rather than following the system default.
    var bound: Bool
  }

  struct Centers {
    var local: NotificationCenter
    var workspace: NotificationCenter
    var distributed: NotificationCenter

    static var system: Centers {
      Centers(
        local: .default,
        workspace: NSWorkspace.shared.notificationCenter,
        distributed: DistributedNotificationCenter.default()
      )
    }
  }

  /// A change to any of these releases the warm engine.
  static var settingsKeys: [String] {
    [DictationMicrophoneWarmth.defaultsKey, "audio.input.uid", "audio.input.priorities",
     AudioRecorder.legacyCaptureKey]
  }

  private let queue: DispatchQueue
  private let centers: Centers
  private let defaults: UserDefaults
  private let schedule: (TimeInterval, @escaping () -> Void) -> Void
  private let stop: (Engine) -> Void
  private var held: (engine: Engine, key: Key)?
  private var generation = 0
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private var settingsSnapshot: [NSObject?] = []

  init(
    queue: DispatchQueue,
    centers: Centers = .system,
    defaults: UserDefaults = AppConfig.defaults,
    schedule: ((TimeInterval, @escaping () -> Void) -> Void)? = nil,
    stop: @escaping (Engine) -> Void
  ) {
    self.queue = queue
    self.centers = centers
    self.defaults = defaults
    self.schedule = schedule ?? { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) }
    self.stop = stop
  }

  var heldKey: Key? { held?.key }

  /// Keeps `engine` for `seconds`, releasing anything held before.
  func hold(_ engine: Engine, key: Key, seconds: TimeInterval) {
    release(reason: "replaced")
    held = (engine, key)
    let token = generation
    schedule(seconds) { [weak self] in
      guard let self, self.generation == token else { return }
      self.release(reason: "time ran out")
    }
    settingsSnapshot = snapshot()
    observe()
    AppLog.dictation.log("Microphone kept warm for \(Int(seconds), privacy: .public) s")
  }

  /// The warm engine for a dictation resolving to `key`, handed over and no longer held; a
  /// different key releases it and returns nil.
  func take(matching key: Key) -> Engine? {
    guard let held else { return nil }
    guard held.key == key else {
      release(reason: "a different microphone resolved")
      return nil
    }
    forget()
    return held.engine
  }

  /// Releases `engine` if it is the one held; false otherwise.
  @discardableResult
  func release(ifHolding engine: Engine) -> Bool {
    guard held?.engine === engine else { return false }
    release(reason: "route changed")
    return true
  }

  func release(reason: String) {
    guard let held else { return }
    forget()
    stop(held.engine)
    AppLog.dictation.log("Warm microphone released: \(reason, privacy: .public)")
  }

  private func forget() {
    held = nil
    generation += 1
    for (center, token) in observers { center.removeObserver(token) }
    observers.removeAll()
  }

  /// The stored values themselves (priorities are JSON `Data`, compared byte for byte).
  private func snapshot() -> [NSObject?] {
    Self.settingsKeys.map { key in defaults.object(forKey: key) as? NSObject }
  }

  private func observe() {
    func on(_ center: NotificationCenter, _ name: Notification.Name, object: AnyObject? = nil,
            sync: Bool = false, _ reason: String) {
      let token = center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
        guard let self else { return }
        let work: () -> Void = { [weak self] in self?.release(reason: reason) }
        if sync { self.queue.sync(execute: work) } else { self.queue.async(execute: work) }
      }
      observers.append((center, token))
    }
    on(centers.workspace, NSWorkspace.willSleepNotification, "sleep")
    on(centers.workspace, NSWorkspace.screensDidSleepNotification, "display sleep")
    on(centers.workspace, NSWorkspace.sessionDidResignActiveNotification, "user switched")
    on(centers.distributed, Notification.Name("com.apple.screenIsLocked"), "screen locked")
    on(centers.local, NSApplication.didChangeScreenParametersNotification, "display changed")
    on(centers.local, .dictationMicrophoneRelease, "meeting started")
    on(centers.local, NSApplication.willTerminateNotification, sync: true, "app quit")
    // UserDefaults always posts on the default center.
    let token = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
    ) { [weak self] _ in
      self?.queue.async {
        guard let self, self.held != nil, self.snapshot() != self.settingsSnapshot else { return }
        self.release(reason: "microphone settings changed")
      }
    }
    observers.append((NotificationCenter.default, token))
  }
}
