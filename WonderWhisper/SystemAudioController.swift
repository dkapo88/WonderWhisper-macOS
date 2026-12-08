import Foundation
import CoreAudio
import AppKit

/// The default output's mute switch. The Core Audio version below is the only real one; tests
/// use a fake, so the suite never touches the Mac's output.
protocol OutputMuteSwitch {
  func defaultOutputDevice() -> AudioDeviceID?
  func isBluetooth(_ deviceID: AudioDeviceID) -> Bool
  func isMuted(_ deviceID: AudioDeviceID) -> Bool
  func setMuted(_ muted: Bool, for deviceID: AudioDeviceID) -> Bool
}

/// Mutes the default output while dictating. Mute and unmute run on a serial queue, so
/// recording never waits for them; only what this app muted is unmuted.
final class SystemAudioController {
  /// Test runs and QA builds never touch the Mac's output.
  static let shared = SystemAudioController(
    output: AppConfig.isTestRun || AppConfig.isQABuild ? nil : CoreAudioMuteSwitch()
  )

  private let output: OutputMuteSwitch?
  private let queue = DispatchQueue(label: "WonderWhisper.SystemAudio", qos: .userInitiated)
  // Read and written on `queue` only.
  private var wasMutedBeforeRecording: Bool = false
  private var shouldRestoreAfterMute = false
  private var mutedDeviceID: AudioDeviceID?
  private let meetingStateLock = NSLock()
  private var meetingCaptureActive = false

  init(output: OutputMuteSwitch?) {
    self.output = output
  }

  /// A meeting records system audio: a mute this app holds is lifted at once.
  func setMeetingCaptureActive(_ active: Bool) {
    meetingStateLock.lock()
    meetingCaptureActive = active
    meetingStateLock.unlock()
    if active {
      queue.async { self.unmuteSystemAudio() }
    }
  }

  private var isMeetingCaptureActive: Bool {
    meetingStateLock.lock()
    defer { meetingStateLock.unlock() }
    return meetingCaptureActive
  }

  /// A dictation started: mute the output. Returns at once.
  func beginRecordingHold() {
    queue.async { self.muteSystemAudio() }
  }

  /// The dictation ended (stopped, cancelled or failed to start): unmute what this app muted.
  func endRecordingHold() {
    queue.async { self.unmuteSystemAudio() }
  }

  /// At quit: unmute now, waiting at most `timeout`.
  func restoreImmediatelyForQuit(timeout: TimeInterval = 0.5) {
    let done = DispatchSemaphore(value: 0)
    queue.async {
      self.unmuteSystemAudio()
      done.signal()
    }
    _ = done.wait(timeout: .now() + timeout)
  }

  /// Waits for queued mute work to finish (tests).
  func waitUntilIdle() {
    queue.sync {}
  }

  private func muteSystemAudio() {
    if shouldRestoreAfterMute {
      unmuteSystemAudio()
      guard !shouldRestoreAfterMute else { return }
    }
    mutedDeviceID = nil
    guard !isMeetingCaptureActive else {
      AppLog.hotkeys.log(
        "Auto-mute suppressed while meeting capture is recording system audio"
      )
      return
    }
    guard let output else {
      AppLog.hotkeys.log("Auto-mute skipped: no output control in this build")
      return
    }
    guard let deviceID = output.defaultOutputDevice() else {
      AppLog.hotkeys.error("Failed to get default output device for muting")
      return
    }
    guard !output.isBluetooth(deviceID) else {
      AppLog.hotkeys.log("Auto-mute suppressed for current output device (Bluetooth)")
      return
    }

    wasMutedBeforeRecording = output.isMuted(deviceID)
    let ok = output.setMuted(true, for: deviceID)
    if ok {
      shouldRestoreAfterMute = true
      mutedDeviceID = deviceID
    }
    AppLog.hotkeys.log("System audio muted. wasMuted: \(self.wasMutedBeforeRecording), ok: \(ok)")
  }

  private func unmuteSystemAudio() {
    guard shouldRestoreAfterMute, let deviceID = mutedDeviceID, let output else { return }

    var restorationComplete = false
    if !wasMutedBeforeRecording {
      let ok = output.setMuted(false, for: deviceID)
      restorationComplete = ok
      AppLog.hotkeys.log("System audio unmuted ok: \(ok)")
    } else {
      AppLog.hotkeys.log("System audio was already muted before recording, keeping it muted")
      restorationComplete = true
    }

    if restorationComplete {
      shouldRestoreAfterMute = false
      mutedDeviceID = nil
    } else {
      AppLog.hotkeys.error("System audio restore failed; retaining the original device for retry")
    }
  }
}

/// The real default output's mute switch.
private struct CoreAudioMuteSwitch: OutputMuteSwitch {
  func defaultOutputDevice() -> AudioDeviceID? {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
    )
    guard status == noErr else { return nil }
    return deviceID
  }

  /// Classic Bluetooth or Bluetooth LE: headphones that do not bleed into the microphone.
  func isBluetooth(_ deviceID: AudioDeviceID) -> Bool {
    var transportType = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = outputAddress(kAudioDevicePropertyTransportType)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
    return status == noErr && (transportType == kAudioDeviceTransportTypeBluetooth
      || transportType == kAudioDeviceTransportTypeBluetoothLE)
  }

  func isMuted(_ deviceID: AudioDeviceID) -> Bool {
    var mute = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = outputAddress(kAudioDevicePropertyMute)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &mute)
    return status == noErr && mute != 0
  }

  func setMuted(_ muted: Bool, for deviceID: AudioDeviceID) -> Bool {
    var mute = UInt32(muted ? 1 : 0)
    var address = outputAddress(kAudioDevicePropertyMute)
    let status = AudioObjectSetPropertyData(
      deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute
    )
    if status != noErr {
      AppLog.hotkeys.error("Failed to set mute state: \(status)")
    }
    return status == noErr
  }

  private func outputAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
  }
}
