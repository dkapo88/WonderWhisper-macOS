import Foundation

/// A long-running child process, such as `tailscale funnel` in the foreground.
protocol MCPRunningProcess: AnyObject, Sendable {
  /// Everything it printed so far (capped).
  var output: String { get }
  var isRunning: Bool { get }
  /// Called once when the process ends, for any reason.
  func setExitHandler(_ handler: @escaping @Sendable () -> Void)
  /// Ends it at once without waiting (for app termination).
  func stopNow()
  /// Ends it and waits until it has exited, but no longer than `timeout`, and not past
  /// cancellation of the calling task: either kills it at once.
  func stop(timeout: TimeInterval) async
}

/// Runs a program under a tiny `/bin/sh` watchdog that ends it when this app goes away, even
/// if the app crashes: the watchdog holds the read end of a pipe whose write end only this app
/// has, and kills the program as soon as that pipe closes. The script is fixed text; the
/// program path and its arguments are passed as positional parameters and never pasted into
/// it, so nothing a caller passes is interpreted by the shell.
///
/// Ending escalates: the program is resumed (in case it was suspended) and sent SIGTERM, then
/// SIGKILL 3 seconds later. SIGUSR1 to the watchdog sends SIGKILL at once. The watchdog exits
/// only after the program has, so `isRunning` stays true until the program itself is gone.
///
/// If the app crashes, the watchdog ends the program on a best-effort basis, the same way, as
/// soon as it sees the pipe close. That is not ordered with the operating system closing the
/// app's listening socket, so Tailscale may briefly forward to the freed port first.
final class MCPWatchedProcess: MCPRunningProcess, @unchecked Sendable {
  static let watchdogScript = """
    child=
    trap '[ -n "$child" ] && kill -KILL "$child" 2>/dev/null' USR1
    exec 3<&0
    "$0" "$@" </dev/null &
    child=$!
    (
      read -r _ <&3
      kill -CONT "$child"
      kill -TERM "$child"
      sleep "$MCP_WATCHDOG_KILL_AFTER"
      kill -KILL "$child"
    ) 2>/dev/null &
    watcher=$!
    while :; do
      wait "$child"
      status=$?
      kill -0 "$child" 2>/dev/null || break
    done
    kill "$watcher" 2>/dev/null
    exit "$status"
    """

  private let process = Process()
  private let lifeline = Pipe()
  private let outputPipe = Pipe()
  private let lock = NSLock()
  private var collected = Data()
  private var exitHandler: (@Sendable () -> Void)?
  private var exited = false
  private var lifelineClosed = false

  /// Starts the program, or returns nil when it cannot be launched.
  /// `killAfter` is how long the watchdog waits after SIGTERM before SIGKILL (whole seconds).
  init?(executable: URL, arguments: [String], killAfter: Int = 3) {
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", Self.watchdogScript, executable.path] + arguments
    var environment = ProcessInfo.processInfo.environment
    environment["MCP_WATCHDOG_KILL_AFTER"] = String(max(1, killAfter))
    process.environment = environment
    process.standardInput = lifeline
    process.standardOutput = outputPipe
    process.standardError = outputPipe
    outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let chunk = handle.availableData
      guard let self, !chunk.isEmpty else {
        handle.readabilityHandler = nil
        return
      }
      self.lock.withLock {
        let room = MCPSystemProcessRunner.maximumOutputBytes - self.collected.count
        if room > 0 { self.collected.append(chunk.prefix(room)) }
      }
    }
    process.terminationHandler = { [weak self] _ in self?.didExit() }
    do {
      try process.run()
    } catch {
      outputPipe.fileHandleForReading.readabilityHandler = nil
      return nil
    }
  }

  deinit {
    stopNow()
  }

  var output: String {
    lock.withLock { String(decoding: collected, as: UTF8.self) }
  }

  var isRunning: Bool {
    lock.withLock { !exited }
  }

  func setExitHandler(_ handler: @escaping @Sendable () -> Void) {
    let runNow: Bool = lock.withLock {
      if exited { return true }
      exitHandler = handler
      return false
    }
    if runNow { handler() }
  }

  func stopNow() {
    let close: Bool = lock.withLock {
      defer { lifelineClosed = true }
      return !lifelineClosed
    }
    if close { try? lifeline.fileHandleForWriting.close() }
  }

  /// Waits for the watchdog itself, which outlives the program, rather than terminating it:
  /// ending only the watchdog could leave the program (and its Funnel route) running. At the
  /// deadline, or when the calling task is cancelled, the program is killed at once and this
  /// waits at most one more second, so callers such as a quit are never held up for long.
  func stop(timeout: TimeInterval) async {
    stopNow()
    let deadline = Date().addingTimeInterval(timeout)
    while isRunning, !Task.isCancelled, !Date().isOnOrAfter(deadline) {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    guard isRunning else { return }
    kill(process.processIdentifier, SIGUSR1)
    let killDeadline = Date().addingTimeInterval(1)
    while isRunning, !Date().isOnOrAfter(killDeadline) {
      usleep(20_000)
    }
  }

  private func didExit() {
    let handler: (@Sendable () -> Void)? = lock.withLock {
      exited = true
      defer { exitHandler = nil }
      return exitHandler
    }
    stopNow()
    handler?()
  }
}
