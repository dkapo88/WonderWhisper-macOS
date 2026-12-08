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

  @Test func systemDefaultMicrophoneLeavesTheChoiceToMacOS() {
    let configuration = SCStreamConfiguration()
    configuration.microphoneCaptureDeviceID = "stale-device"
    MeetingCaptureService.applyMicrophone(.systemDefault, to: configuration)
    #expect(configuration.microphoneCaptureDeviceID == nil)
  }

  // MARK: - Recovery through the capture service, with fake streams

  @Test func stopDuringBackoffLeavesTheNextMeetingItsOwnRecovery() async throws {
    let harness = try Harness(delays: [0.3, 0.3, 0.3, 0.3, 0.3])
    let runA = FakeStreams()
    try await harness.service.startStream(using: runA.make)
    harness.service.handleStreamStop(runA.made[0], error: Self.transient)
    _ = await harness.service.stop()

    harness.prepare()
    let runB = FakeStreams()
    try await harness.service.startStream(using: runB.make)
    harness.service.handleStreamStop(runB.made[0], error: Self.transient)
    try await waitUntil { runB.made.count == 2 && harness.service.currentStream === runB.made[1] }

    try await Task.sleep(nanoseconds: 400_000_000)
    #expect(runA.made.count == 1)
    #expect(runB.made.count == 2)
    #expect(harness.errors.all.isEmpty)
    _ = await harness.service.stop()
  }

  @Test func aLateErrorFromTheOldRunsReplacementNeverReachesTheNextMeeting() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let runA = FakeStreams(gateReplacements: true)
    try await harness.service.startStream(using: runA.make)
    harness.service.handleStreamStop(runA.made[0], error: Self.transient)
    try await waitUntil { runA.made.count == 2 && runA.made[1].startCalled }

    _ = await harness.service.stop()
    #expect(runA.made[1].stopCalled)

    harness.prepare()
    let runB = FakeStreams()
    try await harness.service.startStream(using: runB.make)
    runA.made[1].releaseStart()
    let userStopped = NSError(
      domain: SCStreamErrorDomain,
      code: SCStreamError.Code.userStopped.rawValue
    )
    harness.service.handleStreamStop(runA.made[1], error: userStopped)
    try await Task.sleep(nanoseconds: 200_000_000)

    #expect(harness.errors.all.isEmpty)
    #expect(harness.service.currentStream === runB.made[0])
    #expect(!harness.service.acceptsBuffer(from: runA.made[1], isMicrophone: true))
    #expect(harness.service.acceptsBuffer(from: runB.made[0], isMicrophone: true))
    _ = await harness.service.stop()
  }

  @Test func aPermanentStopFromAReplacementStillStartingEndsTheMeeting() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(gateReplacements: true)
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    try await waitUntil { streams.made.count == 2 && streams.made[1].startCalled }

    let userStopped = NSError(
      domain: SCStreamErrorDomain,
      code: SCStreamError.Code.userStopped.rawValue
    )
    harness.service.handleStreamStop(streams.made[1], error: userStopped)
    #expect(harness.errors.all.count == 1)
    streams.made[1].releaseStart()
    try await waitUntil { streams.made[1].stopCalled }

    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(harness.service.currentStream == nil)
    #expect(streams.made.count == 2)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aUserStopWhileTheFirstStreamStartsLeavesNoStallWatch() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01], stallTimeout: 0.15)
    let streams = FakeStreams(gateFirst: true)
    let starting = Task { try await harness.service.startStream(using: streams.make) }
    try await waitUntil { streams.made.count == 1 && streams.made[0].startCalled }

    harness.service.handleStreamStop(streams.made[0], error: Self.userStopped)
    streams.made[0].releaseStart()
    try await starting.value
    try await Task.sleep(nanoseconds: 400_000_000)
    #expect(streams.made.count == 1)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aFailedFirstStartFallsBackOnceAndRetiresTheFailedStream() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(firstStartError: Self.transient)
    var fellBackCalls = 0
    let fellBack = try await harness.service.startStream(
      using: streams.make,
      fallBack: { fellBackCalls += 1 }
    )
    #expect(fellBack)
    #expect(fellBackCalls == 1)
    #expect(streams.made.count == 2)
    #expect(streams.made[0].stopCalled)
    #expect(harness.service.currentStream === streams.made[1])

    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    #expect(!harness.service.acceptsBuffer(from: streams.made[0], isMicrophone: true))
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(streams.made.count == 2)
    #expect(harness.errors.all.isEmpty)
    _ = await harness.service.stop()
  }

  @Test func aUserStopDuringTheFirstStartDoesNotFallBack() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(firstStartError: Self.userStopped)
    var fellBackCalls = 0
    await #expect(throws: (any Error).self) {
      try await harness.service.startStream(using: streams.make, fallBack: { fellBackCalls += 1 })
    }
    #expect(fellBackCalls == 0)
    #expect(streams.made.count == 1)
    _ = await harness.service.stop()
  }

  @Test func stopAfterAPermanentErrorStillReleasesTheMeeting() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.userStopped)
    #expect(harness.errors.all.count == 1)
    #expect(harness.service.isCapturing)

    _ = await harness.service.stop()
    #expect(streams.made[0].stopCalled)
    #expect(!harness.service.isCapturing)
  }

  @Test func aUserStopDuringBackoffStartsNoNewStream() async throws {
    let harness = try Harness(delays: [0.3, 0.3, 0.3, 0.3, 0.3])
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    harness.service.handleStreamStop(streams.made[0], error: Self.userStopped)

    try await Task.sleep(nanoseconds: 500_000_000)
    #expect(streams.made.count == 1)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aUserStopThenAFailedReplacementStartStartsNoOther() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(gateReplacements: true, replacementStartError: Self.transient)
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    try await waitUntil { streams.made.count == 2 && streams.made[1].startCalled }

    harness.service.handleStreamStop(streams.made[1], error: Self.userStopped)
    streams.made[1].releaseStart()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(streams.made.count == 2)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aFailedStreamNoLongerCountsOnceRecoveryBegins() async throws {
    let harness = try Harness(delays: [0.05, 0.05], stallTimeout: 0.15)
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    #expect(!harness.service.acceptsBuffer(from: streams.made[0], isMicrophone: true))

    try await waitUntil { !harness.errors.all.isEmpty }
    try await Task.sleep(nanoseconds: 500_000_000)
    #expect(streams.made.count == 3)
    #expect(harness.service.currentStream == nil)
    #expect(streams.made.allSatisfy { $0.stopCount <= 1 })
    _ = await harness.service.stop()
  }

  @Test func aReplacementThatNeverDeliversAudioExhaustsAfterFiveAttempts() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01], stallTimeout: 0.15)
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)
    try await waitUntil { !harness.errors.all.isEmpty }

    try await Task.sleep(nanoseconds: 500_000_000)
    #expect(streams.made.count == 6)
    #expect(harness.errors.all.count == 1)
    #expect(harness.errors.all.first is MeetingStreamStalledError)
    _ = await harness.service.stop()
  }

  @Test func aPermanentErrorStartingAReplacementEndsRecoveryAtOnce() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(
      replacementStartError: NSError(
        domain: SCStreamErrorDomain,
        code: SCStreamError.Code.userDeclined.rawValue
      )
    )
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    try await waitUntil { !harness.errors.all.isEmpty }

    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(streams.made.count == 2)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  private static let userStopped = NSError(
    domain: SCStreamErrorDomain,
    code: SCStreamError.Code.userStopped.rawValue
  )

  private static let transient = NSError(
    domain: SCStreamErrorDomain,
    code: SCStreamError.Code.systemStoppedStream.rawValue
  )

  private func waitUntil(
    timeout: TimeInterval = 30,
    _ condition: () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      try #require(Date() < deadline, "timed out")
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }
}

private final class Harness {
  let service: MeetingCaptureService
  let errors = Recorded<Error>()
  private let directory: URL

  init(delays: [TimeInterval], stallTimeout: TimeInterval = 60) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MeetingStreamRecoveryTests-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    service = MeetingCaptureService(
      systemTap: IdleSystemTap(),
      streamRetryDelays: delays,
      microphoneStallTimeout: stallTimeout
    )
    prepare()
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  func prepare() {
    let errors = self.errors
    service.prepareRecording(
      directory: directory,
      onChunk: { _ in },
      onError: { errors.append($0) }
    )
  }
}

private final class IdleSystemTap: MeetingSystemAudioTapping {
  var samplesHandler: HWSystemAudioTapSamplesHandler?
  func start(withProcessIDs processIDs: [NSNumber]) throws {}
  func stop() {}
}

private final class FakeStream: MeetingCaptureStream, @unchecked Sendable {
  private let lock = NSLock()
  private var gate: CheckedContinuation<Void, Never>?
  private var released = false
  private var _startCalled = false
  private var _stopCount = 0
  let gated: Bool
  let startError: Error?

  init(gated: Bool, startError: Error?) {
    self.gated = gated
    self.startError = startError
  }

  var startCalled: Bool { lock.withLock { _startCalled } }
  var stopCalled: Bool { stopCount > 0 }
  var stopCount: Int { lock.withLock { _stopCount } }

  func startCapture() async throws {
    lock.withLock { _startCalled = true }
    if gated {
      await withCheckedContinuation { continuation in
        let resumeNow = lock.withLock { () -> Bool in
          if released { return true }
          gate = continuation
          return false
        }
        if resumeNow { continuation.resume() }
      }
    }
    if let startError { throw startError }
  }

  func stopCapture() async throws { lock.withLock { _stopCount += 1 } }

  func releaseStart() {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      released = true
      defer { gate = nil }
      return gate
    }
    continuation?.resume()
  }
}

/// Makes the first stream of a run, then replacements as recovery asks for them.
private final class FakeStreams: @unchecked Sendable {
  private let lock = NSLock()
  private var streams: [FakeStream] = []
  private let gateFirst: Bool
  private let gateReplacements: Bool
  private let firstStartError: Error?
  private let replacementStartError: Error?

  init(
    gateFirst: Bool = false,
    gateReplacements: Bool = false,
    firstStartError: Error? = nil,
    replacementStartError: Error? = nil
  ) {
    self.gateFirst = gateFirst
    self.firstStartError = firstStartError
    self.gateReplacements = gateReplacements
    self.replacementStartError = replacementStartError
  }

  var made: [FakeStream] { lock.withLock { streams } }

  func make() throws -> MeetingCaptureStream {
    lock.withLock {
      let isReplacement = !streams.isEmpty
      let stream = FakeStream(
        gated: isReplacement ? gateReplacements : gateFirst,
        startError: isReplacement ? replacementStartError : firstStartError
      )
      streams.append(stream)
      return stream
    }
  }
}

private final class Recorded<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Value] = []
  var all: [Value] { lock.withLock { values } }
  func append(_ value: Value) { lock.withLock { values.append(value) } }
}
