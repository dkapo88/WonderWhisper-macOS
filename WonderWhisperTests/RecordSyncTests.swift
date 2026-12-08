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
    /// Files iCloud hasn't downloaded to this Mac: listed, but unreadable.
    var evicted: Set<String> = []
    /// Unresolved conflict versions per file.
    var conflicts: [String: [Data]] = [:]

    var isAvailable: Bool { lock.withLock { available } }
    var names: Set<String> { lock.withLock { Set(files.keys) } }

    func list() throws -> [String: Date] {
      lock.withLock {
        var listed = files.mapValues(\.date)
        for name in conflicts.keys where conflicts[name]?.isEmpty == false && listed[name] != nil {
          listed[name] = .distantFuture
        }
        for name in evicted where listed[name] != nil { listed[name] = .distantPast }
        return listed
      }
    }

    func read(_ name: String) throws -> [Data] {
      try lock.withLock {
        guard let file = files[name], !evicted.contains(name) else {
          throw CocoaError(.fileNoSuchFile)
        }
        return [file.data] + (conflicts[name] ?? [])
      }
    }

    func resolveConflicts(_ name: String, read: [Data]) {
      lock.withLock {
        for data in read {
          if let index = conflicts[name]?.firstIndex(of: data) { conflicts[name]?.remove(at: index) }
        }
        if conflicts[name]?.isEmpty == true { conflicts.removeValue(forKey: name) }
      }
    }

    /// Stands in for iCloud keeping both of two simultaneous writes.
    func addConflict(_ name: String, _ data: Data) {
      lock.withLock {
        conflicts[name, default: []].append(data)
        tick += 1
        files[name]?.date = Date(timeIntervalSince1970: tick)
      }
    }

    func current(_ name: String) -> Data? { lock.withLock { files[name]?.data } }

    func write(
      _ data: Data, to name: String, unless superseded: ((Data) -> Bool)?
    ) throws -> Date? {
      try lock.withLock {
        if let superseded, let current = files[name]?.data, superseded(current) { return nil }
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
  }

  /// One Mac's store, held in memory.
  final class FakeMac: RecordSyncLocal, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: (note: Note, date: Date)] = [:]
    var busy: Set<UUID> = []
    var limit: Int?
    /// Runs inside `write` before its check, standing in for a local edit landing mid-pass.
    var beforeWrite: (() -> Void)?
    /// Runs inside `read`, standing in for another Mac writing while this pass reads.
    var duringRead: (() -> Void)?

    var notes: [UUID: String] { lock.withLock { records.mapValues(\.note.text) } }

    func put(_ id: UUID, _ text: String, at seconds: TimeInterval) {
      lock.withLock { records[id] = (Note(text: text), Date(timeIntervalSince1970: seconds)) }
    }

    func drop(_ id: UUID) {
      lock.withLock { _ = records.removeValue(forKey: id) }
    }

    func list() async -> [UUID: Date]? { lock.withLock { records.mapValues(\.date) } }
    func windowLimit() async -> Int? { lock.withLock { limit } }
    func read(_ id: UUID) async -> Note? {
      duringRead?()
      return lock.withLock { records[id]?.note }
    }

    func write(_ record: Note, id: UUID, modifiedAt: Date, expected: Date?) async -> Bool {
      beforeWrite?()
      return lock.withLock {
        guard !busy.contains(id), records[id]?.date == expected else { return false }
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
    #expect(cloud.names.count == 3) // B's records stay in the cloud for B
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

  private func envelope(_ id: UUID, _ text: String?, at seconds: TimeInterval) throws -> Data {
    try RecordSyncEngine<FakeMac>.encode(RecordSyncEnvelope(
      id: id, modifiedAt: Date(timeIntervalSince1970: seconds), deleted: text == nil,
      record: text.map(Note.init)
    ))
  }

  @Test func conflictVersionsMergeWithTombstonesWinning() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let edited = UUID(), deleted = UUID()
    macA.put(edited, "first", at: 100)
    macA.put(deleted, "doomed", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    // iCloud kept both of two simultaneous writes: the newer edit sits in a conflict version,
    // and a delete loses the race for the current file to a later edit.
    let editedName = RecordSyncEngine<FakeMac>.fileName(edited)
    let deletedName = RecordSyncEngine<FakeMac>.fileName(deleted)
    cloud.addConflict(editedName, try envelope(edited, "newer edit", at: 300))
    _ = try cloud.write(try envelope(deleted, "edited after", at: 400), to: deletedName, unless: nil)
    cloud.addConflict(deletedName, try envelope(deleted, nil, at: 200))

    _ = try await syncA.sync()
    _ = try await syncB.sync()
    #expect(macA.notes == [edited: "newer edit"])
    #expect(macB.notes == [edited: "newer edit"])
    #expect(cloud.conflicts.isEmpty)
    // The tombstone is now the current file, so a new Mac never sees the record.
    let fresh = FakeMac()
    _ = try await engine(fresh, cloud).sync()
    #expect(fresh.notes == [edited: "newer edit"])
  }

  @Test func skewedClocksCanOnlyReorderEdits() async throws {
    // Mac A's clock runs ten minutes ahead.
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let shared = UUID(), deleted = UUID()
    macA.put(shared, "original", at: 1_000)
    macA.put(deleted, "to delete", at: 1_000)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    macA.put(shared, "earlier edit on A (fast clock)", at: 1_000 + 600 + 10)
    macB.put(shared, "later edit on B", at: 1_000 + 60)
    macA.put(deleted, "late edit on A (fast clock)", at: 1_000 + 600 + 20)
    macB.drop(deleted)
    await syncB.noteDeleted(deleted, at: Date(timeIntervalSince1970: 1_000 + 30))
    for _ in 0..<2 {
      _ = try await syncB.sync()
      _ = try await syncA.sync()
    }
    // Worst case: one edit loses to another. Nothing vanishes and the delete holds.
    #expect(macA.notes == [shared: "earlier edit on A (fast clock)"])
    #expect(macB.notes == macA.notes)
  }

  @Test func evictedCloudFilesAreNeverTreatedAsDeleted() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "shared", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    macB.drop(id)
    await syncB.noteDeleted(id, at: Date(timeIntervalSince1970: 150))
    _ = try await syncB.sync()
    // A has an offline edit, and its copy of the cloud file is still downloading.
    let name = RecordSyncEngine<FakeMac>.fileName(id)
    cloud.evicted = [name]
    macA.put(id, "offline edit", at: 200)
    let waiting = try await syncA.sync()
    #expect(waiting.uploaded == 0)
    cloud.evicted = []
    _ = try await syncA.sync()
    #expect(macA.notes.isEmpty)
    _ = try await syncB.sync()
    #expect(macB.notes.isEmpty)
  }

  @Test func aLocalEditDuringThePassIsNotOverwritten() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "original", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()
    macB.put(id, "cloud edit", at: 150)
    _ = try await syncB.sync()

    macA.beforeWrite = { macA.put(id, "local edit mid-pass", at: 200) }
    #expect(try await syncA.sync().downloaded == 0) // skipped, not marked synced
    macA.beforeWrite = nil
    _ = try await syncA.sync()
    _ = try await syncB.sync()
    #expect(macA.notes[id] == "local edit mid-pass")
    #expect(macB.notes[id] == "local edit mid-pass")
  }

  @Test func aCancelledPassWritesNothing() async throws {
    let cloud = FakeCloud()
    let mac = FakeMac()
    mac.put(UUID(), "private", at: 100)
    let sync = engine(mac, cloud)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await sync.sync()
    }
    _ = try await task.value
    #expect(cloud.names.isEmpty)
  }

  @Test func unreadableCloudFilesAreNeverOverwritten() async throws {
    let cloud = FakeCloud()
    let mac = FakeMac()
    let id = UUID()
    mac.put(id, "original", at: 100)
    let sync = engine(mac, cloud)
    _ = try await sync.sync()
    let name = RecordSyncEngine<FakeMac>.fileName(id)
    _ = try cloud.write(Data("written by a newer version".utf8), to: name, unless: nil)
    mac.put(id, "local edit", at: 200)
    #expect(try await sync.sync().uploaded == 0)
    #expect(cloud.current(name) == Data("written by a newer version".utf8))
  }

  @Test func aTombstoneArrivingDuringUploadIsKept() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "original", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    // B's delete lands in the cloud while A is reading its own edit to upload.
    macA.put(id, "edit on A", at: 300)
    macB.drop(id)
    macA.duringRead = {
      let name = RecordSyncEngine<FakeMac>.fileName(id)
      _ = try? cloud.write(try! self.envelope(id, nil, at: 200), to: name, unless: nil)
    }
    #expect(try await syncA.sync().uploaded == 0)
    macA.duringRead = nil
    _ = try await syncA.sync()
    #expect(macA.notes.isEmpty)
    let fresh = FakeMac()
    _ = try await engine(fresh, cloud).sync()
    #expect(fresh.notes.isEmpty)
  }

  @Test func onlyRealEditsUpload() async throws {
    let cloud = FakeCloud()
    let macA = FakeMac(), macB = FakeMac()
    let id = UUID()
    macA.put(id, "original", at: 100)
    let syncA = engine(macA, cloud), syncB = engine(macB, cloud)
    _ = try await syncA.sync()
    _ = try await syncB.sync()

    macA.put(id, "real edit on A", at: 150)
    _ = try await syncA.sync()
    // B re-saves its older copy for a local reason (an export): newer date, same synced fields.
    macB.put(id, "original", at: 200)
    let passB = try await syncB.sync()
    #expect(passB.uploaded == 0)
    #expect(macB.notes[id] == "real edit on A")
    // A real edit on B still uploads.
    macB.put(id, "real edit on B", at: 300)
    #expect(try await syncB.sync().uploaded == 1)
    _ = try await syncA.sync()
    #expect(macA.notes[id] == "real edit on B")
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
    let before = try #require(await macB.list())[id]
    #expect(await macB.write(edited, id: id, modifiedAt: Date().addingTimeInterval(60),
                             expected: before))
    _ = try await syncB.sync()
    _ = try await syncA.sync()
    let rawA = try JSONDecoder().decode(HistoryEntry.self, from: Data(contentsOf: macA
      .historyDirectory.appendingPathComponent("entries/\(id).json")))
    #expect(rawA.output == "edited on B")
    #expect(rawA.audioFilename == audio.lastPathComponent)
    // A local-only change (screenshot metadata) with a newer date doesn't upload.
    var localOnly = rawA
    localOnly.screenImageWidth = 640
    let entryA = macA.historyDirectory.appendingPathComponent("entries/\(id).json")
    try JSONEncoder().encode(localOnly).write(to: entryA)
    #expect(try await syncA.sync().uploaded == 0)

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
    _ = try folder.write(Data("x".utf8), to: "A.lzfse", unless: nil)
    #expect(try folder.write(Data("y".utf8), to: "A.lzfse", unless: { _ in true }) == nil)
    try Data().write(to: folder.directory.appendingPathComponent(".B.lzfse.icloud"))
    try Data().write(to: folder.directory.appendingPathComponent("notes.txt"))
    let listed = try folder.list()
    #expect(Set(listed.keys) == ["A.lzfse", "B.lzfse"])
    #expect(listed["B.lzfse"] == .distantPast) // still downloading, not deleted
    #expect(try folder.read("A.lzfse") == [Data("x".utf8)])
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
    // Its audio is on A: resuming here would replace the transcript, so it can't be resumed.
    #expect(MeetingCoordinator.audioIsOnAnotherMac(received))
    #expect(!coordinatorB.canResumeMeeting(received))
    let local = try #require(coordinatorA.sessions.first { $0.id == meeting.id })
    #expect(!MeetingCoordinator.audioIsOnAnotherMac(local))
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

  @MainActor
  @Test func availabilityRefreshesWhenICloudDriveComesOn() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let iCloud = root.appendingPathComponent("iCloud", isDirectory: true)
    let service = RecordSyncService(
      history: HistoryStore(),
      meetings: try await loadedCoordinator(root.appendingPathComponent("Meetings")),
      iCloudRoot: iCloud,
      stateDirectory: root.appendingPathComponent("Sync"),
      meetingsDirectory: root.appendingPathComponent("Meetings"),
      observesChanges: false
    )
    #expect(!service.isICloudAvailable)
    try FileManager.default.createDirectory(at: iCloud, withIntermediateDirectories: true)
    service.refreshAvailability()
    #expect(service.isICloudAvailable)
  }
}
