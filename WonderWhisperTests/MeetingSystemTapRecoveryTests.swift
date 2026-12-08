import Foundation
import AVFoundation
import Testing
@testable import WonderWhisper

private final class FakeSystemTap: MeetingSystemAudioTapping {
  var samplesHandler: HWSystemAudioTapSamplesHandler?
  var failuresRemaining = 0
  private(set) var startCount = 0
  private(set) var isRunning = false

  func start(withProcessIDs processIDs: [NSNumber]) throws {
    if failuresRemaining > 0 {
      failuresRemaining -= 1
      throw NSError(domain: "FakeSystemTap", code: 1)
    }
    startCount += 1
    isRunning = true
  }

  func stop() { isRunning = false }

  /// Delivers `seconds` of 16 kHz audio as the IOProc would, stamped at `hostTime`.
  func emit(seconds: Double, hostTime: Double, value: Float = 0.5) {
    guard isRunning else { return }
    let samples = [Float](repeating: value, count: Int(seconds * 16_000))
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    samplesHandler?(data, 16_000, hostTime)
  }
}

struct MeetingSystemTapRecoveryTests {
  @Test func recoveryRetriesWithGrowingDelaysThenGivesUpUntilReset() {
    var recovery = MeetingSystemTapRecovery()
    #expect(recovery.recordFailure() == 1)
    #expect(recovery.recordFailure() == 2)
    #expect(recovery.recordFailure() == 4)
    #expect(recovery.recordFailure() == nil)
    recovery.reset()
    #expect(recovery.recordFailure() == 1)
  }

  @Test func tapRebuildPadsTheGapInSavedAudioWithoutOverlap() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tap = FakeSystemTap()
    let service = MeetingCaptureService(systemTap: tap, systemTapRetryDelays: [])
    let chunks = ChunkCollector()
    service.prepareRecording(
      directory: directory,
      onChunk: { chunks.append($0) },
      onError: { _ in }
    )
    try service.startSystemTap(processIDs: [], scope: nil)

    tap.emit(seconds: 1, hostTime: 100)
    service.rebuildSystemTap(reason: "test")
    tap.emit(seconds: 1, hostTime: 103)
    let files = await service.stop()

    #expect(tap.startCount == 2)
    let samples = try readSamples(files.filter { $0.hasPrefix("system") }, in: directory)
    // One second, two seconds of silence for the outage, then one second: no overlap, no shift.
    #expect(abs(samples.count - 4 * 16_000) <= 160)
    #expect(samples[8_000] > 0.4)
    #expect(samples[2 * 16_000] == 0)
    #expect(samples[3 * 16_000 + 8_000] > 0.4)

    let system = chunks.all.filter { $0.source == .systemAudio }
    #expect(system.contains { abs($0.startTime - 3) < 0.01 })
    #expect(!system.contains { $0.startTime > 1.05 && $0.startTime < 2.95 })
    for (earlier, later) in zip(system, system.dropFirst()) {
      #expect(later.startTime >= earlier.startTime + earlier.duration - 0.001)
    }
  }

  @Test func aLongOutageIsPaddedInFullWithoutACap() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tap = FakeSystemTap()
    let service = MeetingCaptureService(systemTap: tap, systemTapRetryDelays: [])
    service.prepareRecording(directory: directory, onChunk: { _ in }, onError: { _ in })
    try service.startSystemTap(processIDs: [], scope: nil)

    tap.emit(seconds: 1, hostTime: 100)
    service.rebuildSystemTap(reason: "test")
    tap.emit(seconds: 1, hostTime: 801)  // 700 s outage, beyond the old 600 s padding cap
    let files = await service.stop()

    let frames = try savedFrameCount(files.filter { $0.hasPrefix("system") }, in: directory)
    #expect(frames == 702 * 16_000)
  }

  @Test func shortRebuildGapsAddUpInsteadOfDrifting() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tap = FakeSystemTap()
    let service = MeetingCaptureService(systemTap: tap, systemTapRetryDelays: [])
    service.prepareRecording(directory: directory, onChunk: { _ in }, onError: { _ in })
    try service.startSystemTap(processIDs: [], scope: nil)

    // Eleven seconds of audio with ten 25 ms gaps, each below the padding threshold.
    var hostTime = 100.0
    tap.emit(seconds: 1, hostTime: hostTime)
    for _ in 0..<10 {
      hostTime += 1.025
      service.rebuildSystemTap(reason: "test")
      tap.emit(seconds: 1, hostTime: hostTime)
    }
    let files = await service.stop()

    let frames = try savedFrameCount(files.filter { $0.hasPrefix("system") }, in: directory)
    #expect(frames == Int(11.25 * 16_000))
  }

  @Test func failedRebuildReportsLostCallAudioAndALaterRebuildClearsIt() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let tap = FakeSystemTap()
    let service = MeetingCaptureService(systemTap: tap, systemTapRetryDelays: [])
    let reports = LostReports()
    service.prepareRecording(
      directory: directory,
      onChunk: { _ in },
      onError: { _ in },
      onSystemAudioLost: { reports.append($0) }
    )
    try service.startSystemTap(processIDs: [], scope: nil)

    tap.failuresRemaining = 1
    service.rebuildSystemTap(reason: "test")
    #expect(reports.all == [true])
    #expect(!tap.isRunning)

    service.rebuildSystemTap(reason: "test")
    #expect(reports.all == [true, false])
    #expect(tap.isRunning)

    _ = await service.stop()
    service.rebuildSystemTap(reason: "after stop")
    #expect(!tap.isRunning)
    #expect(tap.startCount == 2)
  }

  private func readSamples(_ filenames: [String], in directory: URL) throws -> [Float] {
    var samples: [Float] = []
    for name in filenames.sorted() {
      let file = try AVAudioFile(forReading: directory.appendingPathComponent(name))
      let buffer = try #require(AVAudioPCMBuffer(
        pcmFormat: file.processingFormat,
        frameCapacity: AVAudioFrameCount(file.length)
      ))
      try file.read(into: buffer)
      let channel = try #require(buffer.floatChannelData?.pointee)
      samples += Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
    return samples
  }

  private func savedFrameCount(_ filenames: [String], in directory: URL) throws -> Int {
    try filenames.reduce(0) {
      $0 + Int(try AVAudioFile(forReading: directory.appendingPathComponent($1)).length)
    }
  }

  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MeetingSystemTapRecoveryTests-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }
}

private final class ChunkCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var chunks: [MeetingAudioChunk] = []
  var all: [MeetingAudioChunk] { lock.withLock { chunks } }
  func append(_ chunk: MeetingAudioChunk) { lock.withLock { chunks.append(chunk) } }
}

private final class LostReports: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Bool] = []
  var all: [Bool] { lock.withLock { values } }
  func append(_ value: Bool) { lock.withLock { values.append(value) } }
}
