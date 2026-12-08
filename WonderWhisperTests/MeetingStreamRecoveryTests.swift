import Foundation
import ScreenCaptureKit
import Testing
@testable import WonderWhisper

struct MeetingStreamRecoveryTests {
  private func streamError(_ code: SCStreamError.Code) -> Error {
    NSError(domain: SCStreamErrorDomain, code: code.rawValue)
  }

  @Test func userAndPermissionStopsAreNotRetried() {
    #expect(MeetingStreamRecovery.isPermanent(streamError(.userStopped)))
    #expect(MeetingStreamRecovery.isPermanent(streamError(.userDeclined)))
    #expect(MeetingStreamRecovery.isPermanent(streamError(.missingEntitlements)))
  }

  @Test func systemAndDeviceStopsAreRetried() {
    #expect(!MeetingStreamRecovery.isPermanent(streamError(.systemStoppedStream)))
    #expect(!MeetingStreamRecovery.isPermanent(streamError(.failedToStartMicrophoneCapture)))
    #expect(!MeetingStreamRecovery.isPermanent(NSError(domain: "Other", code: -3817)))
    #expect(!MeetingStreamRecovery.isPermanent(MeetingStreamStalledError()))
  }

  @Test func restartsBackOffAndAreBounded() {
    let delays = (0..<6).map { MeetingStreamRecovery.delay(afterFailures: $0) }
    #expect(delays == [0.25, 0.5, 1, 2, 5, nil])
  }

  @Test func onlyAStreamThatRanLongEnoughResetsTheBackoff() {
    #expect(MeetingStreamRecovery.failuresBefore(previous: 3, uptime: 2) == 3)
    #expect(MeetingStreamRecovery.failuresBefore(previous: 3, uptime: 7.9) == 3)
    #expect(MeetingStreamRecovery.failuresBefore(previous: 3, uptime: 8) == 0)
  }

  @Test func systemDefaultMicrophoneLeavesTheChoiceToMacOS() {
    let configuration = SCStreamConfiguration()
    configuration.microphoneCaptureDeviceID = "stale-device"
    MeetingCaptureService.applyMicrophone(.systemDefault, to: configuration)
    #expect(configuration.microphoneCaptureDeviceID == nil)
  }
}
