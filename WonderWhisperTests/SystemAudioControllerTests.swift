import Foundation
import CoreAudio
import Testing
@testable import WonderWhisper

/// A pretend output mute switch: no Core Audio, so the Mac's real output is never touched.
private final class FakeMuteSwitch: OutputMuteSwitch {
  var device: AudioDeviceID? = 7
  var bluetooth = false
  var muted = false
  var failUnmute = false
  var setCalls = 0

  func defaultOutputDevice() -> AudioDeviceID? { device }
  func isBluetooth(_ deviceID: AudioDeviceID) -> Bool { bluetooth }
  func isMuted(_ deviceID: AudioDeviceID) -> Bool { muted }
  func setMuted(_ muted: Bool, for deviceID: AudioDeviceID) -> Bool {
    setCalls += 1
    if !muted && failUnmute { return false }
    self.muted = muted
    return true
  }
}

struct SystemAudioControllerTests {
  @Test func muteAndUnmuteRunOffTheCallersThread() {
    let output = FakeMuteSwitch()
    let controller = SystemAudioController(output: output)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    #expect(output.muted)
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(!output.muted)
  }

  @Test func anOutputAlreadyMutedStaysMuted() {
    let output = FakeMuteSwitch()
    output.muted = true
    let controller = SystemAudioController(output: output)
    controller.beginRecordingHold()
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(output.muted)
  }

  @Test func bluetoothOutputIsLeftAlone() {
    let output = FakeMuteSwitch()
    output.bluetooth = true
    let controller = SystemAudioController(output: output)
    controller.beginRecordingHold()
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(output.setCalls == 0)
  }

  @Test func nothingIsMutedDuringAMeeting() {
    let output = FakeMuteSwitch()
    let controller = SystemAudioController(output: output)
    controller.setMeetingCaptureActive(true)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    #expect(output.setCalls == 0)
  }

  @Test func aMeetingStartingMidDictationLiftsTheMute() {
    let output = FakeMuteSwitch()
    let controller = SystemAudioController(output: output)
    controller.beginRecordingHold()
    controller.setMeetingCaptureActive(true)
    controller.waitUntilIdle()
    #expect(!output.muted)
    // The dictation's own end then has nothing left to undo.
    let calls = output.setCalls
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(output.setCalls == calls)
  }

  @Test func aFailedUnmuteIsRetriedAtQuit() {
    let output = FakeMuteSwitch()
    let controller = SystemAudioController(output: output)
    controller.beginRecordingHold()
    output.failUnmute = true
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(output.muted)
    output.failUnmute = false
    controller.restoreImmediatelyForQuit()
    #expect(!output.muted)
  }

  @Test func theSharedControllerHasNoRealOutputInTests() {
    // Built without a mute switch under test, so a begin/end pair cannot touch the Mac.
    SystemAudioController.shared.beginRecordingHold()
    SystemAudioController.shared.endRecordingHold()
    SystemAudioController.shared.waitUntilIdle()
  }
}
