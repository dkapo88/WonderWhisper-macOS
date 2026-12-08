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
  //
  // These wait on signals from the fakes and the service, never on a clock: the full suite runs
  // in parallel and a busy machine can hold any task back for many seconds. Backoff waits go
  // through `Backoff`, which the test opens. The stall watch uses the real timer only in the
  // tests about stalls, and they wait for its outcome rather than for a time.

  @Test func stopDuringBackoffLeavesTheNextMeetingItsOwnRecovery() async throws {
    let backoff = Backoff(open: false)
    let harness = try Harness(delays: [0.3, 0.3, 0.3, 0.3, 0.3], backoff: backoff)
    let runA = FakeStreams()
    try await harness.service.startStream(using: runA.make)
    harness.service.handleStreamStop(runA.made[0], error: Self.transient)
    await backoff.waitForWaits(1)
    _ = await harness.service.stop()

    harness.prepare()
    let runB = FakeStreams()
    try await harness.service.startStream(using: runB.make)
    harness.service.handleStreamStop(runB.made[0], error: Self.transient)
    await backoff.waitForWaits(2)

    backoff.open()
    await harness.service.streamRecoveriesFinished()
    #expect(runA.made.count == 1)
    #expect(runB.made.count == 2)
    #expect(harness.service.currentStream === runB.made[1])
    #expect(harness.errors.all.isEmpty)
    _ = await harness.service.stop()
  }

  @Test func aLateErrorFromTheOldRunsReplacementNeverReachesTheNextMeeting() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let runA = FakeStreams(gateReplacements: true)
    try await harness.service.startStream(using: runA.make)
    harness.service.handleStreamStop(runA.made[0], error: Self.transient)
    let replacement = await runA.stream(at: 1)
    await replacement.waitForStart()

    _ = await harness.service.stop()
    #expect(replacement.stopCalled)

    harness.prepare()
    let runB = FakeStreams()
    try await harness.service.startStream(using: runB.make)
    replacement.releaseStart()
    harness.service.handleStreamStop(replacement, error: Self.userStopped)
    await harness.service.streamRecoveriesFinished()

    #expect(harness.errors.all.isEmpty)
    #expect(harness.service.currentStream === runB.made[0])
    #expect(!harness.service.acceptsBuffer(from: replacement, isMicrophone: true))
    #expect(harness.service.acceptsBuffer(from: runB.made[0], isMicrophone: true))
    _ = await harness.service.stop()
  }

  @Test func aPermanentStopFromAReplacementStillStartingEndsTheMeeting() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(gateReplacements: true)
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    let replacement = await streams.stream(at: 1)
    await replacement.waitForStart()

    harness.service.handleStreamStop(replacement, error: Self.userStopped)
    #expect(harness.errors.all.count == 1)
    replacement.releaseStart()
    await harness.service.streamRecoveriesFinished()

    #expect(replacement.stopCalled)
    #expect(harness.service.currentStream == nil)
    #expect(streams.made.count == 2)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aUserStopWhileTheFirstStreamStartsLeavesNoStallWatch() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01], stallTimeout: 0.15)
    let streams = FakeStreams(gateFirst: true)
    let starting = Task { try await harness.service.startStream(using: streams.make) }
    let first = await streams.stream(at: 0)
    await first.waitForStart()

    harness.service.handleStreamStop(first, error: Self.userStopped)
    first.releaseStart()
    #expect(try await starting.value == false)
    #expect(!harness.service.isWatchingForStreamStall)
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
    await harness.service.streamRecoveriesFinished()
    #expect(streams.made.count == 2)
    #expect(harness.service.currentStream === streams.made[1])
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
    let backoff = Backoff(open: false)
    let harness = try Harness(delays: [0.3, 0.3, 0.3, 0.3, 0.3], backoff: backoff)
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    harness.service.handleStreamStop(streams.made[0], error: Self.userStopped)

    backoff.open()
    await harness.service.streamRecoveriesFinished()
    #expect(streams.made.count == 1)
    #expect(harness.errors.all.count == 1)
    _ = await harness.service.stop()
  }

  @Test func aUserStopThenAFailedReplacementStartStartsNoOther() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01])
    let streams = FakeStreams(gateReplacements: true, replacementStartError: Self.transient)
    try await harness.service.startStream(using: streams.make)
    harness.service.handleStreamStop(streams.made[0], error: Self.transient)
    let replacement = await streams.stream(at: 1)
    await replacement.waitForStart()

    harness.service.handleStreamStop(replacement, error: Self.userStopped)
    replacement.releaseStart()
    await harness.service.streamRecoveriesFinished()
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

    // Two replacements stall in turn and the third failure ends the run.
    await harness.errors.waitForCount(1)
    await harness.service.streamRecoveriesFinished()
    #expect(streams.made.count == 3)
    #expect(harness.service.currentStream == nil)
    #expect(streams.made.allSatisfy { $0.stopCount <= 1 })
    _ = await harness.service.stop()
  }

  @Test func aReplacementThatNeverDeliversAudioExhaustsAfterFiveAttempts() async throws {
    let harness = try Harness(delays: [0.01, 0.01, 0.01, 0.01, 0.01], stallTimeout: 0.15)
    let streams = FakeStreams()
    try await harness.service.startStream(using: streams.make)

    await harness.errors.waitForCount(1)
    await harness.service.streamRecoveriesFinished()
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
    await harness.service.streamRecoveriesFinished()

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
}

private final class Harness {
  let service: MeetingCaptureService
  let errors = Recorded<Error>()
  private let directory: URL

  /// The stall watch is set far out unless a test is about stalls, so a slow machine never
  /// restarts a stream the test did not fail.
  init(
    delays: [TimeInterval],
    stallTimeout: TimeInterval = 86_400,
    backoff: Backoff = Backoff(open: true)
  ) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MeetingStreamRecoveryTests-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    service = MeetingCaptureService(
      systemTap: IdleSystemTap(),
      streamRetryDelays: delays,
      microphoneStallTimeout: stallTimeout,
      streamRetrySleep: { await backoff.wait($0) }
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

/// Wakes waiting tasks when the state their condition reads has changed. Call `changed()`
/// outside any lock the condition takes.
private final class Changes: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [(ready: () -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

  func wait(until ready: @escaping () -> Bool) async {
    await withCheckedContinuation { continuation in
      let now = lock.withLock { () -> Bool in
        if ready() { return true }
        waiters.append((ready, continuation))
        return false
      }
      if now { continuation.resume() }
    }
  }

  func changed() {
    let woken = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      var woken: [CheckedContinuation<Void, Never>] = []
      waiters.removeAll { waiter in
        guard waiter.ready() else { return false }
        woken.append(waiter.continuation)
        return true
      }
      return woken
    }
    woken.forEach { $0.resume() }
  }
}

/// The recovery backoff. Open, each wait returns at once; closed, waits hold until `open()`.
private final class Backoff: @unchecked Sendable {
  private let lock = NSLock()
  private let changes = Changes()
  private var isOpen: Bool
  private var waits = 0

  init(open: Bool) { isOpen = open }

  func wait(_ delay: TimeInterval) async {
    lock.withLock { waits += 1 }
    changes.changed()
    await changes.wait { [self] in lock.withLock { isOpen } }
  }

  func open() {
    lock.withLock { isOpen = true }
    changes.changed()
  }

  /// Returns once recovery has entered the backoff `count` times.
  func waitForWaits(_ count: Int) async {
    await changes.wait { [self] in lock.withLock { waits >= count } }
  }
}

private final class IdleSystemTap: MeetingSystemAudioTapping {
  var samplesHandler: HWSystemAudioTapSamplesHandler?
  func start(withProcessIDs processIDs: [NSNumber]) throws {}
  func stop() {}
}

private final class FakeStream: MeetingCaptureStream, @unchecked Sendable {
  private let lock = NSLock()
  private let changes = Changes()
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
    changes.changed()
    if gated {
      await changes.wait { [self] in lock.withLock { released } }
    }
    if let startError { throw startError }
  }

  func stopCapture() async throws { lock.withLock { _stopCount += 1 } }

  /// Returns once recovery or the service has called `startCapture`.
  func waitForStart() async {
    await changes.wait { [self] in startCalled }
  }

  func releaseStart() {
    lock.withLock { released = true }
    changes.changed()
  }
}

/// Makes the first stream of a run, then replacements as recovery asks for them.
private final class FakeStreams: @unchecked Sendable {
  private let lock = NSLock()
  private let changes = Changes()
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
    let stream = lock.withLock {
      let isReplacement = !streams.isEmpty
      let stream = FakeStream(
        gated: isReplacement ? gateReplacements : gateFirst,
        startError: isReplacement ? replacementStartError : firstStartError
      )
      streams.append(stream)
      return stream
    }
    changes.changed()
    return stream
  }

  /// Returns the stream at `index` once it has been made.
  func stream(at index: Int) async -> FakeStream {
    await changes.wait { [self] in made.count > index }
    return made[index]
  }
}

private final class Recorded<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private let changes = Changes()
  private var values: [Value] = []
  var all: [Value] { lock.withLock { values } }

  func append(_ value: Value) {
    lock.withLock { values.append(value) }
    changes.changed()
  }

  /// Returns once `count` values have been recorded.
  func waitForCount(_ count: Int) async {
    await changes.wait { [self] in all.count >= count }
  }
}
