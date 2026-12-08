import CoreAudio
import Foundation
import Testing
@testable import WonderWhisper

/// Dictation microphone routing with made-up devices (no real audio hardware).
struct DictationInputRouteTests {
  private typealias Device = DictationInputRoute.Device
  private let macMic = Device(uid: "mac-mic", route: .builtInMic)
  private let headset = Device(uid: "headset", route: .bluetooth)
  private let usbMic = Device(uid: "usb-mic", route: .other)
  private let phone = Device(uid: "phone", route: .virtualOrContinuity)
  private let aggregate = Device(uid: "aggregate", route: .virtualOrContinuity)

  private func resolve(
    _ devices: [Device], default systemUID: String?, priorities: [String] = [], lidClosed: Bool = false
  ) -> String? {
    DictationInputRoute.resolve(
      priorityUIDs: priorities, devices: devices, systemDefaultUID: systemUID, lidClosed: lidClosed
    )
  }

  @Test func aBluetoothDefaultIsPassedOverForTheMacMic() {
    #expect(resolve([macMic, headset], default: "headset") == "mac-mic")
  }

  @Test func aNonBluetoothDefaultIsKept() {
    #expect(resolve([macMic, headset, usbMic], default: "usb-mic") == "usb-mic")
    #expect(resolve([macMic, headset], default: "mac-mic") == "mac-mic")
    #expect(resolve([macMic, phone], default: "phone") == "phone")
  }

  @Test func withTheLidClosedAWiredMicStandsInForTheHeadset() {
    #expect(resolve([macMic, headset, usbMic], default: "headset", lidClosed: true) == "usb-mic")
  }

  @Test func virtualAndContinuityInputsAreNeverStandIns() {
    #expect(resolve([macMic, headset, phone, aggregate], default: "headset", lidClosed: true) == "headset")
    #expect(resolve([headset, phone], default: "headset") == "headset")
  }

  @Test func aClosedLidSkipsTheBuiltInDefault() {
    #expect(resolve([macMic, usbMic], default: "mac-mic", lidClosed: true) == "usb-mic")
    // A headset beats recording the closed lid's silence.
    #expect(resolve([macMic, headset], default: "mac-mic", lidClosed: true) == "headset")
    // Nothing else: keep the default rather than record from no device.
    #expect(resolve([macMic], default: "mac-mic", lidClosed: true) == "mac-mic")
  }

  @Test func anExplicitlyChosenHeadsetIsAlwaysUsed() {
    #expect(resolve([macMic, headset], default: "mac-mic", priorities: ["headset", "mac-mic"]) == "headset")
    #expect(resolve([macMic, headset], default: "headset", priorities: ["headset"]) == "headset")
  }

  @Test func anExplicitListSkipsTheMacMicWhileTheLidIsClosed() {
    let order = ["mac-mic", "headset"]
    #expect(resolve([macMic, headset], default: "mac-mic", priorities: order, lidClosed: true) == "headset")
    #expect(resolve([macMic, headset], default: "mac-mic", priorities: order) == "mac-mic")
  }

  @Test func anExplicitListWithNothingAvailableFollowsTheDefaultRules() {
    #expect(resolve([macMic, headset], default: "headset", priorities: ["gone"]) == "mac-mic")
  }

  @Test func noInputsMeansNoMicrophone() {
    #expect(resolve([], default: nil) == nil)
  }

  @Test func transportsAreClassified() {
    let route = DictationInputRoute.route(transport:uid:dataSource:)
    let builtIn = kAudioDeviceTransportTypeBuiltIn
    #expect(route(builtIn, "BuiltInMicrophoneDevice", nil) == .builtInMic)
    #expect(route(builtIn, "BuiltInHeadphoneInputDevice", nil) == .other)
    #expect(route(builtIn, "AppleHDAEngineInput:1B,0,1,0:1", DictationInputRoute.fourCC("imic")) == .builtInMic)
    #expect(route(builtIn, "AppleHDAEngineInput:1B,0,1,0:1", DictationInputRoute.fourCC("emic")) == .other)
    #expect(route(builtIn, "AppleHDAEngineInput:1B,0,1,0:1", DictationInputRoute.fourCC("line")) == .other)
    #expect(route(kAudioDeviceTransportTypeBluetooth, "00-11-22:input", nil) == .bluetooth)
    #expect(route(kAudioDeviceTransportTypeBluetoothLE, "le-device", nil) == .bluetooth)
    #expect(route(kAudioDeviceTransportTypeAggregate, "agg", nil) == .virtualOrContinuity)
    #expect(route(kAudioDeviceTransportTypeAutoAggregate, "auto", nil) == .virtualOrContinuity)
    #expect(route(kAudioDeviceTransportTypeVirtual, "virtual", nil) == .virtualOrContinuity)
    #expect(route(kAudioDeviceTransportTypeContinuityCaptureWired, "ccwd", nil) == .virtualOrContinuity)
    #expect(route(kAudioDeviceTransportTypeContinuityCaptureWireless, "ccwl", nil) == .virtualOrContinuity)
    #expect(route(kAudioDeviceTransportTypeUSB, "usb", nil) == .other)
  }
}
