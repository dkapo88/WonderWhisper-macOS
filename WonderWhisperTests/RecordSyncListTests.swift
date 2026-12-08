import Foundation
import Testing
@testable import WonderWhisper

/// What the History and Meetings lists show once sync has cached another Mac's records.
/// Made-up records in a temporary folder that stands in for iCloud Drive.
@MainActor
struct RecordSyncListTests {
  /// The state seen on a real Mac: more imported entries than this Mac's history limit.
  @Test func everyImportedHistoryEntryAndMeetingIsListedPastThisMacsLimit() async throws {
    let world = try ListWorld()
    let history = HistoryStore(directory: world.base.appendingPathComponent("History"))
    let historyCount = history.maxEntries + 22
    let historyIDs = try world.publishHistory(count: historyCount)
    let meetingIDs = try world.publishMeetings(count: 12)
    let meetings = world.meetings()
    let service = world.service(history: history, meetings: meetings)

    await service.syncNow()

    #expect(history.importedEntries.count == historyCount)
    #expect(Set(history.displayEntries.map(\.id)) == Set(historyIDs))
    #expect(history.displayEntries.map(\.date) == history.displayEntries.map(\.date).sorted(by: >))
    #expect(historyIDs.allSatisfy { history.importedOrigins[$0] == "Other Mac" })
    #expect(Set(meetings.importedSessions.map(\.id)) == Set(meetingIDs))
    #expect(meetingIDs.allSatisfy { meetings.importedOrigins[$0] == "Other Mac" })
    #expect(history.entries.isEmpty)
  }

  /// A relaunch shows the cached copies at once instead of after a full pass.
  @Test func aRelaunchShowsCachedImportsBeforeAnyPass() async throws {
    let world = try ListWorld()
    let historyIDs = try world.publishHistory(count: 5)
    let meetingIDs = try world.publishMeetings(count: 3)
    let first = HistoryStore(directory: world.base.appendingPathComponent("History"))
    await world.service(history: first, meetings: world.meetings()).syncNow()

    let history = HistoryStore(directory: world.base.appendingPathComponent("History"))
    let meetings = world.meetings()
    let service = world.service(history: history, meetings: meetings)
    #expect(history.importedEntries.isEmpty)
    await service.showCachedImports()
    #expect(Set(history.importedEntries.map(\.id)) == Set(historyIDs))
    #expect(Set(meetings.importedSessions.map(\.id)) == Set(meetingIDs))
  }

  /// A delete of an imported copy just before a quit stays deleted at the next launch.
  @Test func aDeleteBeforeAQuitIsNotShownFromTheCache() async throws {
    let world = try ListWorld()
    let historyIDs = try world.publishHistory(count: 3)
    let meetingIDs = try world.publishMeetings(count: 2)
    let first = HistoryStore(directory: world.base.appendingPathComponent("History"))
    await world.service(history: first, meetings: world.meetings()).syncNow()
    let journal = world.base.appendingPathComponent("Sync/deletes.log")
    #expect(RecordSyncJournal.append(historyIDs[0], to: journal))
    #expect(RecordSyncJournal.append(meetingIDs[0], to: journal))

    let history = HistoryStore(directory: world.base.appendingPathComponent("History"))
    let meetings = world.meetings()
    await world.service(history: history, meetings: meetings).showCachedImports()
    #expect(Set(history.importedEntries.map(\.id)) == Set(historyIDs.dropFirst()))
    #expect(Set(meetings.importedSessions.map(\.id)) == Set(meetingIDs.dropFirst()))
  }

  /// The list merges by date, so it needs every kept local entry, not only the first page,
  /// and loading them must never trim (delete) a file.
  @Test func historyLoadsEveryKeptEntryWithoutDeletingAny() async throws {
    let world = try ListWorld()
    let directory = world.base.appendingPathComponent("History")
    let entries = directory.appendingPathComponent("entries")
    try FileManager.default.createDirectory(at: entries, withIntermediateDirectories: true)
    let limit = HistoryStore(directory: world.base.appendingPathComponent("probe")).maxEntries
    let count = limit + 30
    for index in 0..<count {
      let entry = HistoryEntry(
        id: UUID(), date: Date(timeIntervalSince1970: 1_000 + Double(index)),
        transcript: "sample \(index)", output: "Sample \(index)."
      )
      try JSONEncoder().encode(entry)
        .write(to: entries.appendingPathComponent("\(entry.id).json"))
    }

    let history = HistoryStore(directory: directory)
    for _ in 0..<300 where history.entries.count < limit || history.isLoadingMore {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(history.entries.count == limit)
    #expect(try FileManager.default.contentsOfDirectory(atPath: entries.path).count == count)
  }
}

@MainActor
private struct ListWorld {
  let base: URL
  let iCloud: URL
  let defaults: UserDefaults

  init() throws {
    base = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordSyncListTests-\(UUID().uuidString)", isDirectory: true)
    iCloud = base.appendingPathComponent("iCloud", isDirectory: true)
    try FileManager.default.createDirectory(at: iCloud, withIntermediateDirectories: true)
    let suite = "RecordSyncListTests-\(UUID().uuidString)"
    defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: RecordSyncService.enabledKey)
  }

  func meetings() -> MeetingCoordinator {
    MeetingCoordinator(
      store: MeetingSessionStore(rootDirectory: base.appendingPathComponent("Meetings"))
    )
  }

  func service(history: HistoryStore, meetings: MeetingCoordinator) -> RecordSyncService {
    RecordSyncService(
      history: history, meetings: meetings, defaults: defaults, iCloudRoot: iCloud,
      stateDirectory: base.appendingPathComponent("Sync"), hardwareID: "hardware-1",
      observesChanges: false
    )
  }

  func publishHistory(count: Int) throws -> [UUID] {
    try (0..<count).map { index in
      let entry = HistoryEntry(
        id: UUID(), date: Date(timeIntervalSince1970: 1_000_000 + Double(index) * 3_600),
        transcript: "made up \(index)", output: "Made up \(index)."
      )
      try write(entry, id: entry.id, area: "history")
      return entry.id
    }
  }

  func publishMeetings(count: Int) throws -> [UUID] {
    try (0..<count).map { index in
      let session = MeetingSession(
        title: "Sample \(index)", startedAt: Date(timeIntervalSince1970: 2_000_000 + Double(index)),
        automaticallyStarted: false, status: .completed
      )
      try write(session, id: session.id, area: "meetings")
      return session.id
    }
  }

  private func write<Record: Codable & Sendable>(_ record: Record, id: UUID, area: String) throws {
    let folder = RecordSyncFolder(iCloudRoot: iCloud).root
      .appendingPathComponent("other-mac").appendingPathComponent(area)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let envelope = RecordSyncEnvelope(id: id, owner: "Other Mac", modifiedAt: Date(), record: record)
    try JSONEncoder().encode(envelope).write(to: folder.appendingPathComponent("\(id).json"))
  }
}
