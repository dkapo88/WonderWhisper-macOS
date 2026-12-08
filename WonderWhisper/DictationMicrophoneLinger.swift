import Foundation
import AppKit

extension Notification.Name {
  /// Posted with `true` before a meeting opens the microphone and `false` once it has let go: a
  /// warm dictation microphone is released before the post returns, and none is held meanwhile.
  static let dictationMicrophoneClaim = Notification.Name("WonderWhisper.dictationMicrophoneClaim")
}

/// Holds the last dictation's running capture engine for the "Keep microphone warm" time
/// (`DictationMicrophoneWarmth`). It only owns the engine: it never sees audio. It releases the
/// engine when the time runs out, on sleep, screen lock, a display change (lid closed), a meeting
/// claiming the microphone, a change to the microphone settings, and app quit; the recorder
/// releases it on a route change. Thread-safe: a release runs on the thread that triggers it, so
/// none waits behind the recorder's audio queue.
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

  typealias Observers = [(NotificationCenter, NSObjectProtocol)]

  private struct Held {
    var engine: Engine
    var key: Key
    /// The engine's configuration-change observer, handed back with it.
    var observer: NSObjectProtocol?
    var deadline: TimeInterval
  }

  private let centers: Centers
  private let defaults: UserDefaults
  private let now: () -> TimeInterval
  private let schedule: (TimeInterval, @escaping () -> Void) -> Void
  private let stop: (Engine, NSObjectProtocol?) -> Void
  private let lock = NSLock()
  private var held: Held?
  private var generation = 0
  private var observers: Observers = []
  private var settingsSnapshot: [NSObject?] = []
  private var meetingClaimsMicrophone = false
  private var claimObserver: NSObjectProtocol?

  init(
    centers: Centers = .system,
    defaults: UserDefaults = AppConfig.defaults,
    now: @escaping () -> TimeInterval = DictationClock.now,
    schedule: ((TimeInterval, @escaping () -> Void) -> Void)? = nil,
    stop: @escaping (Engine, NSObjectProtocol?) -> Void
  ) {
    self.centers = centers
    self.defaults = defaults
    self.now = now
    self.schedule = schedule ?? { delay, work in
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }
    self.stop = stop
    claimObserver = centers.local.addObserver(
      forName: .dictationMicrophoneClaim, object: nil, queue: nil
    ) { [weak self] note in
      guard let self else { return }
      let claimed = note.object as? Bool ?? true
      self.lock.withLock { self.meetingClaimsMicrophone = claimed }
      if claimed { self.release(reason: "meeting started") }
    }
  }

  deinit {
    if let claimObserver { centers.local.removeObserver(claimObserver) }
    Self.remove(observers)
  }

  var heldKey: Key? { lock.withLock { held?.key } }

  /// Keeps `engine` for the time set now, releasing anything held before. False (nothing held)
  /// when the setting is off or a meeting has the microphone; the caller then stops it.
  func hold(_ engine: Engine, key: Key, observer: NSObjectProtocol?) -> Bool {
    release(reason: "replaced")
    // Observe first, then read: a change from here on is either read below or releases.
    let installed = observe()
    let armed: (generation: Int, seconds: Int)? = lock.withLock {
      observers = installed
      settingsSnapshot = snapshot()
      let seconds = DictationMicrophoneWarmth.current(defaults: defaults).rawValue
      guard seconds > 0, !meetingClaimsMicrophone else { return nil }
      held = Held(engine: engine, key: key, observer: observer, deadline: now() + Double(seconds))
      return (generation, seconds)
    }
    guard let armed else {
      Self.remove(lock.withLock { forget() })
      return false
    }
    schedule(TimeInterval(armed.seconds)) { [weak self] in
      self?.release(reason: "time ran out") { [weak self] _ in self?.generation == armed.generation }
    }
    AppLog.dictation.log("Microphone kept warm for \(armed.seconds, privacy: .public) s")
    return true
  }

  /// The warm engine and its observer for a dictation resolving to `key`, handed over and no
  /// longer held. A different key, a passed deadline, changed settings or a meeting releases it
  /// and returns nil.
  func take(matching key: Key) -> (engine: Engine, observer: NSObjectProtocol?)? {
    let (taken, usable, installed): (Held?, Bool, Observers) = lock.withLock {
      guard let held else { return (nil, false, []) }
      let usable = held.key == key && now() < held.deadline && !meetingClaimsMicrophone
        && snapshot() == settingsSnapshot
      return (held, usable, forget())
    }
    Self.remove(installed)
    guard let taken else { return nil }
    guard usable else {
      stop(taken.engine, taken.observer)
      AppLog.dictation.log("Warm microphone released: not reusable for this dictation")
      return nil
    }
    return (taken.engine, taken.observer)
  }

  /// Releases `engine` if it is the one held; false otherwise.
  @discardableResult
  func release(ifHolding engine: Engine) -> Bool {
    release(reason: "route changed") { $0.engine === engine }
  }

  func release(reason: String) {
    release(reason: reason) { _ in true }
  }

  /// `matches` runs under the lock and must not take it.
  @discardableResult
  private func release(reason: String, where matches: (Held) -> Bool) -> Bool {
    let (released, installed): (Held?, Observers) = lock.withLock {
      guard let held, matches(held) else { return (nil, []) }
      return (held, forget())
    }
    Self.remove(installed)
    guard let released else { return false }
    stop(released.engine, released.observer)
    AppLog.dictation.log("Warm microphone released: \(reason, privacy: .public)")
    return true
  }

  /// Clears the hold under the lock; returns the observers to remove outside it.
  private func forget() -> Observers {
    held = nil
    generation += 1
    defer { observers = [] }
    return observers
  }

  private static func remove(_ list: Observers) {
    for (center, token) in list { center.removeObserver(token) }
  }

  /// The stored values themselves (priorities are JSON `Data`, compared byte for byte).
  private func snapshot() -> [NSObject?] {
    Self.settingsKeys.map { key in defaults.object(forKey: key) as? NSObject }
  }

  private func observe() -> Observers {
    var list: Observers = []
    func on(_ center: NotificationCenter, _ name: Notification.Name, _ reason: String) {
      list.append((center, center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
        self?.release(reason: reason)
      }))
    }
    on(centers.workspace, NSWorkspace.willSleepNotification, "sleep")
    on(centers.workspace, NSWorkspace.screensDidSleepNotification, "display sleep")
    on(centers.workspace, NSWorkspace.sessionDidResignActiveNotification, "user switched")
    on(centers.distributed, Notification.Name("com.apple.screenIsLocked"), "screen locked")
    on(centers.local, NSApplication.didChangeScreenParametersNotification, "display changed")
    on(centers.local, NSApplication.willTerminateNotification, "app quit")
    // UserDefaults always posts on the default center.
    list.append((NotificationCenter.default, NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.release(reason: "microphone settings changed") { _ in self.snapshot() != self.settingsSnapshot }
    }))
    return list
  }
}
