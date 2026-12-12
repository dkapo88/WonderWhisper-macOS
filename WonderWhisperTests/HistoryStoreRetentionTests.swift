import Foundation
import Testing
@testable import WonderWhisper

/// Retention on disk: a write or a lower limit removes entry files past the limit, loaded or
/// not, with their audio and screenshots; loading never deletes. Made-up entries in a temporary
/// folder, with their own defaults so the app's history limit is never touched.
@MainActor
struct HistoryStoreRetentionTests {
  @Test func loadingNeverDeletesWhenDiskHoldsMoreThanTheLimit() async throws {
    let fixture = try Fixture(limit: 5, entries: 12)
    defer { fixture.remove() }

    let history = fixture.store()
    try await waitUntil { history.entries.count == 5 && !history.isLoadingMore }
    history.loadNextPage()
    try await waitUntil { !history.isLoadingMore }
    history.refresh()
    try await waitUntil { history.entries.count == 5 && !history.isLoadingMore }
    try await Task.sleep(for: .milliseconds(100))

    #expect(history.entries.map(\.id) == Array(fixture.written.suffix(5).reversed().map(\.id)))
    #expect(fixture.count("entries") == 12)
    #expect(fixture.count("audio") == 12)
    #expect(fixture.count("images") == 12)
  }

  @Test func aLowerLimitPrunesUnloadedOlderFilesAndTheirMediaButKeepsSharedMedia() async throws {
    // The oldest entry points at the same audio as the newest one, which is kept.
    let fixture = try Fixture(limit: 10, entries: 12, oldestSharesNewestAudio: true)
    defer { fixture.remove() }
    let history = fixture.store()
    try await waitUntil { history.entries.count == 10 && !history.isLoadingMore }

    history.maxEntries = 4
    try await waitUntil { fixture.count("entries") == 4 }
    try await Task.sleep(for: .milliseconds(100))

    let kept = Array(fixture.written.suffix(4))
    #expect(history.entries.map(\.id) == kept.reversed().map(\.id))
    #expect(Set(fixture.names("entries")) == Set(kept.map { "\($0.id).json" }))
    #expect(Set(fixture.names("audio")) == Set(kept.compactMap(\.audioFilename)))
    #expect(Set(fixture.names("images")) == Set(kept.compactMap(\.screenImageFilename)))
    #expect(!history.hasMoreEntries)
  }

  @Test func aNewEntryPrunesOlderUnloadedFilesPastTheLimit() async throws {
    let fixture = try Fixture(limit: 3, entries: 7)
    defer { fixture.remove() }
    let history = fixture.store()
    try await waitUntil { history.entries.count == 3 && !history.isLoadingMore }
    #expect(fixture.count("entries") == 7, "loading deleted entries")

    await history.append(
      fileURL: nil, appName: nil, bundleID: nil, transcript: "new", output: "New.",
      screenContext: nil, screenContextMethod: nil, screenImage: nil, selectedText: nil,
      activeTextField: nil, transcriptionModel: nil, llmModel: nil, transcriptionSeconds: nil,
      llmSeconds: nil, totalSeconds: nil
    )
    try await waitUntil { history.entries.first?.output == "New." && fixture.count("entries") == 3 }

    let kept = [history.entries[0].id] + fixture.written.suffix(2).reversed().map(\.id)
    #expect(history.entries.map(\.id) == kept)
    #expect(Set(fixture.names("entries")) == Set(kept.map { "\($0).json" }))
    #expect(fixture.count("audio") == 2)
    #expect(fixture.count("images") == 2)
  }

  // MARK: - Helpers

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition(), "timed out")
  }

  /// Entries written oldest first, each with an audio file and a screenshot, their file dates a
  /// second apart so the listing order is fixed.
  private struct Fixture {
    let directory: URL
    let defaults: UserDefaults
    let suiteName: String
    let written: [HistoryEntry]

    init(limit: Int, entries count: Int, oldestSharesNewestAudio: Bool = false) throws {
      directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("HistoryStoreRetentionTests-\(UUID().uuidString)", isDirectory: true)
      suiteName = "HistoryStoreRetentionTests-\(UUID().uuidString)"
      defaults = try #require(UserDefaults(suiteName: suiteName))
      defaults.set(limit, forKey: "history.maxEntries")
      let manager = FileManager.default
      for folder in ["entries", "audio", "images"] {
        try manager.createDirectory(
          at: directory.appendingPathComponent(folder), withIntermediateDirectories: true
        )
      }
      let base = Date(timeIntervalSince1970: 1_700_000_000)
      var entries: [HistoryEntry] = []
      for index in 0..<count {
        let id = UUID()
        let entry = HistoryEntry(
          id: id, date: base.addingTimeInterval(Double(index)),
          transcript: "sample \(index)", output: "Sample \(index).",
          audioFilename: "\(id).wav", screenImageFilename: "\(id).png"
        )
        entries.append(entry)
      }
      if oldestSharesNewestAudio, let newest = entries.last {
        entries[0].audioFilename = newest.audioFilename
      }
      for (index, entry) in entries.enumerated() {
        let file = directory.appendingPathComponent("entries/\(entry.id).json")
        try JSONEncoder().encode(entry).write(to: file)
        try manager.setAttributes(
          [.modificationDate: base.addingTimeInterval(Double(index))], ofItemAtPath: file.path
        )
        if let audio = entry.audioFilename, !manager.fileExists(
          atPath: directory.appendingPathComponent("audio/\(audio)").path
        ) {
          try Data("RIFF".utf8).write(to: directory.appendingPathComponent("audio/\(audio)"))
        }
        if let image = entry.screenImageFilename {
          try Data([0x89, 0x50]).write(to: directory.appendingPathComponent("images/\(image)"))
        }
      }
      written = entries
    }

    @MainActor func store() -> HistoryStore { HistoryStore(directory: directory, defaults: defaults) }

    func names(_ folder: String) -> [String] {
      (try? FileManager.default.contentsOfDirectory(
        atPath: directory.appendingPathComponent(folder).path
      )) ?? []
    }

    func count(_ folder: String) -> Int { names(folder).count }

    func remove() {
      try? FileManager.default.removeItem(at: directory)
      defaults.removePersistentDomain(forName: suiteName)
    }
  }
}
