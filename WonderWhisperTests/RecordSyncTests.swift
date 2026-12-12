import Foundation
import Testing
@testable import WonderWhisper

/// One-way record sync: each Mac publishes only into its own folder, imports the others as a
/// cache, and a user's delete anywhere is a tombstone. All data here is made up; the shared
/// iCloud area is in memory or a temporary folder, never the real iCloud Drive.
struct RecordSyncTests {
  @Test func ownRecordsArePublishedAndOtherMacsShowThemAsImportedCopies() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("first note")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    var imported = await b.engine.importedRecords
    #expect(imported.map(\.record) == [Note(text: "first note")])
    #expect(imported.map(\.owner) == ["Mac A"])
    #expect(b.local.ids.isEmpty)

    a.edit(id, "edited note")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    imported = await b.engine.importedRecords
    #expect(imported.map(\.record) == [Note(text: "edited note")])
    #expect(world.foreignWrites.isEmpty)
  }

  @Test func deleteOfAnImportedCopyTombstonesItAndTheOwnerMovesItToTheBin() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("to delete")
    let kept = a.create("to keep")
    _ = await a.engine.sync()
    _ = await b.engine.sync()

    #expect(b.userDelete(id))
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "to keep")])
    #expect(world.file(b.folderID, RecordSyncEngine<FakeLocal>.tombstones, id) != nil)

    let summary = await a.engine.sync()
    #expect(summary.trashed == 1)
    #expect(a.local.note(id) == nil)
    #expect(a.local.binned(id) == Note(text: "to delete"))
    #expect(a.local.note(kept) == Note(text: "to keep"))
    #expect(world.file(a.folderID, "notes", id) == nil)
    // Tombstones are never withdrawn.
    _ = await b.engine.sync()
    #expect(world.file(b.folderID, RecordSyncEngine<FakeLocal>.tombstones, id) != nil)
    #expect(world.foreignWrites.isEmpty)
  }

  @Test func deleteOnTheOwnerRemovesTheCopyEverywhere() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B"), c = world.mac("Mac C")
    let id = a.create("shared")
    for mac in [a, b, c] { _ = await mac.engine.sync() }
    #expect(await c.engine.importedRecords.count == 1)

    #expect(a.userDelete(id))
    for mac in [a, b, c] { _ = await mac.engine.sync() }
    #expect(await b.engine.importedRecords.isEmpty)
    #expect(await c.engine.importedRecords.isEmpty)
    #expect(world.file(a.folderID, "notes", id) == nil)
  }

  @Test func aJournaledDeleteSurvivesAQuitAndIsPublishedLater() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("offline delete")
    _ = await a.engine.sync()
    _ = await b.engine.sync()

    b.cloud.configure { $0.available = false }
    #expect(b.userDelete(id))
    _ = await b.engine.sync()
    #expect(world.file(b.folderID, RecordSyncEngine<FakeLocal>.tombstones, id) == nil)

    b.relaunch()
    b.cloud.configure { $0.available = true }
    _ = await b.engine.sync()
    #expect(world.file(b.folderID, RecordSyncEngine<FakeLocal>.tombstones, id) != nil)
    #expect(await b.engine.importedRecords.isEmpty)
    _ = await a.engine.sync()
    #expect(a.local.binned(id) == Note(text: "offline delete"))
  }

  @Test func aNewerSchemaIsIgnoredAndNeverRewritten() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = UUID()
    let future = Data("""
      {"schema":2,"id":"\(id.uuidString)","owner":"Mac A","modifiedAt":0,"shape":"new"}
      """.utf8)
    world.put(future, a.folderID, "notes", id)
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.isEmpty)
    #expect(world.file(a.folderID, "notes", id) == future)
    #expect(RecordSyncEngine<FakeLocal>.decode(future) == nil)
  }

  @Test func notDownloadedUnreadableOrUnlistableNeverCountsAsGone() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("cached")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    let name = "\(a.folderID)/notes/\(RecordSyncEngine<FakeLocal>.fileName(id))"

    b.cloud.configure { $0.pending.insert(name) }
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.count == 1)

    b.cloud.configure { $0.pending = []; $0.failing.insert(a.folderID) }
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.count == 1)

    b.cloud.configure { $0.failing = [] }
    world.put(Data("not json".utf8), a.folderID, "notes", id)
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "cached")])

    // Only a readable listing without the file drops the copy (here: A's retention).
    a.local.remove(id)
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.isEmpty)
  }

  /// A clone publishes the same record from two folders: an unlistable folder's cached copy
  /// is still compared by date, so a newer copy shown before stays shown.
  @Test func anUnlistableFolderKeepsItsNewerCachedCopyOverAnOlderClone() async {
    let world = SyncWorld()
    let older = world.mac("Mac A"), newer = world.mac("Mac B"), reader = world.mac("Mac C")
    let id = UUID()
    older.create("old copy", id: id)
    newer.create("new copy", id: id)
    for mac in [older, newer, reader] { _ = await mac.engine.sync() }
    #expect(await reader.engine.importedRecords.map(\.record) == [Note(text: "new copy")])
    reader.cloud.configure { $0.failing.insert(newer.folderID) }
    _ = await reader.engine.sync()
    #expect(await reader.engine.importedRecords.map(\.record) == [Note(text: "new copy")])
  }

  /// #108: an edit landing between a pass's listing and its read is published under its own
  /// date, not the older listed one, so a clone's copy dated between the two never wins over it.
  @Test func anEditBetweenListAndReadIsPublishedWithItsOwnDate() async throws {
    let world = SyncWorld()
    let owner = world.mac("Mac A"), clone = world.mac("Mac B"), reader = world.mac("Mac C")
    let id = owner.create("listed")
    let listed = try #require(owner.local.store.get.records[id]?.date)
    // The hook runs on the pass's list (call 1), then on its read (call 2): the edit lands
    // right before the read.
    let calls = Locked(0)
    owner.local.hook.with { hook in
      hook = {
        guard calls.with({ $0 += 1; return $0 }) == 2 else { return }
        owner.edit(id, "edited")
      }
    }
    _ = await owner.engine.sync()
    owner.local.hook.with { $0 = nil }
    let edited = try #require(owner.local.store.get.records[id]?.date)
    #expect(listed < edited)
    let file = try #require(world.file(owner.folderID, "notes", id))
    let envelope = try #require(RecordSyncEngine<FakeLocal>.decode(file))
    #expect(envelope.record == Note(text: "edited"))
    #expect(envelope.modifiedAt == edited)

    // Another Mac publishes the same record dated between the listed and the edited dates.
    let between = listed.addingTimeInterval(edited.timeIntervalSince(listed) / 2)
    clone.local.store.with {
      $0.records[id] = FakeLocal.Entry(note: Note(text: "clone"), date: between)
    }
    _ = await clone.engine.sync()
    _ = await reader.engine.sync()
    #expect(await reader.engine.importedRecords.map(\.record) == [Note(text: "edited")])
    #expect(owner.local.note(id) == Note(text: "edited"))
    #expect(await owner.engine.sync().published == 0)
  }

  /// History publishes under the date its listing reports, so an unchanged entry is not
  /// published again on every pass.
  @Test func historyReadsAnEntryWithItsListedDate() async throws {
    let directory = Self.makeLibrary(
      at: SyncWorld.temporaryDirectory().appendingPathComponent("Mac A"), count: 2
    )
    let local = HistorySyncLocal(historyDirectory: directory)
    let listed = try #require(await local.list())
    #expect(listed.count == 2)
    for (id, date) in listed {
      let snapshot = try #require(await local.read(id))
      #expect(snapshot.modifiedAt == date)
      #expect(snapshot.record.id == id)
      #expect(snapshot.record.audioFilename == nil)
    }
  }

  @Test func aSeenTombstoneStaysAppliedWhenItsFolderCantBeListed() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B"), c = world.mac("Mac C")
    let id = a.create("deleted elsewhere")
    for mac in [a, b, c] { _ = await mac.engine.sync() }
    a.cloud.configure { $0.available = false }
    #expect(b.userDelete(id))
    _ = await b.engine.sync()
    _ = await c.engine.sync()
    #expect(await c.engine.importedRecords.isEmpty)
    c.cloud.configure { $0.failing.insert(b.folderID) }
    c.relaunch()
    _ = await c.engine.sync()
    #expect(await c.engine.importedRecords.isEmpty)
  }

  @Test func aNewerSchemaFileInTheOwnFolderIsNeverReplacedOrRemoved() async {
    let world = SyncWorld()
    let a = world.mac("Mac A")
    let kept = a.create("local copy")
    let orphan = UUID()
    let future = { (id: UUID) in
      Data(#"{"schema":2,"id":"\#(id.uuidString)","owner":"Mac A","modifiedAt":0}"#.utf8)
    }
    world.put(future(kept), a.folderID, "notes", kept)
    world.put(future(orphan), a.folderID, "notes", orphan)
    a.edit(kept, "edited locally")
    _ = await a.engine.sync()
    #expect(world.file(a.folderID, "notes", kept) == future(kept))
    #expect(world.file(a.folderID, "notes", orphan) == future(orphan))
  }

  @MainActor
  @Test func signedOutHidesImportedCopiesButKeepsOwnRecords() async throws {
    let base = SyncWorld.temporaryDirectory()
    let suite = "RecordSyncTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: RecordSyncService.enabledKey)
    let history = HistoryStore()
    let meetings = MeetingCoordinator(
      store: MeetingSessionStore(rootDirectory: base.appendingPathComponent("Meetings"))
    )
    let service = RecordSyncService(
      history: history, meetings: meetings, defaults: defaults,
      iCloudRoot: base.appendingPathComponent("signed-out"),
      stateDirectory: base.appendingPathComponent("Sync"), hardwareID: "hardware-1",
      observesChanges: false
    )
    let own = history.entries
    history.setImported([(
      record: HistoryEntry(id: UUID(), date: Date(), transcript: "t", output: "o"),
      owner: "Mac B"
    )])
    await service.syncNow()
    #expect(!service.isICloudAvailable)
    #expect(history.importedEntries.isEmpty)
    #expect(history.entries == own)
  }

  @Test func onlyADownloadedValidTombstoneDeletesARecord() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let junk = a.create("junk tombstone"), wrongID = a.create("tombstone for another id")
    let pending = a.create("tombstone not downloaded"), real = a.create("really deleted")
    let area = RecordSyncEngine<FakeLocal>.tombstones
    let tombstone = { (id: UUID) in try JSONEncoder().encode(RecordSyncTombstone(id: id)) }
    world.put(Data("{}".utf8), b.folderID, area, junk)
    world.put(try tombstone(UUID()), b.folderID, area, wrongID)
    world.put(try tombstone(pending), b.folderID, area, pending)
    world.put(try tombstone(real), b.folderID, area, real)
    let name = "\(b.folderID)/\(area)/\(RecordSyncEngine<FakeLocal>.fileName(pending))"
    a.cloud.configure { $0.pending.insert(name) }
    _ = await a.engine.sync()
    #expect(a.local.ids == [junk, wrongID, pending])
    #expect(a.local.binned(real) == Note(text: "really deleted"))
    #expect(world.file(b.folderID, area, junk) == Data("{}".utf8))
  }

  @Test func aDirectoryNamedLikeATombstoneIsNotListed() throws {
    let root = SyncWorld.temporaryDirectory()
    let folder = RecordSyncFolder(iCloudRoot: root)
    let id = UUID()
    try FileManager.default.createDirectory(
      at: folder.root.appendingPathComponent("mac/tombstones/\(id.uuidString).json"),
      withIntermediateDirectories: true
    )
    #expect(try folder.list("mac", "tombstones").isEmpty)
  }

  @Test func switchedOffJustBeforeTheBinMoveKeepsTheRecord() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("kept")
    _ = await b.engine.sync()
    #expect(b.userDelete(id))
    _ = await b.engine.sync()
    a.local.trashHook.with { $0 = { a.isOn.with { $0 = false } } }
    _ = await a.engine.sync()
    #expect(a.local.note(id) == Note(text: "kept"))
    #expect(a.local.binned(id) == nil)
  }

  @Test func journalSkipsBadLinesAndNeverMergesIntoACutLine() throws {
    let url = SyncWorld.temporaryDirectory().appendingPathComponent("deletes.log")
    let first = UUID(), second = UUID()
    var bytes = Data("\(first.uuidString)\n".utf8)
    bytes.append(contentsOf: [0xFF, 0xFE, 0x0A])
    bytes.append(Data("not-an-id\n12345678-cut".utf8))
    try bytes.write(to: url)
    #expect(RecordSyncJournal.append(second, to: url))
    #expect(RecordSyncJournal.read(url) == [first, second])
  }

  @MainActor
  @Test func syncOnMakesAnOwnDeleteGoToTheBinAndOffRemovesIt() async throws {
    let base = SyncWorld.temporaryDirectory()
    let suite = "RecordSyncTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let history = HistoryStore()
    let meetings = MeetingCoordinator(
      store: MeetingSessionStore(rootDirectory: base.appendingPathComponent("Meetings"))
    )
    let service = RecordSyncService(
      history: history, meetings: meetings, defaults: defaults,
      iCloudRoot: base.appendingPathComponent("iCloud"),
      stateDirectory: base.appendingPathComponent("Sync"), hardwareID: "hardware-1",
      observesChanges: false
    )
    #expect(history.onUserDelete?(UUID()) == .remove)
    await service.setEnabled(true)
    let id = UUID()
    #expect(meetings.onUserDelete?(id) == .moveToBin)
    #expect(history.onUserDelete?(id) == .moveToBin)
    #expect(RecordSyncJournal.read(base.appendingPathComponent("Sync/deletes.log")) == [id])
  }

  @MainActor
  @Test func reprocessNeverRecreatesADeletedHistoryEntry() async throws {
    let history = HistoryStore()
    let id = UUID()
    await history.replace(
      id: id, with: HistoryEntry(id: id, date: Date(), transcript: "t", output: "o")
    )
    let file = history.historyDirectory.appendingPathComponent("entries/\(id.uuidString).json")
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @MainActor
  @Test func anUnreadableMeetingManifestKeepsMeetingSyncFromTrustingTheList() async throws {
    let root = SyncWorld.temporaryDirectory().appendingPathComponent("Meetings")
    let broken = root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
    try Data("not a manifest".utf8).write(to: broken.appendingPathComponent("manifest.json"))
    let meetings = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    for _ in 0..<200 where meetings.isLoadingSessions {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!meetings.isLoadingSessions)
    #expect(meetings.syncSessionIDs == nil)
  }

  @Test func aDeleteJournaledDuringAPassIsNotReimported() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("deleted mid-pass")
    _ = await a.engine.sync()
    b.local.hook.with { hook in
      hook = { b.local.hook.with { $0 = nil }; _ = b.userDelete(id) }
    }
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.isEmpty)
  }

  /// A first enable on a large library: other Macs' records arrive before this Mac's own
  /// publish, and a quit during that publish keeps both the cache and what is already up.
  @Test func importsArriveBeforeOwnPublishAndSurviveAQuitMidPublish() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    a.create("from Mac A")
    _ = await a.engine.sync()
    let own = (0..<250).map { b.create("own \($0)") }
    let stateURL = b.directory.appendingPathComponent("state.json")
    let killed = b.directory.appendingPathComponent("state-at-quit.json")
    let reads = Locked(0)
    b.local.hook.with { hook in
      hook = {
        // The quit: a copy of the state as it is on disk 220 reads into the publish.
        guard reads.with({ $0 += 1; return $0 }) == 220 else { return }
        try? FileManager.default.copyItem(at: stateURL, to: killed)
      }
    }
    let seen = Locked<(texts: [String], ownUp: Int)?>(nil)
    _ = await b.engine.sync { imported in
      let ownUp = own.filter { world.file("folder-Mac B", "notes", $0) != nil }.count
      seen.with { $0 = (imported.map(\.record.text), ownUp) }
    }
    #expect(seen.get?.texts == ["from Mac A"])
    #expect(seen.get?.ownUp == 0)

    b.local.hook.with { $0 = nil }
    try FileManager.default.removeItem(at: stateURL)
    try FileManager.default.moveItem(at: killed, to: stateURL)
    b.relaunch()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "from Mac A")])
    #expect(await b.engine.state.published.count >= 200)
  }

  /// The state (tens of MB with meetings) is written, and the lists updated, only on a change.
  @Test func anUnchangedPassWritesNoStateAndSendsNoImports() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("first")
    b.create("own")
    _ = await a.engine.sync()
    let sends = Locked(0)
    let pass = { await b.engine.sync { _ in sends.with { $0 += 1 } } }
    _ = await pass()
    #expect(sends.get == 1)

    let stateURL = b.directory.appendingPathComponent("state.json")
    try FileManager.default.removeItem(at: stateURL)
    _ = await pass()
    #expect(!FileManager.default.fileExists(atPath: stateURL.path))
    #expect(sends.get == 1)

    a.edit(id, "edited")
    _ = await a.engine.sync()
    _ = await pass()
    #expect(FileManager.default.fileExists(atPath: stateURL.path))
    #expect(sends.get == 2)

    await b.engine.resendImports()
    _ = await pass()
    #expect(sends.get == 3)
    b.relaunch()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "edited")])
  }

  /// A `deletes.log` that can be listed but not read caches nothing: once it reads again, the
  /// journaled delete counts even though its size, date and file number never changed.
  @Test func anUnreadableJournalIsNotCachedAsEmpty() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let id = a.create("deleted on B")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    #expect(await b.engine.importedRecords.count == 1)

    #expect(b.userDelete(id))
    let path = b.journalURL.path
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
    _ = await b.engine.importedRecords
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)

    #expect(await b.engine.importedRecords.isEmpty)
  }

  /// Imported copies live one per file beside a small index, so a change rewrites only the
  /// copies that changed, and an older build can still read the index.
  @Test func importedCopiesAreStoredOnePerFileAndOnlyChangedOnesAreRewritten() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    let first = a.create("first"), second = a.create("second")
    _ = await a.engine.sync()
    _ = await b.engine.sync()

    let stateURL = b.directory.appendingPathComponent("state.json")
    let folder = b.directory.appendingPathComponent("state-imported")
    func copyURL(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }
    func fileNumber(_ id: UUID) throws -> Int? {
      try FileManager.default.attributesOfItem(atPath: copyURL(id).path)[.systemFileNumber] as? Int
    }
    var index = try JSONDecoder().decode(StoredNoteState.self, from: Data(contentsOf: stateURL))
    #expect(index.imported.isEmpty, "copies are not inlined in the index")
    #expect(Set(index.importedIDs ?? []) == [first, second])
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
      == [copyURL(first).lastPathComponent, copyURL(second).lastPathComponent])
    let untouched = try fileNumber(second)

    a.edit(first, "edited")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    #expect(try fileNumber(second) == untouched, "an unchanged copy was rewritten")
    #expect(String(decoding: try Data(contentsOf: copyURL(first)), as: UTF8.self).contains("edited"))

    _ = a.userDelete(first)
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    #expect(!FileManager.default.fileExists(atPath: copyURL(first).path))
    index = try JSONDecoder().decode(StoredNoteState.self, from: Data(contentsOf: stateURL))
    #expect(index.importedIDs == [second])
    #expect(index.tombstones.contains(first))

    b.relaunch()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "second")])
  }

  /// A `state.json` from an earlier build holds every imported copy inline: it loads with its
  /// copies, publish dates and tombstones, and the next save moves the copies into files.
  @Test func aMonolithicStateFromAnEarlierBuildMigratesWithoutLosingAnything() async throws {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    a.create("from Mac A")
    let doomed = a.create("deleted on Mac A")
    b.create("own")
    _ = await a.engine.sync()
    _ = await b.engine.sync()
    _ = a.userDelete(doomed)
    _ = await a.engine.sync()
    _ = await b.engine.sync()

    let state = await b.engine.state
    #expect(state.tombstones.contains(doomed))
    #expect(state.published.count == 1)
    let legacy = StoredNoteState(
      published: state.published, imported: state.imported, tombstones: state.tombstones,
      importedIDs: nil
    )
    let stateURL = b.directory.appendingPathComponent("state.json")
    let folder = b.directory.appendingPathComponent("state-imported")
    try FileManager.default.removeItem(at: folder)
    try JSONEncoder().encode(legacy).write(to: stateURL, options: .atomic)

    b.relaunch()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "from Mac A")])
    #expect(await b.engine.state.published == state.published)
    #expect(await b.engine.state.tombstones == state.tombstones)

    let summary = await b.engine.sync()
    #expect(summary.published == 0, "the publish dates survived the migration")
    let index = try JSONDecoder().decode(StoredNoteState.self, from: Data(contentsOf: stateURL))
    #expect(index.imported.isEmpty)
    #expect(Set(index.importedIDs ?? []) == Set(state.imported.keys))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)

    b.relaunch()
    #expect(await b.engine.importedRecords.map(\.record) == [Note(text: "from Mac A")])
    #expect(await b.engine.state.tombstones == state.tombstones)
  }

  @MainActor
  @Test func meetingsFromAnotherMacAreBrowsableWithNoLocalMeetings() {
    let root = SyncWorld.temporaryDirectory().appendingPathComponent("Meetings")
    let meetings = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    #expect(meetings.hasNoMeetings)
    let session = MeetingSession(
      title: "Imported", startedAt: Date(), automaticallyStarted: false, status: .completed
    )
    meetings.setImportedSessions([(record: session, owner: "Mac B")])
    #expect(meetings.sessions.isEmpty)
    #expect(!meetings.hasNoMeetings)
  }

  @Test func offSignedOutOrSwitchedOffMidPassWritesNothing() async {
    let world = SyncWorld()
    let a = world.mac("Mac A")
    for index in 0..<3 { _ = a.create("note \(index)") }

    a.isOn.with { $0 = false }
    _ = await a.engine.sync()
    a.isOn.with { $0 = true }
    a.cloud.configure { $0.available = false }
    _ = await a.engine.sync()
    #expect(world.fileCount == 0)

    a.cloud.configure { $0.available = true }
    a.local.hook.with { $0 = { a.isOn.with { $0 = false } } }
    _ = await a.engine.sync()
    #expect(world.fileCount == 0)
    #expect(a.local.ids.count == 3)
  }

  @Test func clearingImportedCopiesLeavesOwnRecords() async {
    let world = SyncWorld()
    let a = world.mac("Mac A"), b = world.mac("Mac B")
    _ = a.create("theirs")
    let mine = b.create("mine")
    for mac in [a, b] { _ = await mac.engine.sync() }
    #expect(await b.engine.importedRecords.count == 1)
    await b.engine.clearImported()
    #expect(await b.engine.importedRecords.isEmpty)
    #expect(b.local.note(mine) == Note(text: "mine"))
  }

  @Test func aClonedInstallationGetsItsOwnFolder() throws {
    let url = SyncWorld.temporaryDirectory().appendingPathComponent("identity.json")
    let first = RecordSyncIdentity.folderID(at: url, hardwareID: "hardware-1")
    #expect(RecordSyncIdentity.folderID(at: url, hardwareID: "hardware-1") == first)
    let clone = RecordSyncIdentity.folderID(at: url, hardwareID: "hardware-2")
    #expect(clone != first)
    #expect(RecordSyncIdentity.folderID(at: url, hardwareID: "hardware-2") == clone)
  }

  @Test func signedOutFolderNeverCreatesTheICloudRoot() {
    let missing = SyncWorld.temporaryDirectory().appendingPathComponent("no-icloud")
    let folder = RecordSyncFolder(iCloudRoot: missing)
    #expect(!folder.isAvailable)
    #expect(throws: (any Error).self) { try folder.folders() }
    #expect(throws: (any Error).self) { try folder.write(Data(), to: "x", "history", "a.json") }
    #expect(!FileManager.default.fileExists(atPath: missing.path))
  }

  @Test func folderRoundTripsAndListsEvictedPlaceholdersAsPending() throws {
    let root = SyncWorld.temporaryDirectory()
    let folder = RecordSyncFolder(iCloudRoot: root)
    try folder.write(Data("one".utf8), to: "mac", "history", "a.json")
    #expect(try folder.read("mac", "history", "a.json") == Data("one".utf8))
    #expect(try folder.folders() == ["mac"])
    let placeholder = folder.root.appendingPathComponent("mac/history/.b.json.icloud")
    try Data().write(to: placeholder)
    let listed = try folder.list("mac", "history")
    #expect(listed["b.json"] == .pending)
    if case .ready = listed["a.json"] {} else { Issue.record("a.json should be ready") }
    try folder.remove("mac", "history", "a.json")
    #expect(try folder.list("mac", "history")["a.json"] == nil)
    #expect(try folder.list("other", "history").isEmpty)
  }

  /// The case that sank the two-way design: two Macs with existing libraries (with audio) and
  /// different history limits turn sync on for the first time. Nothing may leave either Mac.
  @Test func firstEnableOnTwoMacsWithDifferentLimitsRemovesNothing() async throws {
    let base = SyncWorld.temporaryDirectory()
    let cloud = RecordSyncFolder(iCloudRoot: base.appendingPathComponent("iCloud"))
    try FileManager.default.createDirectory(at: cloud.iCloudRoot, withIntermediateDirectories: true)
    let libraries = [("Mac A", 3), ("Mac B", 8)].map { name, count in
      (name, Self.makeLibrary(at: base.appendingPathComponent(name), count: count))
    }
    let before = try libraries.map { try Self.snapshot($0.1) }
    let engines = libraries.map { name, directory in
      RecordSyncEngine(
        kind: "history", folderID: name, owner: name,
        local: HistorySyncLocal(historyDirectory: directory), cloud: cloud,
        stateURL: base.appendingPathComponent("\(name)-state.json"),
        journalURL: base.appendingPathComponent("\(name)-deletes.log"), isOn: { true }
      )
    }
    for _ in 0..<3 {
      for engine in engines { _ = await engine.sync() }
      for engine in engines.reversed() { _ = await engine.sync() }
    }
    #expect(try libraries.map { try Self.snapshot($0.1) } == before)
    #expect(await engines[0].importedRecords.count == 8)
    #expect(await engines[1].importedRecords.count == 3)
    #expect(await engines[0].importedRecords.allSatisfy { $0.record.audioFilename == nil })
  }

  @MainActor
  @Test func importedEntriesNeverCountAgainstHistoryRetention() {
    let store = HistoryStore()
    let own = store.entries
    let imported = (0..<(store.maxEntries + 20)).map { index in
      (record: HistoryEntry(
        id: UUID(), date: Date(timeIntervalSince1970: Double(index)), transcript: "t\(index)",
        output: "o\(index)"
      ), owner: "Mac B")
    }
    store.setImported(imported)
    #expect(store.entries == own)
    // The limit is this Mac's own: every imported entry is listed.
    #expect(store.importedEntries.count == store.maxEntries + 20)
    #expect(store.importedEntries.first?.output == "o\(store.maxEntries + 19)")
  }

  private static func makeLibrary(at directory: URL, count: Int) -> URL {
    let manager = FileManager.default
    for folder in ["entries", "audio"] {
      try? manager.createDirectory(
        at: directory.appendingPathComponent(folder), withIntermediateDirectories: true
      )
    }
    for index in 0..<count {
      let id = UUID()
      let entry = HistoryEntry(
        id: id, date: Date(timeIntervalSince1970: 1_000 + Double(index)),
        transcript: "sample \(index)", output: "Sample \(index).", audioFilename: "\(id).wav"
      )
      try? JSONEncoder().encode(entry)
        .write(to: directory.appendingPathComponent("entries/\(id).json"))
      try? Data(repeating: UInt8(index), count: 64)
        .write(to: directory.appendingPathComponent("audio/\(id).wav"))
    }
    return directory
  }

  private static func snapshot(_ directory: URL) throws -> [String: Data] {
    var files: [String: Data] = [:]
    for folder in ["entries", "audio"] {
      let sub = directory.appendingPathComponent(folder)
      for name in try FileManager.default.contentsOfDirectory(atPath: sub.path) {
        files["\(folder)/\(name)"] = try Data(contentsOf: sub.appendingPathComponent(name))
      }
    }
    return files
  }
}

/// Seeded random interleavings of three Macs: creates, edits, user deletes (on and off),
/// retention trims, busy records, iCloud outages, files not downloaded, unlistable folders,
/// switch-offs and relaunches, some of them landing in the middle of a pass. Oracle:
/// 1. no Mac ever writes outside its own folder;
/// 2. every own record ever created is on its owner byte for byte, unless a user deleted it or
///    the owner's retention trimmed it; only user-deleted records reach the Bin;
/// 3. after quiescence every Mac shows the same records: all created minus deleted and trimmed,
///    each imported copy equal to its owner's.
struct RecordSyncSimulationTests {
  static let seedCount: UInt64 = 300

  @Test func randomInterleavingsKeepOwnRecordsAndConverge() async {
    var failures = 0
    var coverage = SyncSimulation.Coverage()
    for seed in 0..<Self.seedCount {
      let simulation = SyncSimulation(seed: seed)
      if let failure = await simulation.run() {
        Issue.record("seed \(seed): \(failure)")
        failures += 1
        if failures >= 3 { break }
      }
      coverage.add(simulation.coverage.get)
    }
    // The generator must actually reach every scenario the oracle is about.
    let reached = coverage.importedDeletes > 250 && coverage.ownDeletes > 400
      && coverage.binned > 60 && coverage.trims > 400 && coverage.midPassActions > 1_500
      && coverage.offDeletes > 300 && coverage.pendingFlips > 300 && coverage.relaunches > 500
    #expect(reached, "\(coverage)")
    print("RecordSyncSimulation: \(Self.seedCount) seeds, \(failures) failures, \(coverage)")
  }
}

// MARK: - Fakes

/// `state.json` as an earlier build wrote it (`importedIDs` nil, copies inline) and as this
/// build writes it; an earlier build decodes the same keys minus `importedIDs`.
private struct StoredNoteState: Codable {
  var published: [UUID: Date]
  var imported: [UUID: RecordSyncEngine<FakeLocal>.Imported]
  var tombstones: Set<UUID>
  var importedIDs: [UUID]?
}

private struct Note: Codable, Sendable, Equatable {
  var text: String
}

private final class Locked<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) { self.value = value }

  var get: Value { with { $0 } }

  @discardableResult
  func with<T>(_ body: (inout Value) throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }
}

private struct CloudFile {
  var data: Data
  var date: Date
}

private struct SharedCloud {
  var files: [String: [String: [String: CloudFile]]] = [:]
  var clock = 0.0
  var foreignWrites: [String] = []
}

/// One Mac's view of the shared in-memory iCloud area.
private final class MemoryCloud: RecordSyncCloud, @unchecked Sendable {
  struct View {
    var available = true
    /// "folder/area/name" not downloaded on this Mac.
    var pending: Set<String> = []
    /// Folders this Mac can't list right now.
    var failing: Set<String> = []
  }

  let shared: Locked<SharedCloud>
  let folderID: String
  private let view = Locked(View())

  init(shared: Locked<SharedCloud>, folderID: String) {
    self.shared = shared
    self.folderID = folderID
  }

  func configure(_ body: (inout View) -> Void) { view.with(body) }

  var isAvailable: Bool { view.get.available }

  func folders() throws -> [String] {
    guard isAvailable else { throw CocoaError(.fileReadNoSuchFile) }
    return shared.get.files.keys.sorted()
  }

  func list(_ folder: String, _ area: String) throws -> [String: RecordSyncFile] {
    let state = view.get
    guard state.available, !state.failing.contains(folder) else {
      throw CocoaError(.fileReadUnknown)
    }
    var result: [String: RecordSyncFile] = [:]
    for (name, file) in shared.get.files[folder]?[area] ?? [:] {
      let pending = state.pending.contains("\(folder)/\(area)/\(name)")
      result[name] = pending ? .pending : .ready(file.date)
    }
    return result
  }

  func read(_ folder: String, _ area: String, _ name: String) throws -> Data {
    guard isAvailable, let data = shared.get.files[folder]?[area]?[name]?.data else {
      throw CocoaError(.fileReadNoSuchFile)
    }
    return data
  }

  func write(_ data: Data, to folder: String, _ area: String, _ name: String) throws {
    guard isAvailable else { throw CocoaError(.fileWriteNoPermission) }
    shared.with {
      if folder != folderID { $0.foreignWrites.append("\(folderID) wrote \(folder)/\(name)") }
      $0.clock += 1
      $0.files[folder, default: [:]][area, default: [:]][name] = CloudFile(
        data: data, date: Date(timeIntervalSince1970: $0.clock)
      )
    }
  }

  func remove(_ folder: String, _ area: String, _ name: String) throws {
    guard isAvailable else { throw CocoaError(.fileWriteNoPermission) }
    shared.with {
      if folder != folderID { $0.foreignWrites.append("\(folderID) removed \(folder)/\(name)") }
      $0.files[folder]?[area]?[name] = nil
    }
  }
}

/// A Mac's own records. `hook` runs inside a pass (on every read) to interleave user actions.
private final class FakeLocal: RecordSyncLocal, @unchecked Sendable {
  struct Entry {
    var note: Note
    var date: Date
  }

  struct Store {
    var records: [UUID: Entry] = [:]
    var bin: [UUID: Note] = [:]
    var busy: Set<UUID> = []
    var listFails = false
  }

  let store = Locked(Store())
  let hook = Locked<(@Sendable () -> Void)?>(nil)

  var ids: Set<UUID> { Set(store.get.records.keys) }
  func note(_ id: UUID) -> Note? { store.get.records[id]?.note }
  func binned(_ id: UUID) -> Note? { store.get.bin[id] }
  func remove(_ id: UUID) { store.with { $0.records[id] = nil } }

  func list() async -> [UUID: Date]? {
    hook.get?()
    let current = store.get
    return current.listFails ? nil : current.records.mapValues(\.date)
  }

  func read(_ id: UUID) async -> (record: Note, modifiedAt: Date)? {
    hook.get?()
    let current = store.get
    guard !current.busy.contains(id), let entry = current.records[id] else { return nil }
    return (entry.note, entry.date)
  }

  /// Runs just before a Bin move, after the engine's own checks.
  let trashHook = Locked<(@Sendable () -> Void)?>(nil)

  func trash(_ id: UUID, if allowed: @escaping @Sendable () -> Bool) async -> Bool {
    trashHook.get?()
    guard allowed() else { return false }
    return store.with { store in
      guard !store.busy.contains(id) else { return false }
      if let entry = store.records.removeValue(forKey: id) { store.bin[id] = entry.note }
      return true
    }
  }
}

private final class TestMac: @unchecked Sendable {
  let name: String
  let folderID: String
  let cloud: MemoryCloud
  let local = FakeLocal()
  let isOn = Locked(true)
  let directory: URL
  private let clock: Locked<Double>
  private(set) var engine: RecordSyncEngine<FakeLocal>!

  init(name: String, shared: Locked<SharedCloud>, clock: Locked<Double>, directory: URL) {
    self.name = name
    folderID = "folder-\(name)"
    self.clock = clock
    self.directory = directory
    cloud = MemoryCloud(shared: shared, folderID: folderID)
    relaunch()
  }

  var journalURL: URL { directory.appendingPathComponent("deletes.log") }

  func relaunch() {
    let isOn = isOn
    engine = RecordSyncEngine(
      kind: "notes", folderID: folderID, owner: name, local: local, cloud: cloud,
      stateURL: directory.appendingPathComponent("state.json"), journalURL: journalURL,
      isOn: { isOn.get }
    )
  }

  private func tick() -> Date {
    Date(timeIntervalSince1970: clock.with { $0 += 1; return $0 })
  }

  @discardableResult
  func create(_ text: String, id: UUID = UUID()) -> UUID {
    let date = tick()
    local.store.with { $0.records[id] = FakeLocal.Entry(note: Note(text: text), date: date) }
    return id
  }

  func edit(_ id: UUID, _ text: String) {
    let date = tick()
    local.store.with { $0.records[id] = FakeLocal.Entry(note: Note(text: text), date: date) }
  }

  /// The app's delete: while sync is on, journaled first and an own record goes to the Bin;
  /// while off, an own record is removed.
  func userDelete(_ id: UUID) -> Bool {
    guard isOn.get else {
      local.remove(id)
      return true
    }
    guard RecordSyncJournal.append(id, to: journalURL) else { return false }
    local.store.with {
      if let entry = $0.records.removeValue(forKey: id) { $0.bin[id] = entry.note }
    }
    return true
  }
}

private final class SyncWorld: @unchecked Sendable {
  let shared = Locked(SharedCloud())
  let clock = Locked(0.0)
  let directory = SyncWorld.temporaryDirectory()

  static func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordSyncTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  func mac(_ name: String) -> TestMac {
    TestMac(
      name: name, shared: shared, clock: clock,
      directory: directory.appendingPathComponent(UUID().uuidString)
    )
  }

  var foreignWrites: [String] { shared.get.foreignWrites }

  var fileCount: Int {
    shared.get.files.values.flatMap(\.values).map(\.count).reduce(0, +)
  }

  func file(_ folder: String, _ area: String, _ id: UUID) -> Data? {
    shared.get.files[folder]?[area]?[RecordSyncEngine<FakeLocal>.fileName(id)]?.data
  }

  func put(_ data: Data, _ folder: String, _ area: String, _ id: UUID) {
    shared.with {
      $0.clock += 1
      $0.files[folder, default: [:]][area, default: [:]][RecordSyncEngine<FakeLocal>.fileName(id)] =
        CloudFile(data: data, date: Date(timeIntervalSince1970: $0.clock))
    }
  }
}

// MARK: - Simulation

private struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) {
    state = seed &+ 0x9E37_79B9_7F4A_7C15
  }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

private final class SyncSimulation: @unchecked Sendable {
  struct Coverage {
    var importedDeletes = 0, ownDeletes = 0, offDeletes = 0, binned = 0, trims = 0
    var midPassActions = 0, pendingFlips = 0, relaunches = 0

    mutating func add(_ other: Coverage) {
      importedDeletes += other.importedDeletes
      ownDeletes += other.ownDeletes
      offDeletes += other.offDeletes
      binned += other.binned
      trims += other.trims
      midPassActions += other.midPassActions
      pendingFlips += other.pendingFlips
      relaunches += other.relaunches
    }
  }

  struct Oracle {
    var owner: [UUID: Int] = [:]
    var latest: [UUID: Note] = [:]
    var userDeleted: Set<UUID> = []
    var trimmed: Set<UUID> = []
    var texts = 0
  }

  let world: SyncWorld
  let macs: [TestMac]
  let limits: [Int]
  let rng: Locked<SeededGenerator>
  let oracle = Locked(Oracle())
  let coverage = Locked(Coverage())
  /// What each Mac showed after its last pass (the user can only delete what they see).
  let shown: Locked<[[UUID]]>

  init(seed: UInt64) {
    var generator = SeededGenerator(seed: seed)
    let world = SyncWorld()
    self.world = world
    macs = (0..<3).map { world.mac("Mac \($0)") }
    limits = (0..<3).map { _ in Int.random(in: 2...5, using: &generator) }
    rng = Locked(generator)
    shown = Locked([[], [], []])
  }

  func random(_ range: ClosedRange<Int>) -> Int { rng.with { Int.random(in: range, using: &$0) } }
  func chance(_ percent: Int) -> Bool { random(1...100) <= percent }

  func run() async -> String? {
    let action: @Sendable () -> Void = { [weak self] in
      if self?.chance(40) == true { self?.userAction(mid: true) }
    }
    for mac in macs { mac.local.hook.with { $0 = action } }
    for _ in 0..<80 {
      if chance(55) {
        let mac = macs[random(0...2)]
        if chance(8) {
          mac.relaunch()
          coverage.with { $0.relaunches += 1 }
        }
        await pass(mac)
      } else {
        userAction(mid: false)
      }
      if let failure = check() { return failure }
    }
    // Quiescence: everything online, downloaded, idle and on.
    for mac in macs {
      mac.local.hook.with { $0 = nil }
      mac.cloud.configure { $0 = MemoryCloud.View() }
      mac.local.store.with { $0.busy = []; $0.listFails = false }
      mac.isOn.with { $0 = true }
    }
    for _ in 0..<3 { for mac in macs { await pass(mac) } }
    if let failure = check() { return failure }
    return await converged()
  }

  private func pass(_ mac: TestMac) async {
    let summary = await mac.engine.sync()
    coverage.with { $0.binned += summary.trashed }
    if !mac.isOn.get { await mac.engine.clearImported() }
    let imported = await mac.engine.state.imported.keys
    let index = macs.firstIndex { $0 === mac } ?? 0
    let visible = (Array(mac.local.ids) + Array(imported)).sorted { $0.uuidString < $1.uuidString }
    shown.with { $0[index] = visible }
  }

  /// One random user or environment action; `mid` ones land inside another pass.
  private func userAction(mid: Bool) {
    let index = random(0...2)
    let mac = macs[index]
    if mid { coverage.with { $0.midPassActions += 1 } }
    switch random(0...9) {
    case 0, 1, 2:
      let id = mac.create(nextText(), id: nextID())
      oracle.with { $0.owner[id] = index; $0.latest[id] = mac.local.note(id) }
      trim(index)
    case 3:
      let ids = mac.local.ids.sorted { $0.uuidString < $1.uuidString }
      guard !ids.isEmpty else { return }
      let id = ids[random(0...(ids.count - 1))]
      mac.edit(id, nextText())
      oracle.with { $0.latest[id] = mac.local.note(id) }
    case 4, 5:
      let candidates = shown.get[index].filter { mac.isOn.get || mac.local.ids.contains($0) }
      guard !candidates.isEmpty else { return }
      let id = candidates[random(0...(candidates.count - 1))]
      let own = mac.local.ids.contains(id), on = mac.isOn.get
      guard mac.userDelete(id) else { return }
      oracle.with { _ = $0.userDeleted.insert(id) }
      coverage.with {
        if !on { $0.offDeletes += 1 } else if own { $0.ownDeletes += 1 } else {
          $0.importedDeletes += 1
        }
      }
    case 6:
      mac.cloud.configure { $0.available.toggle() }
    case 7:
      let other = macs[(index + random(1...2)) % 3]
      let names = world.shared.get.files[other.folderID]?["notes"]?.keys.sorted() ?? []
      guard let name = names.first(where: { _ in chance(50) }) ?? names.first else { return }
      let key = "\(other.folderID)/notes/\(name)"
      mac.cloud.configure { if !$0.pending.insert(key).inserted { $0.pending.remove(key) } }
      coverage.with { $0.pendingFlips += 1 }
      if chance(20) {
        mac.cloud.configure {
          if !$0.failing.insert(other.folderID).inserted { $0.failing.remove(other.folderID) }
        }
      }
    case 8:
      if let id = mac.local.ids.min(by: { $0.uuidString < $1.uuidString }) {
        mac.local.store.with { if !$0.busy.insert(id).inserted { $0.busy.remove(id) } }
      }
      if chance(20) { mac.local.store.with { $0.listFails.toggle() } }
    default:
      if !mid || chance(30) { mac.isOn.with { $0.toggle() } }
    }
  }

  /// Seeded ids, so a failing seed replays exactly.
  private func nextID() -> UUID {
    rng.with { generator in
      let high = generator.next(), low = generator.next()
      let bytes = (0..<16).map {
        UInt8(truncatingIfNeeded: ($0 < 8 ? high : low) >> (8 * ($0 % 8)))
      }
      return UUID(uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
      ))
    }
  }

  private func nextText() -> String {
    oracle.with { $0.texts += 1; return "note \($0.texts)" }
  }

  /// The owner's retention keeps its newest own records only (imported copies don't count).
  private func trim(_ index: Int) {
    let mac = macs[index]
    let records = mac.local.store.get.records
    guard records.count > limits[index] else { return }
    let oldest = records.sorted { $0.value.date < $1.value.date }
      .prefix(records.count - limits[index]).map(\.key)
    for id in oldest {
      mac.local.remove(id)
      oracle.with { _ = $0.trimmed.insert(id) }
      coverage.with { $0.trims += 1 }
    }
  }

  private func check() -> String? {
    if let write = world.foreignWrites.first { return "foreign write: \(write)" }
    let oracle = oracle.get
    for (id, index) in oracle.owner {
      let store = macs[index].local.store.get
      if let entry = store.records[id] {
        if Data(entry.note.text.utf8) != oracle.latest[id].map({ Data($0.text.utf8) }) {
          return "own record \(id) changed on its owner"
        }
      } else if !oracle.userDeleted.contains(id) && !oracle.trimmed.contains(id) {
        return "own record \(id) vanished from its owner without a delete or trim"
      }
      if store.bin[id] != nil && !oracle.userDeleted.contains(id) {
        return "record \(id) went to the Bin without a user delete"
      }
    }
    return nil
  }

  private func converged() async -> String? {
    let oracle = oracle.get
    let expected = Set(oracle.owner.keys)
      .subtracting(oracle.userDeleted).subtracting(oracle.trimmed)
    for (index, mac) in macs.enumerated() {
      let imported = await mac.engine.state.imported
      let visible = mac.local.ids.union(imported.keys)
      if visible != expected {
        print("RecordSyncSimulation extra", visible.subtracting(expected))
        print("RecordSyncSimulation missing", expected.subtracting(visible))
        return "Mac \(index) shows \(visible.count) records, expected \(expected.count)"
      }
      for (id, copy) in imported where copy.envelope.record != oracle.latest[id] {
        return "Mac \(index) shows a stale copy of \(id)"
      }
    }
    return nil
  }
}
