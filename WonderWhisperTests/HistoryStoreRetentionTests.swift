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

  /// A stored media name that climbs out of History (`../../…`) or is absolute is never
  /// followed: the file it names, outside History, survives retention.
  @Test func retentionNeverDeletesAFileOutsideHistory() async throws {
    let fixture = try Fixture(limit: 3, entries: 4)
    defer { fixture.remove() }
    let outside = FileManager.default.temporaryDirectory
      .appendingPathComponent("history-sentinel-\(UUID().uuidString)")
    try Data("keep me".utf8).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    // `audio/../../<name>` and `images/../../<name>` both resolve to the sentinel.
    let climbing = "../../\(outside.lastPathComponent)"
    let crafted = [
      try fixture.writeOlderEntry(audio: climbing, image: climbing, secondsBefore: 10),
      try fixture.writeOlderEntry(audio: outside.path, image: outside.path, secondsBefore: 20)
    ]
    let history = fixture.store()
    try await waitUntil { history.entries.count == 3 && !history.isLoadingMore }

    history.maxEntries = 2
    try await waitUntil { fixture.count("entries") == 2 }
    try await Task.sleep(for: .milliseconds(100))

    #expect(FileManager.default.fileExists(atPath: outside.path), "a file outside History was deleted")
    #expect(try Data(contentsOf: outside) == Data("keep me".utf8))
    #expect(!fixture.names("entries").contains { name in crafted.contains { "\($0).json" == name } })
  }

  /// A pruned entry naming a kept entry's media in another case (one file on a case-insensitive
  /// volume) leaves that media in place.
  @Test func mediaKeptUnderAnotherCaseIsNotDeleted() async throws {
    let fixture = try Fixture(limit: 3, entries: 3)
    defer { fixture.remove() }
    let newest = try #require(fixture.written.last)
    let keptAudio = try #require(newest.audioFilename)
    let keptImage = try #require(newest.screenImageFilename)
    try fixture.writeOlderEntry(
      audio: keptAudio.uppercased(), image: keptImage.uppercased(), secondsBefore: 10
    )
    let history = fixture.store()
    try await waitUntil { history.entries.count == 3 && !history.isLoadingMore }

    history.maxEntries = 1
    try await waitUntil { fixture.count("entries") == 1 }
    try await Task.sleep(for: .milliseconds(100))

    #expect(fixture.names("audio").contains(keptAudio))
    #expect(fixture.names("images").contains(keptImage))
    #expect(fixture.count("audio") == 1)
    #expect(fixture.count("images") == 1)
  }

  /// A lower limit set before the first load has published still prunes the files past it,
  /// unloaded ones included, once the load lands.
  @Test func aLowerLimitDuringTheFirstLoadStillPrunesUnloadedFiles() async throws {
    let fixture = try Fixture(limit: 10, entries: 12)
    defer { fixture.remove() }

    let history = fixture.store()
    // Still on the main actor: the first load can't have published yet.
    history.maxEntries = 3
    try await waitUntil { fixture.count("entries") == 3 && !history.isLoadingMore }
    try await Task.sleep(for: .milliseconds(100))

    let kept = Array(fixture.written.suffix(3))
    #expect(history.entries.map(\.id) == kept.reversed().map(\.id))
    #expect(Set(fixture.names("entries")) == Set(kept.map { "\($0.id).json" }))
    #expect(Set(fixture.names("audio")) == Set(kept.compactMap(\.audioFilename)))
    #expect(Set(fixture.names("images")) == Set(kept.compactMap(\.screenImageFilename)))
  }

  /// A higher limit set before the first load publishes: entry #2 (kept, not loaded yet)
  /// shares its audio with #4 (past the limit). #4 goes; #2 and the shared audio stay.
  @Test func mediaSharedWithAKeptEntryNotYetLoadedIsNotDeleted() async throws {
    let fixture = try Fixture(limit: 1, entries: 4, secondNewestSharesOldestAudio: true)
    defer { fixture.remove() }
    // Newest first: #1 is written[3], #2 written[2], #3 written[1], #4 written[0].
    let second = fixture.written[2], fourth = fixture.written[0]
    let shared = try #require(second.audioFilename)
    #expect(fourth.audioFilename == shared)

    let history = fixture.store()
    // Still on the main actor: the first load can't have published yet.
    history.maxEntries = 3
    try await waitUntil { fixture.count("entries") == 3 && !history.isLoadingMore }
    try await waitUntil { history.entries.count == 3 }
    try await Task.sleep(for: .milliseconds(100))

    #expect(!fixture.names("entries").contains("\(fourth.id).json"))
    #expect(fixture.names("entries").contains("\(second.id).json"))
    #expect(fixture.names("audio").contains(shared), "a kept entry's audio was deleted")
    #expect(!fixture.names("images").contains("\(fourth.id).png"))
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

    init(
      limit: Int, entries count: Int, oldestSharesNewestAudio: Bool = false,
      secondNewestSharesOldestAudio: Bool = false
    ) throws {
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
      if secondNewestSharesOldestAudio, entries.count >= 2 {
        entries[0].audioFilename = entries[entries.count - 2].audioFilename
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

    /// An entry file older than every fixture entry, naming the given media, with no media of
    /// its own written.
    @discardableResult
    func writeOlderEntry(audio: String, image: String, secondsBefore: Double) throws -> UUID {
      let id = UUID()
      let date = Date(timeIntervalSince1970: 1_700_000_000 - secondsBefore)
      let entry = HistoryEntry(
        id: id, date: date, transcript: "crafted", output: "Crafted.",
        audioFilename: audio, screenImageFilename: image
      )
      let file = directory.appendingPathComponent("entries/\(id).json")
      try JSONEncoder().encode(entry).write(to: file)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      return id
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
