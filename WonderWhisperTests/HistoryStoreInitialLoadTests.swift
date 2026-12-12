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

  /// A stored limit of zero or below (an old build, a hand edit) is clamped instead of trapping
  /// the slice the initial load takes. Its own defaults suite, so no other suite sees the value.
  @Test(arguments: [-5, 0])
  func aBadPersistedLimitIsClampedAndNeverTraps(stored: Int) async throws {
    let suite = "HistoryStoreInitialLoadTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(stored, forKey: "history.maxEntries")
    let folder = try Folder()
    for index in 0..<3 { try folder.write(index) }

    let history = HistoryStore(directory: folder.url, defaults: defaults)
    try await waitUntil { !history.entries.isEmpty }
    try await Task.sleep(for: .milliseconds(100))

    #expect(history.maxEntries == 1)
    #expect(history.entries.count == 1)
    #expect(history.entries.first?.transcript == "sample 2", "the newest entry is kept")
  }

  /// A page decoded before `refresh()` must not repopulate the list afterwards, for example
  /// with records sync has just moved to the bin.
  @Test func aDecodeThatFinishesAfterARefreshIsDiscarded() async throws {
    let folder = try Folder()
    let written = try (0..<3).map { try folder.write($0) }
    let history = HistoryStore(directory: folder.url)
    try await waitUntil { history.entries.count == 3 }
    let staleGeneration = history.loadGeneration

    // Sync trashes the entries, then refreshes; the reload finds nothing.
    try FileManager.default.removeItem(at: folder.entries)
    try FileManager.default.createDirectory(at: folder.entries, withIntermediateDirectories: true)
    history.refresh()
    #expect(history.loadGeneration == staleGeneration + 1)
    try await Task.sleep(for: .milliseconds(200))
    #expect(history.entries.isEmpty)

    // The decode started before the refresh lands now.
    history.finishPage(written, endIndex: written.count, readAny: true, generation: staleGeneration)

    #expect(history.entries.isEmpty)
    #expect(!history.isLoadingMore)
  }

  /// The same race end to end: a refresh right behind the initial load, with the files gone.
  @Test func aRefreshRightAfterLaunchNeverResurrectsTrashedEntries() async throws {
    let folder = try Folder()
    for index in 0..<30 { try folder.write(index) }
    let history = HistoryStore(directory: folder.url)
    try FileManager.default.removeItem(at: folder.entries)
    try FileManager.default.createDirectory(at: folder.entries, withIntermediateDirectories: true)
    history.refresh()

    try await Task.sleep(for: .milliseconds(400))

    #expect(history.entries.isEmpty)
  }

  /// Files are ranked by their modification date, read once per file with the creation date.
  @Test func theNewestModifiedFilesAreTheOnesLoaded() async throws {
    let folder = try Folder()
    let limit = HistoryStore(directory: folder.url.appendingPathComponent("probe")).maxEntries
    var written: [HistoryEntry] = []
    for index in 0..<(limit + 3) { written.append(try folder.write(index)) }
    // The three oldest entries get the newest files, so only modification dates rank them.
    for (offset, entry) in written.enumerated() {
      let file = folder.entries.appendingPathComponent("\(entry.id).json")
      let modified = offset < 3
        ? Date(timeIntervalSince1970: 2_000_000 + Double(offset))
        : Date(timeIntervalSince1970: 1_000_000 + Double(offset))
      try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    let history = HistoryStore(directory: folder.url)
    try await waitUntil { history.entries.count == limit }

    let loaded = Set(history.entries.map(\.id))
    #expect(written.prefix(3).allSatisfy { loaded.contains($0.id) })
    #expect(loaded.count == limit)
  }

  /// Deleting removes the entry's files directly; files that are already gone are no error.
  @Test func deleteRemovesTheEntryFilesAndToleratesMissingOnes() async throws {
    let folder = try Folder()
    var entry = HistoryEntry(
      id: UUID(), date: Date(timeIntervalSince1970: 1_000),
      transcript: "sample", output: "Sample."
    )
    entry.audioFilename = "missing.wav"
    entry.screenImageFilename = "missing.png"
    let json = folder.entries.appendingPathComponent("\(entry.id).json")
    try JSONEncoder().encode(entry).write(to: json)
    let history = HistoryStore(directory: folder.url)
    try await waitUntil { history.entries.count == 1 }

    history.delete(entry: entry)

    #expect(history.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: json.path))
  }
}
