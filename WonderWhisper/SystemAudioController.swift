import Foundation
import CoreAudio

/// The default output: which device it is, its route, and a control that can lower it.
protocol OutputDeviceSource {
  func defaultOutputID() -> AudioDeviceID?
  func route(of device: AudioDeviceID) -> OutputRoute
  func volumeControl(of device: AudioDeviceID) -> OutputVolumeControl?
}

/// Quiets the Mac's speakers while dictating. Recording never waits for it: lowering and
/// restoring run on a serial queue. The volume fades to `duckLevel` over 120 ms and eases back
/// over 1 s. Headphones (wired, Bluetooth or Bluetooth LE) are left alone because they do not
/// bleed into the microphone, and nothing is touched while a meeting records system audio.
final class SystemAudioController {
  /// Test runs and QA builds never touch the Mac's output.
  static let shared = SystemAudioController(
    output: AppConfig.isTestRun || AppConfig.isQABuild ? nil : CoreAudioOutputSystem()
  )

  /// Low enough to keep music out of a dictation, without the device's own mute.
  static let duckLevel: Float = 0.1

  private let output: OutputDeviceSource?
  private let queue = DispatchQueue(label: "WonderWhisper.SystemAudio", qos: .userInitiated)
  private let now: () -> TimeInterval
  private let sleep: (TimeInterval) -> Void
  private let lock = NSLock()
  private var generation = 0
  private var meetingCaptureActive = false
  /// The lowered output and its device; read and written on `queue` only.
  private var duck: OutputDuck?
  private var duckDevice: AudioDeviceID?

  init(
    output: OutputDeviceSource?,
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
  ) {
    self.output = output
    self.now = now
    self.sleep = sleep
  }

  func setMeetingCaptureActive(_ active: Bool) {
    lock.lock()
    meetingCaptureActive = active
    lock.unlock()
  }

  private var isMeetingCaptureActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return meetingCaptureActive
  }

  /// A dictation started: fade the speakers down. Returns at once.
  func beginRecordingHold() {
    let token = nextGeneration()
    queue.async { self.lower(token) }
  }

  /// The dictation ended (stopped, cancelled or failed to start): ease the volume back.
  /// Safe to call when nothing was lowered. A ramp in progress yields to the newest call, so a
  /// quick stop then start continues from the current level instead of fighting it.
  func endRecordingHold() {
    let token = nextGeneration()
    queue.async { self.restore(token) }
  }

  /// At quit: puts the volume back at once, waiting at most `timeout`.
  func restoreImmediatelyForQuit(timeout: TimeInterval = 0.5) {
    _ = nextGeneration()
    let done = DispatchSemaphore(value: 0)
    queue.async {
      self.duck?.restoreAtOnce()
      self.duck = nil
      done.signal()
    }
    _ = done.wait(timeout: .now() + timeout)
  }

  /// Waits for queued work to finish (tests).
  func waitUntilIdle() {
    queue.sync {}
  }

  private func nextGeneration() -> Int {
    lock.lock()
    defer { lock.unlock() }
    generation += 1
    return generation
  }

  private func isCurrent(_ token: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return generation == token
  }

  private func lower(_ token: Int) {
    guard isCurrent(token) else { return }
    guard !isMeetingCaptureActive else {
      AppLog.hotkeys.log("Output ducking skipped while a meeting records system audio")
      restore(token)
      return
    }
    let device = output?.defaultOutputID()
    if let duck, duck.userChanged() {
      AppLog.hotkeys.log("Output volume changed during the last dictation; not restoring it")
      self.duck = nil
    } else if let duck, duckDevice != device {
      // The output changed while it was easing back: finish that device, then lower the new one.
      // If the old device refuses, keep it for the retry at stop or quit and leave the new one.
      guard duck.restoreAtOnce() else {
        AppLog.hotkeys.error("Previous output refused its restore; retrying at the next stop")
        return
      }
      self.duck = nil
    }
    if duck == nil {
      guard let output, let device else {
        AppLog.hotkeys.log("Output ducking skipped: no default output")
        return
      }
      guard output.route(of: device) != .headphones else {
        AppLog.hotkeys.debug("Output ducking skipped: headphones")
        return
      }
      guard let control = output.volumeControl(of: device),
            let fresh = OutputDuck(control: control, now: now, sleep: sleep) else {
        AppLog.hotkeys.log("Output ducking skipped: the output has no volume control")
        return
      }
      duck = fresh
      duckDevice = device
    }
    guard let duck else { return }
    let result = duck.ramp(to: Self.duckLevel, over: OutputDuck.lowerDuration) { isCurrent(token) }
    switch result {
    case .failed:
      AppLog.hotkeys.error("Output ducking failed; volume put back")
      self.duck = nil
    case .done:
      queue.asyncAfter(deadline: .now() + OutputDuck.settle) { [weak self] in
        guard let self, self.duck === duck, self.isCurrent(token) else { return }
        duck.noteSettledReading()
      }
    case .userChanged:
      AppLog.hotkeys.log("Output volume changed during the fade; leaving it as set")
      self.duck = nil
    case .interrupted:
      break
    }
  }

  private func restore(_ token: Int) {
    guard let duck else { return }
    if duck.userChanged() {
      AppLog.hotkeys.log("Output volume changed while dictating; leaving it as set")
      self.duck = nil
      return
    }
    let result = duck.ramp(to: 1, over: OutputDuck.restoreDuration) { isCurrent(token) }
    if result != .interrupted { self.duck = nil }
  }
}

/// The real default output.
private struct CoreAudioOutputSystem: OutputDeviceSource {
  func defaultOutputID() -> AudioDeviceID? { CoreAudioProperty.defaultOutputDevice() }
  func route(of device: AudioDeviceID) -> OutputRoute { OutputRoute.of(device: device) }
  func volumeControl(of device: AudioDeviceID) -> OutputVolumeControl? {
    CoreAudioOutputVolume(device: device)
  }
}
