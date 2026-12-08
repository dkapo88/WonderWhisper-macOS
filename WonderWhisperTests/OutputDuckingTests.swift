import Foundation
import CoreAudio
import Testing
@testable import WonderWhisper

/// A pretend output volume: no Core Audio, so the Mac's real volume is never touched.
private final class FakeVolume: OutputVolumeControl {
  var values: [Float]
  var failReads = false
  var failWrites = false
  /// Runs after each write, like a user pressing a volume key mid-fade.
  var afterWrite: ((FakeVolume) -> Void)?
  var isStepped = false
  var writes = 0
  var reads = 0
  var failOnWrite: Int?
  /// Rounds what the device reports, like a Bluetooth or USB device with coarse steps.
  var readQuantum: Float?

  init(_ values: [Float]) { self.values = values }

  func read() -> [Float]? {
    reads += 1
    if failReads { return nil }
    guard let q = readQuantum else { return values }
    return values.map { ($0 / q).rounded() * q }
  }

  func write(_ newValues: [Float]) -> Bool {
    writes += 1
    if failWrites || writes == failOnWrite { return false }
    values = newValues
    afterWrite?(self)
    return true
  }
}

private final class FakeClock {
  var time: TimeInterval = 100
  func sleep(_ seconds: TimeInterval) { time += seconds }
}

private final class FakeOutput: OutputDeviceSource {
  var current: AudioDeviceID = 1
  var routes: [AudioDeviceID: OutputRoute]
  var controls: [AudioDeviceID: OutputVolumeControl]

  init(route: OutputRoute, control: OutputVolumeControl) {
    routes = [1: route]
    controls = [1: control]
  }

  func defaultOutputID() -> AudioDeviceID? { current }
  func route(of device: AudioDeviceID) -> OutputRoute { routes[device] ?? .unknown }
  func volumeControl(of device: AudioDeviceID) -> OutputVolumeControl? { controls[device] }
}

private func approx(_ a: [Float], _ b: [Float]) -> Bool {
  a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.0001 }
}

struct OutputRouteClassifierTests {
  @Test func bluetoothBluetoothLEAndHeadphoneJackAreHeadphones() {
    #expect(OutputRoute.classify(
      transportType: kAudioDeviceTransportTypeBluetooth, dataSource: nil, uid: "a") == .headphones)
    #expect(OutputRoute.classify(
      transportType: kAudioDeviceTransportTypeBluetoothLE, dataSource: nil, uid: "a") == .headphones)
    #expect(OutputRoute.classify(
      transportType: kAudioDeviceTransportTypeBuiltIn,
      dataSource: OutputRoute.headphoneJackDataSource, uid: "BuiltInSpeakerDevice") == .headphones)
    #expect(OutputRoute.classify(
      transportType: nil, dataSource: nil, uid: "BuiltInHeadphoneOutputDevice") == .headphones)
  }

  @Test func speakersUSBAndUnreadableOutputsAreQuieted() {
    let internalSpeaker: UInt32 = 0x6973_706B // 'ispk'
    #expect(OutputRoute.classify(
      transportType: kAudioDeviceTransportTypeBuiltIn, dataSource: internalSpeaker,
      uid: "BuiltInSpeakerDevice") == .speakers)
    #expect(OutputRoute.classify(
      transportType: kAudioDeviceTransportTypeUSB, dataSource: nil, uid: "usb-1") == .speakers)
    #expect(OutputRoute.classify(transportType: nil, dataSource: nil, uid: nil) == .unknown)
  }
}

struct OutputVolumeChoiceTests {
  @Test func settableChannelsAreUsedAndAbsentOnesSkipped() {
    let choice = OutputVolumeChoice.choose(
      channels: [.settable, .settable, .absent, .absent],
      mainScalar: .absent, virtualMain: .settable, mute: .settable)
    #expect(choice == .channels([1, 2]))
  }

  @Test func aReadOnlyChannelFallsBackToVirtualMainVolume() {
    let choice = OutputVolumeChoice.choose(
      channels: [.settable, .readOnly], mainScalar: .settable, virtualMain: .settable, mute: .settable)
    #expect(choice == .virtualMain)
  }

  @Test func withoutChannelVolumesTheMainScalarThenVirtualMainThenMuteIsUsed() {
    #expect(OutputVolumeChoice.choose(
      channels: [], mainScalar: .settable, virtualMain: .settable, mute: .settable) == .mainScalar)
    #expect(OutputVolumeChoice.choose(
      channels: [.absent], mainScalar: .absent, virtualMain: .settable, mute: .settable) == .virtualMain)
    #expect(OutputVolumeChoice.choose(
      channels: [], mainScalar: .readOnly, virtualMain: .absent, mute: .settable) == .mute)
    #expect(OutputVolumeChoice.choose(
      channels: [], mainScalar: .absent, virtualMain: .absent, mute: .absent) == .none)
  }
}

struct OutputDuckTests {
  private func makeDuck(_ volume: FakeVolume, _ clock: FakeClock) -> OutputDuck? {
    OutputDuck(control: volume, now: { clock.time }, sleep: clock.sleep)
  }

  @Test func rampKeepsTheBalanceAndRestoresTheOriginals() throws {
    let volume = FakeVolume([0.3, 0.8])
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    #expect(duck.ramp(to: 0.2, over: OutputDuck.lowerDuration) { true } == .done)
    #expect(approx(volume.values, [0.06, 0.16]))
    #expect(volume.writes == 8) // 120 ms in 16 ms steps
    clock.time += 5
    #expect(!duck.userChanged())
    #expect(duck.ramp(to: 1, over: OutputDuck.restoreDuration) { true } == .done)
    #expect(volume.values == [0.3, 0.8])
  }

  @Test func aVolumeTheUserChangedIsNotOverwritten() throws {
    let volume = FakeVolume([0.5])
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    // Within the settle window a late readback from inside the ramp is not a change...
    volume.values = [0.3]
    #expect(!duck.userChanged())
    // ...but a value outside it is, even right after the fade.
    volume.values = [0.7]
    #expect(duck.userChanged())
    volume.values = [0.3]
    clock.time += 1
    #expect(duck.userChanged())
  }

  @Test func aFailedWritePutsEveryChannelBack() throws {
    let volume = FakeVolume([0.4, 0.6])
    let duck = try #require(makeDuck(volume, FakeClock()))
    volume.failOnWrite = 3
    #expect(duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true } == .failed)
    #expect(volume.values == [0.4, 0.6])
    #expect(duck.factor == 1)
  }

  @Test func aRoundedReadbackSettlesWithoutLookingLikeAManualChange() throws {
    let volume = FakeVolume([0.5])
    volume.readQuantum = 1 / 16
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    clock.time += OutputDuck.settle
    let readsBefore = volume.reads
    duck.noteSettledReading()
    #expect(volume.reads == readsBefore + 1)
    clock.time += 10
    #expect(!duck.userChanged())
  }

  @Test func aManualChangeBeforeTheSettledReadIsStillKept() throws {
    let volume = FakeVolume([0.5])
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    volume.values = [0.9]
    clock.time += OutputDuck.settle
    duck.noteSettledReading()
    #expect(duck.userChanged())
  }

  @Test func aVolumeSetDuringARampStopsIt() throws {
    let volume = FakeVolume([0.5])
    let duck = try #require(makeDuck(volume, FakeClock()))
    volume.afterWrite = { if $0.writes == 2 { $0.values = [0.9] } }
    #expect(duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true } == .userChanged)
    #expect(volume.values == [0.9])
  }

  @Test func anOutputRefusingEveryWriteKeepsTheOriginalForALaterRetry() throws {
    let volume = FakeVolume([0.5])
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    volume.failWrites = true
    #expect(duck.ramp(to: 1, over: OutputDuck.restoreDuration) { true } == .interrupted)
    volume.failWrites = false
    clock.time += 1
    duck.restoreAtOnce()
    #expect(volume.values == [0.5])
  }

  @Test func aFailedReadKeepsTheOriginalForRestoring() throws {
    let volume = FakeVolume([0.5])
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    clock.time += 1
    volume.failReads = true
    #expect(!duck.userChanged())
    volume.failReads = false
    #expect(duck.ramp(to: 1, over: OutputDuck.restoreDuration) { true } == .done)
    #expect(volume.values == [0.5])
  }

  @Test func aFreshMuteIsNotMistakenForAManualChange() throws {
    let volume = FakeVolume([1])
    volume.isStepped = true
    let duck = try #require(makeDuck(volume, FakeClock()))
    _ = duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true }
    #expect(volume.values == [0])
    #expect(!duck.userChanged())
  }

  @Test func aMuteSwitchIsWrittenOnceAndAnEarlierMuteIsKept() throws {
    let volume = FakeVolume([0]) // already muted before dictation
    volume.isStepped = true
    let clock = FakeClock()
    let duck = try #require(makeDuck(volume, clock))
    #expect(duck.ramp(to: 0.1, over: OutputDuck.lowerDuration) { true } == .done)
    #expect(volume.writes == 1)
    clock.time += 1
    _ = duck.ramp(to: 1, over: OutputDuck.restoreDuration) { true }
    #expect(volume.values == [0])
  }
}

struct SystemAudioControllerTests {
  private func makeController(
    _ output: FakeOutput, _ clock: FakeClock
  ) -> SystemAudioController {
    SystemAudioController(output: output, now: { clock.time }, sleep: clock.sleep)
  }

  @Test func speakersFadeDownAndBackWithoutBlockingTheCaller() {
    let volume = FakeVolume([0.5, 0.5])
    let clock = FakeClock()
    let controller = makeController(FakeOutput(route: .speakers, control: volume), clock)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    #expect(approx(volume.values, [0.05, 0.05]))
    // Held: nothing reads or writes until the dictation ends.
    clock.time += 5
    let writes = volume.writes
    controller.waitUntilIdle()
    #expect(volume.writes == writes)
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(volume.values == [0.5, 0.5])
  }

  @Test func headphonesAreLeftAlone() {
    let volume = FakeVolume([0.5])
    let controller = makeController(FakeOutput(route: .headphones, control: volume), FakeClock())
    controller.beginRecordingHold()
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(volume.writes == 0)
  }

  @Test func nothingIsLoweredDuringAMeeting() {
    let volume = FakeVolume([0.5])
    let controller = makeController(FakeOutput(route: .speakers, control: volume), FakeClock())
    controller.setMeetingCaptureActive(true)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    #expect(volume.writes == 0)
  }

  @Test func aManualChangeDuringDictationIsKeptOnRelease() {
    let volume = FakeVolume([0.5])
    let clock = FakeClock()
    let controller = makeController(FakeOutput(route: .speakers, control: volume), clock)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    clock.time += 2
    volume.values = [0.9]
    controller.endRecordingHold()
    controller.waitUntilIdle()
    #expect(volume.values == [0.9])
  }

  @Test func aNewDefaultOutputIsLoweredAfterAnInterruptedRestore() {
    let speakers = FakeVolume([0.5])
    let display = FakeVolume([0.5])
    let clock = FakeClock()
    let output = FakeOutput(route: .speakers, control: speakers)
    output.routes[2] = .speakers
    output.controls[2] = display
    let controller = makeController(output, clock)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    // Switch outputs, then start again while the old one is still lowered (its restore was
    // interrupted): the old device goes back and the new one is lowered.
    output.current = 2
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    #expect(speakers.values == [0.5])
    #expect(approx(display.values, [0.05]))
  }

  @Test func aPreviousOutputRefusingItsRestoreIsKeptForTheRetry() {
    let speakers = FakeVolume([0.5])
    let display = FakeVolume([0.5])
    let clock = FakeClock()
    let output = FakeOutput(route: .speakers, control: speakers)
    output.routes[2] = .speakers
    output.controls[2] = display
    let controller = makeController(output, clock)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    output.current = 2
    speakers.failWrites = true
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    speakers.failWrites = false
    clock.time += 1
    controller.restoreImmediatelyForQuit()
    #expect(speakers.values == [0.5])
    #expect(display.writes == 0)
  }

  @Test func quitRestoresAtOnce() {
    let volume = FakeVolume([0.4])
    let clock = FakeClock()
    let controller = makeController(FakeOutput(route: .speakers, control: volume), clock)
    controller.beginRecordingHold()
    controller.waitUntilIdle()
    clock.time += 1
    controller.restoreImmediatelyForQuit()
    #expect(volume.values == [0.4])
  }

  @Test func theSharedControllerHasNoRealOutputInTests() {
    // `shared` is built without a device source under test, so nothing here can change the
    // Mac's volume; a begin/end pair is a no-op.
    SystemAudioController.shared.beginRecordingHold()
    SystemAudioController.shared.endRecordingHold()
    SystemAudioController.shared.waitUntilIdle()
  }
}
