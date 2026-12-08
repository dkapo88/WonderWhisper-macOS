import Foundation
import Testing
@testable import WonderWhisper

/// History and meeting sync. The engine runs against an in-memory cloud and in-memory Macs;
/// the file adapters run against temp folders. Nothing here touches real iCloud or app data.
@Suite(.serialized)
struct RecordSyncTests {
  struct Note: Codable, Equatable, Sendable {
    var text: String
  }

  /// A cloud folder held in memory. Can be signed out, and can fail writes after a count.
  final class FakeCloud: RecordSyncCloud, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (data: Data, date: Date)] = [:]
    private var tick = 0.0
    var available = true
    var writesBeforeFailure: Int?

    var isAvailable: Bool { lock.withLock { available } }
    var names: Set<String> { lock.withLock { Set(files.keys) } }

    func list() throws -> [String: Date] {
      lock.withLock { files.mapValues(\.date) }
    }

    func read(_ name: String) throws -> Data {
      try lock.withLock {
        guard let file = files[name] else { throw CocoaError(.fileNoSuchFile) }
        return file.data
      }
    }

    func write(_ data: Data, to name: String) throws -> Date {
      try lock.withLock {
        if let remaining = writesBeforeFailure {
          guard remaining > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
          writesBeforeFailure = remaining - 1
        }
        tick += 1
        let date = Date(timeIntervalSince1970: tick)
        files[name] = (data, date)
        return date
      }
    }

    func remove(_ name: String) throws {
      lock.withLock { _ = files.removeValue(forKey: name) }
    }
  }

  /// One Mac's store, held in memory.
  final class FakeMac: RecordSyncLocal, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: (note: Note, date: Date)] = [:]
    var busy: Set<UUID> = []
    var limit: Int?

    var notes: [UUID: String] { lock.withLock { records.mapValues(\.note.text) } }

    func put(_ id: UUID, _ text: String, at seconds: TimeInterval) {
      lock.withLock { records[id] = (Note(text: text), Date(timeIntervalSince1970: seconds)) }
    }

    func drop(_ id: UUID) {
      lock.withLock { _ = records.removeValue(forKey: id) }
    }

    func list() async -> [UUID: Date]? { lock.withLock { records.mapValues(\.date) } }
    func windowLimit() async -> Int? { lock.withLock { limit } }
    func read(_ id: UUID) async -> Note? { lock.withLock { records[id]?.note } }

    func write(_ record: Note, id: UUID, modifiedAt: Date) async -> Bool {
      lock.withLock {
        guard !busy.contains(id) else { return false }
        records[id] = (record, modifiedAt)
        return true
      }
    }

    func remove(_ id: UUID) async -> Bool {
      lock.withLock {
        guard !busy.contains(id) else { return false }
        records.removeValue(forKey: id)
        return true
      }
    }
  }

  private func engine(
    _ mac: FakeMac, _ cloud: FakeCloud, state: URL? = nil
  ) -> RecordSyncEngine<FakeMac> {
    RecordSyncEngine(local: mac, cloud: cloud, stateURL: state)
  }

  @Test func twoMacsMergeToTheUnionWithoutDuplicates() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let a1 = UUID(), a2 = UUID(), b1 = UUID()
    macA.put(a1, "alpha one", at: 100)
    macA.put(a2, "alpha two", at: 110)
    macB.put(b1, "bravo one", at: 105)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)

    _ = try await syncA.sync()
    _ = try await syncB.sync()
    _ = try await syncA.sync()

    let expected = [a1: "alpha one", a2: "alpha two", b1: "bravo one"]
    #expect(macA.notes == expected)
    #expect(macB.notes == expected)
    #expect(cloud.names.count == 3)
    // Converged: another round changes nothing.
    let again = try await syncA.sync()
    #expect(again.uploaded == 0 && again.downloaded == 0)
  }

  @Test func concurrentEditsKeepTheLastWriter() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "original", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    macA.put(id, "edited on A", at: 200)
    macB.put(id, "edited on B later", at: 300)
    _ = try await syncA.sync()
    _ = try await syncB.sync()
    _ = try await syncA.sync()

    #expect(macA.notes[id] == "edited on B later")
    #expect(macB.notes[id] == "edited on B later")
  }

  @Test func deletesPropagateAndNeverComeBack() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID(), kept = UUID()
    macA.put(id, "to delete", at: 100)
    macA.put(kept, "kept", at: 101)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    macA.drop(id)
    await syncA.noteDeleted(id, at: Date(timeIntervalSince1970: 150))
    // B edits it after the delete; the delete still wins.
    macB.put(id, "edited after delete", at: 400)
    _ = try await syncA.sync()
    _ = try await syncB.sync()
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    #expect(macA.notes == [kept: "kept"])
    #expect(macB.notes == [kept: "kept"])
    // A Mac that joins later doesn't get it either.
    let macC = FakeMac()
    _ = try await engine(macC, cloud).sync()
    #expect(macC.notes == [kept: "kept"])
  }

  @Test func signedOutDoesNothing() async throws {
    let cloud = FakeCloud()
    cloud.available = false
    let mac = FakeMac()
    let id = UUID()
    mac.put(id, "local only", at: 100)
    let result = try await engine(mac, cloud).sync()
    #expect(result.skipped)
    #expect(cloud.names.isEmpty)
    #expect(mac.notes == [id: "local only"])
  }

  @Test func interruptedSyncResumesOnTheNextPass() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordSyncTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stateURL = directory.appendingPathComponent("state.json")
    let cloud = FakeCloud()
    let macA = FakeMac()
    let ids = (0..<4).map { _ in UUID() }
    for (index, id) in ids.enumerated() { macA.put(id, "note \(index)", at: Double(100 + index)) }

    cloud.writesBeforeFailure = 1 // quota full after one file
    let first = try await engine(macA, cloud, state: stateURL).sync()
    #expect(first.uploaded == 1 && first.failures == 3)

    // Relaunch: a new engine picks the saved state up and finishes the job.
    cloud.writesBeforeFailure = nil
    let second = try await engine(macA, cloud, state: stateURL).sync()
    #expect(second.uploaded == 3 && second.failures == 0)
    let macB = FakeMac()
    _ = try await engine(macB, cloud).sync()
    #expect(macB.notes == macA.notes)
  }

  @Test func pendingDeleteSurvivesARelaunch() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordSyncTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stateURL = directory.appendingPathComponent("state.json")
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "shared", at: 100)
    _ = try await engine(macA, cloud, state: stateURL).sync()
    _ = try await engine(macB, cloud).sync()

    macA.drop(id)
    cloud.available = false // offline while deleting
    await engine(macA, cloud, state: stateURL).noteDeleted(id)
    cloud.available = true
    _ = try await engine(macA, cloud, state: stateURL).sync()
    _ = try await engine(macB, cloud).sync()
    #expect(macB.notes.isEmpty)
  }

  @Test func retentionAndSyncDontFight() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    macA.limit = 2
    macB.limit = 2
    let old = UUID(), mid = UUID(), new = UUID(), ancient = UUID()
    macA.put(old, "old", at: 100)
    macA.put(mid, "mid", at: 200)
    macA.put(new, "new", at: 300)
    macB.put(ancient, "ancient", at: 50)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)

    _ = try await syncA.sync()
    #expect(cloud.names.count == 2) // only the newest two travel
    _ = try await syncB.sync()
    #expect(macB.notes[new] == "new" && macB.notes[mid] == "mid")
    #expect(macB.notes[old] == nil) // outside the window: not downloaded
    #expect(macB.notes[ancient] == "ancient") // sync never deletes local data by retention

    // Retention on A trims "mid" locally: no tombstone, and it is not downloaded again.
    macA.drop(mid)
    for _ in 0..<3 {
      let pass = try await syncA.sync()
      #expect(pass.downloaded == 0)
    }
    #expect(macA.notes[mid] == nil)
    #expect(macB.notes[mid] == "mid") // B keeps its copy
  }

  @Test func differentHistoryLimitsDontLoop() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    macA.limit = 1
    macB.limit = 3
    for seconds in [100.0, 200, 300] { macB.put(UUID(), "note \(seconds)", at: seconds) }
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncB.sync()
    #expect(cloud.names.count == 3)
    for _ in 0..<3 {
      let passA = try await syncA.sync()
      let passB = try await syncB.sync()
      #expect(passB.uploaded == 0)
      #expect(passA.downloaded <= 1)
    }
    #expect(cloud.names.count == 1)
    #expect(macA.notes.count == 1)
    #expect(macB.notes.count == 3) // B keeps everything it has
  }

  @Test func busyRecordsAreRetriedLater() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "from A", at: 100)
    _ = try await engine(macA, cloud).sync()
    macB.busy = [id]
    let syncB = engine(macB, cloud)
    #expect(try await syncB.sync().downloaded == 0)
    macB.busy = []
    #expect(try await syncB.sync().downloaded == 1)
    #expect(macB.notes[id] == "from A")
  }

  // MARK: - File adapters

  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordSyncTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func entry(_ id: UUID, _ text: String, audio: String? = nil) -> HistoryEntry {
    HistoryEntry(
      id: id, date: Date(timeIntervalSince1970: 1_800_000_000), appName: "Notes",
      bundleID: "com.example.notes", transcript: text, output: text, audioFilename: audio,
      screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
      screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil,
      selectedText: nil, activeTextField: nil, transcriptionModel: "test", llmModel: nil,
      transcriptionSeconds: nil, llmSeconds: nil, totalSeconds: nil
    )
  }

  @Test func historyFilesSyncTextOnlyAndKeepLocalAudio() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "ww.recordSync.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let iCloud = root.appendingPathComponent("iCloud", isDirectory: true)
    try FileManager.default.createDirectory(at: iCloud, withIntermediateDirectories: true)
    let cloud = RecordSyncFolder(directory: iCloud.appendingPathComponent("History"), iCloudRoot: iCloud)

    func mac(_ name: String) throws -> HistorySyncLocal {
      let history = root.appendingPathComponent(name, isDirectory: true)
      for folder in ["entries", "audio"] {
        try FileManager.default.createDirectory(
          at: history.appendingPathComponent(folder), withIntermediateDirectories: true
        )
      }
      return HistorySyncLocal(historyDirectory: history, defaults: defaults)
    }
    let macA = try mac("A"), macB = try mac("B")
    let id = UUID()
    let audio = macA.historyDirectory.appendingPathComponent("audio/\(id).wav")
    try Data([1, 2, 3]).write(to: audio)
    let encoder = JSONEncoder()
    try encoder.encode(entry(id, "made-up dictation", audio: audio.lastPathComponent))
      .write(to: macA.historyDirectory.appendingPathComponent("entries/\(id).json"))

    let syncA = RecordSyncEngine(local: macA, cloud: cloud, stateURL: nil)
    let syncB = RecordSyncEngine(local: macB, cloud: cloud, stateURL: nil)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    let received = try #require(await macB.read(id))
    #expect(received.transcript == "made-up dictation")
    let rawB = try JSONDecoder().decode(HistoryEntry.self, from: Data(contentsOf: macB
      .historyDirectory.appendingPathComponent("entries/\(id).json")))
    #expect(rawB.audioFilename == nil) // audio never travels
    let datesA = try #require(await macA.list()), datesB = try #require(await macB.list())
    #expect(abs(datesA[id]!.timeIntervalSince(datesB[id]!)) < 0.01)

    // An edit made on B comes back to A, which keeps its own audio.
    var edited = received
    edited.output = "edited on B"
    _ = await macB.write(edited, id: id, modifiedAt: Date().addingTimeInterval(60))
    _ = try await syncB.sync()
    _ = try await syncA.sync()
    let rawA = try JSONDecoder().decode(HistoryEntry.self, from: Data(contentsOf: macA
      .historyDirectory.appendingPathComponent("entries/\(id).json")))
    #expect(rawA.output == "edited on B")
    #expect(rawA.audioFilename == audio.lastPathComponent)

    // A delete on B removes A's entry and its audio.
    #expect(await macB.remove(id))
    await syncB.noteDeleted(id)
    _ = try await syncB.sync()
    _ = try await syncA.sync()
    #expect(try #require(await macA.list()).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: audio.path))
  }

  @Test func folderCloudSkipsPlaceholdersAndReportsSignedOut() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = RecordSyncFolder(directory: root.appendingPathComponent("History"), iCloudRoot: root)
    #expect(folder.isAvailable)
    _ = try folder.write(Data("x".utf8), to: "A.lzfse")
    try Data().write(to: folder.directory.appendingPathComponent(".B.lzfse.icloud"))
    try Data().write(to: folder.directory.appendingPathComponent("notes.txt"))
    #expect(Set(try folder.list().keys) == ["A.lzfse"])
    #expect(try folder.read("A.lzfse") == Data("x".utf8))
    try folder.remove("A.lzfse")
    #expect(try folder.list().isEmpty)
    let signedOut = RecordSyncFolder(
      directory: root.appendingPathComponent("missing/History"),
      iCloudRoot: root.appendingPathComponent("missing")
    )
    #expect(!signedOut.isAvailable)
  }

  @MainActor
  private func loadedCoordinator(_ directory: URL) async throws -> MeetingCoordinator {
    let coordinator = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: directory))
    for _ in 0..<500 where coordinator.isLoadingSessions {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try #require(!coordinator.isLoadingSessions)
    return coordinator
  }

  @MainActor
  @Test func meetingsSyncBetweenTwoMacsWithoutAudio() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let iCloud = root.appendingPathComponent("iCloud", isDirectory: true)
    try FileManager.default.createDirectory(at: iCloud, withIntermediateDirectories: true)
    let cloud = RecordSyncFolder(directory: iCloud.appendingPathComponent("Meetings"), iCloudRoot: iCloud)
    let dirA = root.appendingPathComponent("A"), dirB = root.appendingPathComponent("B")

    let storeA = MeetingSessionStore(rootDirectory: dirA)
    let meeting = MeetingSession(
      title: "Planning", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
      endedAt: Date(timeIntervalSince1970: 1_800_000_600), status: .completed,
      transcriptTokens: [MeetingTranscriptToken(
        source: .microphone, startTime: 0, endTime: 1, text: "made-up words"
      )],
      manualNotesMarkdown: "made-up notes", notesMarkdown: "## Summary", audioFiles: ["microphone-1.caf"]
    )
    try await storeA.save(meeting)
    try await storeA.saveManualNotes("made-up notes", for: meeting.id, revision: 1)
    try Data([0]).write(to: dirA.appendingPathComponent("\(meeting.id)/microphone-1.caf"))

    let coordinatorA = try await loadedCoordinator(dirA)
    let coordinatorB = try await loadedCoordinator(dirB)
    let syncA = RecordSyncEngine(
      local: MeetingSyncLocal(coordinator: coordinatorA, meetingsDirectory: dirA),
      cloud: cloud, stateURL: nil
    )
    let syncB = RecordSyncEngine(
      local: MeetingSyncLocal(coordinator: coordinatorB, meetingsDirectory: dirB),
      cloud: cloud, stateURL: nil
    )
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    let received = try #require(coordinatorB.sessions.first { $0.id == meeting.id })
    #expect(received.title == "Planning")
    #expect(received.manualNotesMarkdown == "made-up notes")
    #expect(received.transcriptTokens.map(\.text) == ["made-up words"])
    #expect(received.audioFiles.isEmpty)
    // After a relaunch B still has it, notes included.
    let reloaded = await MeetingSessionStore(rootDirectory: dirB).loadAll()
    #expect(reloaded.first?.manualNotesMarkdown == "made-up notes")
    #expect(try await syncB.sync().uploaded == 0) // nothing echoes back

    // Deleting on B deletes on A, audio included.
    await coordinatorB.delete(received)
    await syncB.noteDeleted(meeting.id)
    _ = try await syncB.sync()
    _ = try await syncA.sync()
    #expect(coordinatorA.sessions.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: dirA.appendingPathComponent(meeting.id.uuidString).path))
  }

  @MainActor
  @Test func serviceDoesNothingWhileOff() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "ww.recordSync.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let iCloud = root.appendingPathComponent("iCloud", isDirectory: true)
    try FileManager.default.createDirectory(at: iCloud, withIntermediateDirectories: true)
    let service = RecordSyncService(
      history: HistoryStore(),
      meetings: try await loadedCoordinator(root.appendingPathComponent("Meetings")),
      defaults: defaults,
      iCloudRoot: iCloud,
      stateDirectory: root.appendingPathComponent("Sync"),
      meetingsDirectory: root.appendingPathComponent("Meetings"),
      observesChanges: false
    )
    #expect(!service.isEnabled)
    await service.syncNow()
    let contents = try FileManager.default.contentsOfDirectory(atPath: iCloud.path)
    #expect(contents.isEmpty)
    #expect(service.lastSyncedAt == nil)
  }
}
