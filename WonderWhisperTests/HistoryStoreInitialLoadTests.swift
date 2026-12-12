import Combine
import Foundation
import Testing
@testable import WonderWhisper

/// History loads its kept entries in one background batch and publishes them once, and the
/// merged list the sidebar and Timeline read is built once per change. Made-up entries in a
/// temporary folder.
@MainActor
struct HistoryStoreInitialLoadTests {
  private final class Folder {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("HistoryStoreInitialLoadTests-\(UUID().uuidString)", isDirectory: true)
    var entries: URL { url.appendingPathComponent("entries") }

    init() throws {
      try FileManager.default.createDirectory(at: entries, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ index: Int) throws -> HistoryEntry {
      let entry = HistoryEntry(
        id: UUID(), date: Date(timeIntervalSince1970: 1_000 + Double(index)),
        transcript: "sample \(index)", output: "Sample \(index)."
      )
      try JSONEncoder().encode(entry)
        .write(to: entries.appendingPathComponent("\(entry.id).json"))
      return entry
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// More entries than the old 20-entry page: they arrive in a single published update.
  @Test func theKeptEntriesArriveInOnePublishedUpdate() async throws {
    let folder = try Folder()
    let limit = HistoryStore(directory: folder.url.appendingPathComponent("probe")).maxEntries
    #expect(limit > 20, "the test needs more entries than one old page")
    for index in 0..<(limit + 5) { try folder.write(index) }

    let history = HistoryStore(directory: folder.url)
    var updates: [Int] = []
    let observer = history.$entries.dropFirst().sink { updates.append($0.count) }
    try await waitUntil { history.entries.count == limit }
    try await Task.sleep(for: .milliseconds(100))

    #expect(updates == [limit])
    #expect(history.entries.count == limit)
    #expect(history.entries.map(\.date) == history.entries.map(\.date).sorted(by: >))
    #expect(history.hasMoreEntries)
    #expect(!history.isLoadingMore)
    _ = observer
  }

  @Test func displayEntriesAreBuiltOncePerChange() async throws {
    let folder = try Folder()
    for index in 0..<3 { try folder.write(index) }
    let history = HistoryStore(directory: folder.url)
    try await waitUntil { history.entries.count == 3 }

    let builds = history.displayEntriesBuildCount
    let first = history.displayEntries
    for _ in 0..<30 { _ = history.displayEntries }
    #expect(history.displayEntriesBuildCount == builds + 1)
    #expect(first.count == 3)

    // Another Mac's entry invalidates the cache.
    let imported = HistoryEntry(
      id: UUID(), date: Date(timeIntervalSince1970: 5_000), transcript: "other", output: "Other."
    )
    history.setImported([(record: imported, owner: "Other Mac")])
    #expect(history.displayEntries.first?.id == imported.id)
    #expect(history.displayEntries.count == 4)
    #expect(history.displayEntriesBuildCount == builds + 2)

    // So does a change to this Mac's own entries.
    history.delete(entry: first[0])
    #expect(history.displayEntries.count == 3)
    #expect(!history.displayEntries.contains { $0.id == first[0].id })
    #expect(history.displayEntriesBuildCount == builds + 3)
  }
}
