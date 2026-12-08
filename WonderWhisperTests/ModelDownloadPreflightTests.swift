import Foundation
import Testing
@testable import WonderWhisper

struct ModelDownloadPreflightTests {
  private let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
  private let mib: Int64 = 1 << 20

  private func check(download: Int64, available: Int64?) throws {
    try ModelDownloadPreflight.ensureSpace(
      forDownloadOf: download, into: folder, capacity: { _ in available }
    )
  }

  @Test func passesWithTwiceTheDownloadPlusHeadroomFree() throws {
    try check(download: 600 * mib, available: 1_232 * mib)
    try check(download: 600 * mib, available: 50_000 * mib)
  }

  @Test func throwsBelowTheThresholdWithBothFigures() {
    #expect(throws: ModelDownloadPreflight.InsufficientSpace(
      required: 1_232 * mib, available: 1_232 * mib - 1
    )) {
      try check(download: 600 * mib, available: 1_232 * mib - 1)
    }
  }

  @Test func unknownCapacityNeverBlocks() throws {
    try check(download: 600 * mib, available: nil)
  }

  @Test func messageSaysHowMuchIsNeededAndFree() {
    let error = ModelDownloadPreflight.InsufficientSpace(required: 2_000_000_000, available: 500_000_000)
    let message = error.localizedDescription
    #expect(message.hasPrefix("Not enough disk space to download this model"))
    #expect(message.contains("2 GB") && message.contains("500 MB"))
  }

  @Test func defaultModelSizeNeedsAboutTwoGigabytes() {
    #expect(throws: ModelDownloadPreflight.InsufficientSpace.self) {
      try ModelDownloadPreflight.ensureSpace(into: folder, capacity: { _ in 2 << 30 })
    }
    #expect(throws: Never.self) {
      try ModelDownloadPreflight.ensureSpace(into: folder, capacity: { _ in 3 << 30 })
    }
  }

  @Test func liveCapacityIsReadFromTheNearestExistingFolder() {
    let missing = folder.appendingPathComponent("WWPreflight-\(UUID().uuidString)/a/b", isDirectory: true)
    let capacity = ModelDownloadPreflight.volumeCapacity(missing)
    #expect((capacity ?? 0) > 0)
    #expect(!FileManager.default.fileExists(atPath: missing.path))
  }
}
