import Foundation
import AppKit
import CoreServices

/// The System Events "Command-V" script, compiled once and run on one thread of its own.
///
/// Compiling `tell application "System Events"` loads that app's scripting terms, which is most
/// of what the script costs, so the compiled script is kept for the life of the app. A script
/// stays on the thread that compiled it (AppleScript components are tied to their thread),
/// which is why every compile and run goes through `PasteAppleScript.Worker`.
///
/// When macOS answers -1743 (the user declined Automation for System Events) every later
/// attempt would fail the same way, so the script is skipped until the permission is seen to
/// change or `denialLifetime` passes; the caller falls through to its next paste method at once.
final class PasteAppleScript: @unchecked Sendable {
  /// `errAEEventNotPermitted`: Automation for the target app was declined.
  static let automationDeniedError = -1743
  /// How long a denial is trusted without a fresh answer from macOS.
  static let defaultDenialLifetime: TimeInterval = 300
  static let source = """
    tell application "System Events"
        keystroke "v" using command down
    end tell
    """

  /// What macOS says, without asking the user, about sending Apple Events to System Events.
  enum AutomationPermission {
    case granted
    case denied
    /// Not decided yet (a send would show the consent prompt), or System Events is not running.
    case unknown
  }

  /// Runs the script; returns nil on success, otherwise the AppleScript error number (0 when
  /// the failure carried none).
  typealias Run = @Sendable () -> Int?

  private let lock = NSLock()
  private var deniedAt: TimeInterval?
  private let denialLifetime: TimeInterval
  private let run: Run
  private let precompile: @Sendable () -> Void
  private let now: @Sendable () -> TimeInterval

  /// The app's instance: the real script on its own thread.
  static let shared = PasteAppleScript(
    run: { Worker.shared.perform { $0.run() } },
    precompile: {
      _ = Worker.shared.perform { worker in
        worker.compileIfNeeded()
        return nil
      }
    }
  )

  init(
    run: @escaping Run,
    precompile: @escaping @Sendable () -> Void = {},
    denialLifetime: TimeInterval = PasteAppleScript.defaultDenialLifetime,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.run = run
    self.precompile = precompile
    self.denialLifetime = denialLifetime
    self.now = clock
  }

  /// Whether a remembered denial still stands, so the script should not be tried.
  var isAutomationDenied: Bool {
    let time = now()
    return lock.withLock {
      guard let deniedAt else { return false }
      if time - deniedAt < denialLifetime { return true }
      self.deniedAt = nil
      return false
    }
  }

  /// Sends Command-V through System Events. False when it failed or was skipped as denied.
  func paste() -> Bool {
    guard !isAutomationDenied else { return false }
    guard let errorNumber = run() else {
      lock.withLock { deniedAt = nil }
      return true
    }
    if errorNumber == Self.automationDeniedError {
      let time = now()
      lock.withLock { deniedAt = time }
    }
    return false
  }

  /// Gets ready for a paste while the user is still talking, sending nothing to System Events:
  /// a known denial is remembered, a grant clears one, and the script is compiled only when
  /// the permission is already granted, so nothing here can raise the consent prompt.
  func prepare(permission: AutomationPermission) {
    switch permission {
    case .granted:
      lock.withLock { deniedAt = nil }
      precompile()
    case .denied:
      let time = now()
      lock.withLock { deniedAt = time }
    case .unknown:
      break
    }
  }

  /// Asks macOS whether this app may send Apple Events to System Events, with
  /// `askUserIfNeeded` false: it never prompts and never launches System Events.
  static func currentAutomationPermission() -> AutomationPermission {
    let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.systemevents")
    guard let descriptor = target.aeDesc else { return .unknown }
    let status = AEDeterminePermissionToAutomateTarget(descriptor, typeWildCard, typeWildCard, false)
    switch Int(status) {
    case Int(noErr): return .granted
    case automationDeniedError: return .denied
    default: return .unknown
    }
  }

  /// The compiled script and the one thread it lives on.
  final class Worker: @unchecked Sendable {
    static let shared = Worker()

    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var thread: Thread?
    /// Touched only on the worker thread.
    private var script: NSAppleScript?

    /// Runs `job` on the worker thread and waits for its result.
    func perform(_ job: @escaping (Worker) -> Int?) -> Int? {
      let done = DispatchSemaphore(value: 0)
      var result: Int?
      condition.lock()
      jobs.append { [unowned self] in
        result = job(self)
        done.signal()
      }
      if thread == nil {
        let worker = Thread { [unowned self] in self.runLoop() }
        worker.name = "WonderWhisper.PasteAppleScript"
        worker.qualityOfService = .userInitiated
        thread = worker
        worker.start()
      }
      condition.signal()
      condition.unlock()
      done.wait()
      return result
    }

    private func runLoop() {
      while true {
        condition.lock()
        while jobs.isEmpty { condition.wait() }
        let job = jobs.removeFirst()
        condition.unlock()
        autoreleasepool { job() }
      }
    }

    func compileIfNeeded() {
      guard script == nil, let fresh = NSAppleScript(source: PasteAppleScript.source) else { return }
      var error: NSDictionary?
      if fresh.compileAndReturnError(&error) {
        script = fresh
      } else {
        let message = (error?[NSAppleScript.errorMessage] as? String) ?? "unknown error"
        AppLog.insertion.error("AppleScript paste compile error: \(message, privacy: .public)")
      }
    }

    func run() -> Int? {
      compileIfNeeded()
      // A script that would not compile is run from source, as before, to report its error.
      guard let script = script ?? NSAppleScript(source: PasteAppleScript.source) else { return 0 }
      var error: NSDictionary?
      _ = script.executeAndReturnError(&error)
      guard let error else { return nil }
      let message = (error[NSAppleScript.errorMessage] as? String) ?? "unknown error"
      let number = (error[NSAppleScript.errorNumber] as? Int) ?? 0
      AppLog.insertion.error(
        "AppleScript paste error: \(message, privacy: .public) number=\(number, privacy: .public)"
      )
      return number
    }
  }
}
