import Foundation

/// One meeting's ScreenCaptureKit stream and its recovery. The capture service holds at most one
/// run: start creates it and stop ends it. A run that has ended ignores everything, so nothing a
/// stream, a backoff wake or a stall check does can act on a later meeting or restart capture
/// after the user stopped it.
final class MeetingStreamRun {
  enum State {
    /// This stream is installed: only its buffers are written.
    case running(MeetingCaptureStream)
    /// The installed stream failed; recovery is waiting to start a replacement.
    case recovering
    /// Recovery is starting this replacement.
    case starting(MeetingCaptureStream)
    /// Stopped, failed for good, or out of attempts. Final.
    case ended
  }

  private let lock = NSLock()
  private var state: State = .recovering
  /// Every stream this run made, so stop can release each one.
  private var made: [MeetingCaptureStream] = []
  private var failures = 0
  private var lastMicrophoneBufferUptime: TimeInterval = 0
  private var recoveryTask: Task<Void, Never>?
  private var stallTimer: DispatchSourceTimer?

  private let makeStream: () throws -> MeetingCaptureStream
  private let retryDelays: [TimeInterval]
  private let sleep: (TimeInterval) async -> Void
  private let recoveries: MeetingStreamRecoveryActivity
  private let stallTimeout: TimeInterval
  private let stallQueue: DispatchQueue
  private let onGap: () -> Void
  private let onFatal: (Error) -> Void

  /// `makeStream` builds a stream with the meeting's outputs; recovery calls it for each
  /// replacement. `onGap` ends partial frames before a restart. `onFatal` is called at most once,
  /// when the run ends on its own. `sleep` waits out each backoff; `recoveries` counts this run's
  /// recoveries while they run.
  init(
    makeStream: @escaping () throws -> MeetingCaptureStream,
    retryDelays: [TimeInterval],
    sleep: @escaping (TimeInterval) async -> Void = MeetingStreamRecovery.sleep,
    recoveries: MeetingStreamRecoveryActivity = MeetingStreamRecoveryActivity(),
    stallTimeout: TimeInterval,
    stallQueue: DispatchQueue,
    onGap: @escaping () -> Void,
    onFatal: @escaping (Error) -> Void
  ) {
    self.makeStream = makeStream
    self.retryDelays = retryDelays
    self.sleep = sleep
    self.recoveries = recoveries
    self.stallTimeout = stallTimeout
    self.stallQueue = stallQueue
    self.onGap = onGap
    self.onFatal = onFatal
  }

  var installedStream: MeetingCaptureStream? {
    lock.withLock {
      if case .running(let stream) = state { return stream }
      return nil
    }
  }

  var isWatchingForStall: Bool { lock.withLock { stallTimer != nil } }

  /// Installs and starts the first stream. A throw leaves the run for the caller to end.
  func start() async throws {
    let first = try makeStream()
    lock.withLock {
      made.append(first)
      state = .running(first)
      lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
    }
    try await first.startCapture()
    startStallWatch()
  }

  /// Ends the run and returns every stream it made, for the caller to stop and release.
  func end() -> [MeetingCaptureStream] {
    _ = moveToEnded()
    return lock.withLock {
      defer { made = [] }
      return made
    }
  }

  /// Returns false when the run had already ended.
  private func moveToEnded() -> Bool {
    let ended = lock.withLock { () -> (Task<Void, Never>?, DispatchSourceTimer?)? in
      if case .ended = state { return nil }
      state = .ended
      defer { recoveryTask = nil; stallTimer = nil }
      return (recoveryTask, stallTimer)
    }
    guard let ended else { return false }
    ended.0?.cancel()
    ended.1?.cancel()
    return true
  }

  /// Only the installed stream writes. Its microphone buffers prove it works, which is the only
  /// thing that resets the restart budget.
  func acceptsBuffer(from source: AnyObject, isMicrophone: Bool) -> Bool {
    lock.withLock {
      guard case .running(let stream) = state, stream === source else { return false }
      if isMicrophone {
        lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
        failures = 0
      }
      return true
    }
  }

  /// A stop from the installed stream starts recovery. A permanent stop (the user or a
  /// permission) from any stream of this run ends it, even mid-recovery. Other stops are dropped.
  func handleStop(_ source: AnyObject, error: Error) {
    let permanent = MeetingStreamRecovery.isPermanent(error)
    let failed: MeetingCaptureStream? = lock.withLock {
      if permanent { return made.first { $0 === source } }
      guard case .running(let stream) = state, stream === source else { return nil }
      return stream
    }
    guard let failed else { return }
    AppLog.dictation.error("MeetingCapture: stream stopped: \(error.localizedDescription)")
    if permanent {
      fail(error)
    } else {
      beginRecovery(from: failed, error: error)
    }
  }

  private func beginRecovery(from failed: MeetingCaptureStream, error: Error) {
    lock.withLock {
      guard case .running(let stream) = state, stream === failed else { return }
      state = .recovering
      let recoveries = recoveries
      recoveries.begin()
      recoveryTask = Task { [weak self] in
        defer { recoveries.end() }
        await self?.recover(from: failed, error: error)
      }
    }
  }

  /// Ends the run on its own and reports why, unless it already ended. Its streams stay listed
  /// for stop to release.
  private func fail(_ error: Error) {
    if moveToEnded() { onFatal(error) }
  }

  private var isEnded: Bool {
    lock.withLock {
      if case .ended = state { return true }
      return false
    }
  }

  /// Restarts only the stream with bounded backoff. The tap, writers and timeline keep running;
  /// the outage is padded in the saved microphone file and stays visible in chunk times. When
  /// attempts run out the error ends the meeting, with what was recorded saved, as before.
  private func recover(from failed: MeetingCaptureStream, error: Error) async {
    try? await failed.stopCapture()
    while true {
      let next: (stillRecovering: Bool, delay: TimeInterval?) = lock.withLock {
        guard case .recovering = state else { return (false, nil) }
        defer { failures += 1 }
        return (true, MeetingStreamRecovery.delay(afterFailures: failures, delays: retryDelays))
      }
      guard next.stillRecovering else { return }
      guard let delay = next.delay else { return fail(error) }
      await sleep(delay)
      guard !isEnded else { return }
      onGap()
      guard let replacement = try? makeStream() else { continue }
      guard lock.withLock({ () -> Bool in
        guard case .recovering = state else { return false }
        made.append(replacement)
        state = .starting(replacement)
        return true
      }) else { return }
      do {
        try await replacement.startCapture()
      } catch {
        AppLog.dictation.error("MeetingCapture: stream restart failed: \(error.localizedDescription)")
        guard !isEnded else { return }
        if MeetingStreamRecovery.isPermanent(error) { return fail(error) }
        lock.withLock { if case .starting = state { state = .recovering } }
        continue
      }
      let installed = lock.withLock { () -> Bool in
        guard case .starting(let stream) = state, stream === replacement else { return false }
        state = .running(replacement)
        recoveryTask = nil
        lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
        return true
      }
      if installed {
        AppLog.dictation.log("MeetingCapture: stream restarted")
      } else {
        // The run ended while this stream was starting.
        try? await replacement.stopCapture()
      }
      return
    }
  }

  /// A stream can stop delivering microphone audio without reporting an error. Buffers flow even
  /// in silence or while muted, so a long pause means it stalled: restart it like a failure.
  /// The timer is made only when the run is still live: a suspended source must never be released.
  private func startStallWatch() {
    lock.withLock {
      if case .ended = state { return }
      let timer = DispatchSource.makeTimerSource(queue: stallQueue)
      let period = stallTimeout / 3
      timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(100))
      timer.setEventHandler { [weak self] in self?.checkStall() }
      timer.resume()
      stallTimer = timer
    }
  }

  private func checkStall() {
    let now = ProcessInfo.processInfo.systemUptime
    let stalled: MeetingCaptureStream? = lock.withLock {
      guard case .running(let stream) = state,
            now - lastMicrophoneBufferUptime >= stallTimeout else { return nil }
      return stream
    }
    guard let stalled else { return }
    AppLog.dictation.error("MeetingCapture: microphone stalled; restarting the stream")
    beginRecovery(from: stalled, error: MeetingStreamStalledError())
  }
}
