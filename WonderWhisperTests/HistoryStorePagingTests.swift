import Foundation
import Testing
@testable import WonderWhisper

/// Loading history pages never deletes saved entries. Made-up entries in a temporary folder.
@MainActor
struct HistoryStorePagingTests {
  /// An append that lands while a page is being read leaves less room than the read was given;
  /// the late page fills only to the limit and every file stays on disk.
  @Test func aPageThatLandsAfterAnAppendFillsToTheLimitAndDeletesNothing() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("HistoryStorePagingTests-\(UUID().uuidString)", isDirectory: true)
    let entriesDir = directory.appendingPathComponent("entries")
    try FileManager.default.createDirectory(at: entriesDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let limit = HistoryStore(directory: directory.appendingPathComponent("probe")).maxEntries
    func write(_ index: Int) throws -> HistoryEntry {
      let entry = HistoryEntry(
        id: UUID(), date: Date(timeIntervalSince1970: 1_000 + Double(index)),
        transcript: "sample \(index)", output: "Sample \(index)."
      )
      try JSONEncoder().encode(entry)
        .write(to: entriesDir.appendingPathComponent("\(entry.id).json"))
      return entry
    }
    for index in 0..<limit { _ = try write(index) }
    let history = HistoryStore(directory: directory)
    for _ in 0..<300 where history.entries.count < limit || history.isLoadingMore {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(history.entries.count == limit)

    // The late page: older entries the read decoded before the append filled the list.
    let late = try (0..<5).map { try write(-1 - $0) }
    history.finishPage(late, endIndex: limit, readAny: true)
    try await Task.sleep(for: .milliseconds(150))

    #expect(history.entries.count == limit)
    #expect(!history.entries.contains { entry in late.contains { $0.id == entry.id } })
    let onDisk = try FileManager.default.contentsOfDirectory(atPath: entriesDir.path)
    #expect(onDisk.count == limit + late.count)
  }
}
