import Foundation
import Testing
@testable import WonderWhisper

struct MeetingCallInputTests {
  @Test func picksTheCallAppMicrophoneWhenItIsListed() {
    let uid = MeetingDetector.firstSelectableInputUID(
      ["headset-mic", "built-in-mic"],
      available: ["built-in-mic", "headset-mic"]
    )
    #expect(uid == "headset-mic")
  }

  @Test func skipsAggregatesAndDevicesThatAreNotListed() {
    let uid = MeetingDetector.firstSelectableInputUID(
      ["CADefaultDeviceAggregate-1234-0", "unplugged-mic", "built-in-mic"],
      available: ["CADefaultDeviceAggregate-1234-0", "built-in-mic"]
    )
    #expect(uid == "built-in-mic")
  }

  @Test func noUsableCallMicrophoneLeavesTheChoiceAlone() {
    #expect(MeetingDetector.firstSelectableInputUID([], available: ["built-in-mic"]) == nil)
    #expect(MeetingDetector.firstSelectableInputUID(["gone"], available: ["built-in-mic"]) == nil)
  }
}
