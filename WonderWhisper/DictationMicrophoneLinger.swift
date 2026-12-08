import Foundation
import AppKit

/// Whether a meeting has the microphone. `MeetingCaptureService` sets it before opening the
/// microphone and clears it once it has let go; setting it releases a warm dictation microphone
/// before `set` returns, and no new one is held meanwhile.
enum MeetingMicrophoneClaim {
  static let notification = Notification.Name("WonderWhisper.meetingMicrophoneClaim")
  private static let lock = NSLock()
  private static var active = false

  static var isActive: Bool { lock.withLock { active } }

  static func set(_ claimed: Bool) {
    lock.withLock { active = claimed }
    if claimed { NotificationCenter.default.post(name: notification, object: nil) }
  }
}

/// Holds the last dictation's running capture engine for the "Keep microphone warm" time
/// (`DictationMicrophoneWarmth`). It only owns the engine: it never sees audio. It releases the
/// engine when the time runs out, on sleep, screen lock, a display change (lid closed), a meeting
/// claiming the microphone, a change to the microphone settings, and app quit; the recorder
/// releases it on a route change. Thread-safe: a release runs on the thread that triggers it, so
/// none waits behind the recorder's audio queue. Observers exist only while holding.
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
      Centers(local: .default, workspace: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default())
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
  private let meetingClaimed: () -> Bool
  private let schedule: (TimeInterval, @escaping () -> Void) -> Void
  private let stop: (Engine, NSObjectProtocol?) -> Void
  private let lock = NSLock()
  private var held: Held?
  private var generation = 0
  /// Between the tap swap and publishing the hold: a release event cancels the hold instead.
  private var arming = false
  private var armingCancelled = false
  private var observers: Observers = []
  private var settingsSnapshot: [NSObject?] = []

  init(
    centers: Centers = .system,
    defaults: UserDefaults = AppConfig.defaults,
    now: @escaping () -> TimeInterval = DictationClock.now,
    meetingClaimed: @escaping () -> Bool = { MeetingMicrophoneClaim.isActive },
    schedule: ((TimeInterval, @escaping () -> Void) -> Void)? = nil,
    stop: @escaping (Engine, NSObjectProtocol?) -> Void
  ) {
    self.centers = centers
    self.defaults = defaults
    self.now = now
    self.meetingClaimed = meetingClaimed
    self.schedule = schedule ?? { delay, work in
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }
    self.stop = stop
  }

  var heldKey: Key? { lock.withLock { held?.key } }

  /// Turns `engine` warm: `swap` replaces the capture tap with the drop tap, and the deadline
  /// counts from just before it. False (nothing held, `engine` left to the caller to stop) when
  /// the swap fails, the setting is off, a meeting has the microphone, or a release event came
  /// in before the hold was published.
  func hold(_ engine: Engine, key: Key, observer: NSObjectProtocol?, swap: () -> Bool) -> Bool {
    release(reason: "replaced")
    let start = now()
    lock.withLock {
      arming = true
      armingCancelled = false
      settingsSnapshot = snapshot()
    }
    let installed = observe()
    let swapped = swap()
    let deadline: (generation: Int, at: TimeInterval)? = lock.withLock {
      observers = installed
      arming = false
      let seconds = DictationMicrophoneWarmth.current(defaults: defaults).rawValue
      guard swapped, !armingCancelled, seconds > 0, !meetingClaimed(), snapshot() == settingsSnapshot else {
        return nil
      }
      held = Held(engine: engine, key: key, observer: observer, deadline: start + Double(seconds))
      return (generation, start + Double(seconds))
    }
    guard let deadline else {
      Self.remove(lock.withLock { forget() })
      return false
    }
    schedule(max(0, deadline.at - now())) { [weak self] in
      self?.release(reason: "time ran out") { [weak self] _ in self?.generation == deadline.generation }
    }
    AppLog.dictation.log("Microphone kept warm for \(Int(deadline.at - start), privacy: .public) s")
    return true
  }

  /// The warm engine and its observer for a dictation resolving to `key`, handed over and no
  /// longer held. A different key, a passed deadline, changed settings or a meeting releases it
  /// and returns nil.
  func take(matching key: Key) -> (engine: Engine, observer: NSObjectProtocol?)? {
    let (taken, usable, installed): (Held?, Bool, Observers) = lock.withLock {
      guard let held else { return (nil, false, []) }
      let usable = held.key == key && now() < held.deadline && !meetingClaimed()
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
    release(reason: "route changed") { $0?.engine === engine }
  }

  func release(reason: String) {
    release(reason: reason) { _ in true }
  }

  /// `matches` runs under the lock and must not take it. While arming, a matching event cancels
  /// the hold being set up.
  @discardableResult
  private func release(reason: String, where matches: (Held?) -> Bool) -> Bool {
    let (released, installed): (Held?, Observers) = lock.withLock {
      if arming, held == nil, matches(nil) { armingCancelled = true }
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
    func on(_ center: NotificationCenter, _ name: Notification.Name, object: AnyObject? = nil, _ reason: String,
            when changed: @escaping (DictationMicrophoneLinger) -> Bool = { _ in true }) {
      list.append((center, center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
        guard let self else { return }
        self.release(reason: reason) { _ in changed(self) }
      }))
    }
    on(centers.workspace, NSWorkspace.willSleepNotification, "sleep")
    on(centers.workspace, NSWorkspace.screensDidSleepNotification, "display sleep")
    on(centers.workspace, NSWorkspace.sessionDidResignActiveNotification, "user switched")
    on(centers.distributed, Notification.Name("com.apple.screenIsLocked"), "screen locked")
    on(centers.local, NSApplication.didChangeScreenParametersNotification, "display changed")
    on(centers.local, NSApplication.willTerminateNotification, "app quit")
    on(centers.local, MeetingMicrophoneClaim.notification, "meeting started")
    // UserDefaults always posts on the default center.
    on(.default, UserDefaults.didChangeNotification, object: defaults, "microphone settings changed") {
      $0.snapshot() != $0.settingsSnapshot
    }
    return list
  }
}
