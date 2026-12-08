import CryptoKit
import Foundation
import OSLog

/// This Mac's copy of one synced kind (history entries or meetings). Dates are the local
/// modification dates the engine compares against the cloud (last writer wins).
protocol RecordSyncLocal: Sendable {
  associatedtype Record: Codable & Sendable
  /// Every local record id with its modification date; nil while the store is not ready.
  func list() async -> [UUID: Date]?
  /// Only the newest N records (local and cloud together) sync; nil syncs everything.
  func windowLimit() async -> Int?
  /// The record as it should travel (text only), or nil when it can't sync right now.
  func read(_ id: UUID) async -> Record?
  /// Applies a record from another Mac, leaving its local modification date at `modifiedAt`.
  /// Returns false, to be retried next pass, when the record is busy here or no longer has the
  /// local date `expected` (nil: absent) the decision was made on.
  func write(_ record: Record, id: UUID, modifiedAt: Date, expected: Date?) async -> Bool
  /// Removes a record another Mac deleted. Returns false when busy.
  func remove(_ id: UUID) async -> Bool
}

/// One cloud file: a record, or a tombstone (`deleted`, no record) that keeps it deleted.
struct RecordSyncEnvelope<Record: Codable>: Codable {
  let id: UUID
  let modifiedAt: Date
  let deleted: Bool
  let record: Record?
}

/// What this Mac remembers between passes, in `Sync/<kind>-state.json`.
struct RecordSyncState: Codable, Equatable {
  struct CloudEntry: Codable, Equatable {
    /// The file's modification date when last read; a change means it must be read again.
    var fileDate: Date
    var modifiedAt: Date
    var deleted: Bool
  }

  /// Records both sides last agreed on, by id. A record that is known but missing here was
  /// removed on this Mac without a user delete (history retention) and is never downloaded
  /// again; one known but missing from the cloud was trimmed there and is not uploaded again
  /// unless it changes here.
  var known: [String: Date] = [:]
  var cloud: [String: CloudEntry] = [:]
  /// User deletes not yet written to the cloud as tombstones.
  var pendingDeletes: [String: Date] = [:]
  /// Hash of the synced fields last agreed per id: a re-save that changes only local fields
  /// (an export path, audio) moves the file date but must not upload.
  var hashes: [String: String] = [:]
}

struct RecordSyncSummary: Equatable, Sendable {
  var uploaded = 0
  var downloaded = 0
  var removedLocally = 0
  var failures = 0
  var skipped = false

  var changedLocally: Bool { downloaded > 0 || removedLocally > 0 }
}

/// Merges a local store with a cloud folder, one file per record. Merge, never replace: both
/// sides end up with the union. Per record the newer modification date wins; a tombstone always
/// wins, so a deleted record never comes back. Every step is idempotent, so a pass cut short by
/// a crash or an IO error is finished by the next one.
actor RecordSyncEngine<Local: RecordSyncLocal> {
  static var tolerance: TimeInterval { 0.01 }

  let local: Local
  let cloud: any RecordSyncCloud
  private let stateURL: URL?
  private(set) var state: RecordSyncState
  /// Records whose upload is in flight; a delete landing meanwhile must still become a tombstone.
  private var uploading: Set<String> = []

  init(local: Local, cloud: any RecordSyncCloud, stateURL: URL?) {
    self.local = local
    self.cloud = cloud
    self.stateURL = stateURL
    state = stateURL
      .flatMap { try? Data(contentsOf: $0) }
      .flatMap { try? JSONDecoder().decode(RecordSyncState.self, from: $0) }
      ?? RecordSyncState()
  }

  /// A user deleted a record here. Only records that ever synced need a tombstone.
  func noteDeleted(_ id: UUID, at date: Date = Date()) {
    let key = id.uuidString
    guard state.known[key] != nil || state.cloud[key] != nil || uploading.contains(key) else {
      return
    }
    state.pendingDeletes[key] = date
    saveState()
  }

  func sync() async throws -> RecordSyncSummary {
    var summary = RecordSyncSummary()
    guard cloud.isAvailable, let localDates = await local.list() else {
      summary.skipped = true
      return summary
    }
    defer { saveState() }
    var (fetched, downloading) = try refreshCloud()

    flushPendingDeletes(&summary)

    let inWindow = await window(localDates)
    let ids = Set(localDates.keys).union(state.cloud.keys.compactMap(UUID.init(uuidString:)))
    // Sorted, so a pass is deterministic (and a failing test seed reproduces).
    for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) where !downloading.contains(id) {
      // Turned off mid-pass: stop here; every step so far is already consistent.
      if Task.isCancelled { break }
      let key = id.uuidString
      let localDate = localDates[id]
      let cloudEntry = state.cloud[key]
      if let cloudEntry, cloudEntry.deleted {
        if localDate != nil, state.pendingDeletes[key] == nil {
          guard await local.remove(id) else { continue }
          summary.removedLocally += 1
        }
        state.known[key] = cloudEntry.modifiedAt
        continue
      }
      // Outside the history window: retention drops it here, so it neither uploads nor
      // downloads. Its cloud copy stays: another Mac may still keep it, and after deletes it can
      // come back into the window.
      guard inWindow.contains(id) else { continue }
      switch (localDate, cloudEntry) {
      case let (localDate?, cloudEntry?):
        if localDate.timeIntervalSince(cloudEntry.modifiedAt) > Self.tolerance {
          await upload(id, modifiedAt: localDate, cloudEntry: cloudEntry, fetched: &fetched,
                       summary: &summary)
        } else if cloudEntry.modifiedAt.timeIntervalSince(localDate) > Self.tolerance {
          await download(id, entry: cloudEntry, expected: localDate, fetched: &fetched,
                         summary: &summary)
        } else {
          state.known[key] = cloudEntry.modifiedAt
        }
      case let (localDate?, nil):
        // Agreed before and unchanged since: another Mac trimmed it out of its history
        // window. Uploading it again would loop between Macs with different limits.
        if let agreed = state.known[key],
           abs(localDate.timeIntervalSince(agreed)) <= Self.tolerance { continue }
        await upload(id, modifiedAt: localDate, cloudEntry: nil, fetched: &fetched,
                     summary: &summary)
      case let (nil, cloudEntry?):
        if state.known[key] == nil {
          await download(id, entry: cloudEntry, expected: nil, fetched: &fetched,
                         summary: &summary)
        }
      case (nil, nil):
        state.known.removeValue(forKey: key)
      }
    }
    // Deletes made while this pass was running (including during an upload) go out now.
    if !Task.isCancelled { flushPendingDeletes(&summary) }
    // Forget records that are gone from both sides.
    for key in state.known.keys where state.cloud[key] == nil && state.pendingDeletes[key] == nil {
      if let id = UUID(uuidString: key), localDates[id] == nil {
        state.known.removeValue(forKey: key)
      }
    }
    return summary
  }

  /// Writes a tombstone for every user delete not yet in the cloud.
  private func flushPendingDeletes(_ summary: inout RecordSyncSummary) {
      for key in state.pendingDeletes.keys.sorted() {
        guard let deletedAt = state.pendingDeletes[key] else { continue }
        if Task.isCancelled { break }
        guard let id = UUID(uuidString: key) else { continue }
        if state.cloud[key]?.deleted != true {
          let tombstone = RecordSyncEnvelope<Local.Record>(
            id: id, modifiedAt: deletedAt, deleted: true, record: nil
          )
          do {
            let fileDate = try cloud.write(Self.encode(tombstone), to: Self.fileName(id), unless: nil)
              ?? .distantPast
            state.cloud[key] = .init(fileDate: fileDate, modifiedAt: deletedAt, deleted: true)
            summary.uploaded += 1
          } catch {
            summary.failures += 1
            continue
          }
        }
        state.known[key] = deletedAt
        state.pendingDeletes.removeValue(forKey: key)
      }
  }

  /// Re-reads cloud files whose modification date changed since the last pass, merging any
  /// iCloud conflict versions. Also returns the ids whose file iCloud hasn't downloaded yet:
  /// they keep their cached state and are left alone until it arrives.
  private func refreshCloud() throws -> ([UUID: RecordSyncEnvelope<Local.Record>], Set<UUID>) {
    let files = try cloud.list()
    var fetched: [UUID: RecordSyncEnvelope<Local.Record>] = [:]
    var downloading: Set<UUID> = []
    var present: Set<String> = []
    for name in files.keys.sorted() {
      guard let fileDate = files[name], let id = Self.id(fromFileName: name) else { continue }
      let key = id.uuidString
      present.insert(key)
      if fileDate == .distantPast { downloading.insert(id) }
      if fileDate == .distantPast { continue }
      if fileDate != .distantFuture, state.cloud[key]?.fileDate == fileDate { continue }
      let raw = (try? cloud.read(name)) ?? []
      let versions = raw.compactMap { try? Self.decode($0) }.filter { $0.id == id }
      guard let winner = Self.winner(versions) else {
        Logger(subsystem: AppConfig.bundleIdentifier, category: "RecordSync")
          .error("Skipped unreadable cloud record \(name, privacy: .public)")
        downloading.insert(id) // unknown content: never overwrite it
        continue
      }
      var date = fileDate
      if versions.count > 1 {
        // First make the winner the current file; only a later pass that reads it back as
        // current drops the versions, and only the ones it read (never one that arrived since).
        if winner.modifiedAt != versions[0].modifiedAt || winner.deleted != versions[0].deleted {
          guard let encoded = try? Self.encode(winner),
                let written = try? cloud.write(encoded, to: name, unless: {
                  Self.supersedes($0, winner)
                }) else {
            downloading.insert(id) // changed again meanwhile: settle it next pass
            continue
          }
          _ = written
          date = Date(timeIntervalSince1970: 0) // read it back next pass
        } else {
          cloud.resolveConflicts(name, read: Array(raw.dropFirst()))
        }
      }
      fetched[id] = winner
      state.cloud[key] = .init(fileDate: date, modifiedAt: winner.modifiedAt, deleted: winner.deleted)
    }
    for key in state.cloud.keys where !present.contains(key) {
      state.cloud.removeValue(forKey: key)
    }
    return (fetched, downloading)
  }

  /// True when the cloud file now holds something `incoming` must not replace: a tombstone, a
  /// newer edit, or content this Mac can't read.
  static func supersedes(_ current: Data, _ incoming: RecordSyncEnvelope<Local.Record>) -> Bool {
    if incoming.deleted { return false }
    guard let existing = try? decode(current) else { return true }
    return existing.deleted
      || existing.modifiedAt.timeIntervalSince(incoming.modifiedAt) > tolerance
  }

  /// Hash of exactly the fields that travel (dates at the second, as meetings are saved).
  static func contentHash(_ record: Local.Record) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(record) else { return "" }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// A tombstone beats any edit, whatever the clocks say; otherwise the newest edit wins.
  static func winner(
    _ versions: [RecordSyncEnvelope<Local.Record>]
  ) -> RecordSyncEnvelope<Local.Record>? {
    versions.first(where: \.deleted) ?? versions.max { $0.modifiedAt < $1.modifiedAt }
  }

  /// The newest `limit` records over local and cloud (all of them without a limit).
  private func window(_ localDates: [UUID: Date]) async -> Set<UUID> {
    // Records about to be deleted don't take a place in the window.
    var dates = localDates.filter {
      state.cloud[$0.key.uuidString]?.deleted != true && state.pendingDeletes[$0.key.uuidString] == nil
    }
    let live = state.cloud.filter { !$0.value.deleted }
    guard let limit = await local.windowLimit() else {
      return Set(dates.keys).union(live.keys.compactMap(UUID.init(uuidString:)))
    }
    for (key, entry) in live {
      guard let id = UUID(uuidString: key) else { continue }
      if let localDate = dates[id], localDate.timeIntervalSince(entry.modifiedAt) > Self.tolerance,
         let record = await local.read(id), Self.contentHash(record) == state.hashes[key] {
        dates[id] = entry.modifiedAt // a local-only re-save doesn't make a record newer
      } else {
        dates[id] = max(dates[id] ?? .distantPast, entry.modifiedAt)
      }
    }
    let newest = dates.sorted {
      $0.value != $1.value ? $0.value > $1.value : $0.key.uuidString < $1.key.uuidString
    }
    return Set(newest.prefix(max(0, limit)).map(\.key))
  }

  private func upload(
    _ id: UUID,
    modifiedAt: Date,
    cloudEntry: RecordSyncState.CloudEntry?,
    fetched: inout [UUID: RecordSyncEnvelope<Local.Record>],
    summary: inout RecordSyncSummary
  ) async {
    let key = id.uuidString
    uploading.insert(key)
    defer { uploading.remove(key) }
    guard let record = await local.read(id) else { return }
    let hash = Self.contentHash(record)
    if hash == state.hashes[key] {
      // Only local fields changed here. Take a newer edit from another Mac, if any.
      if let cloudEntry, let agreed = state.known[key],
         cloudEntry.modifiedAt.timeIntervalSince(agreed) > Self.tolerance {
        await download(id, entry: cloudEntry, expected: modifiedAt, fetched: &fetched,
                       summary: &summary)
      }
      return
    }
    let envelope = RecordSyncEnvelope(id: id, modifiedAt: modifiedAt, deleted: false, record: record)
    do {
      // Checked inside the coordinated write: a tombstone or newer edit that reached the cloud
      // since this pass read it is never overwritten; the next pass picks it up.
      guard let fileDate = try cloud.write(
        Self.encode(envelope), to: Self.fileName(id), unless: { Self.supersedes($0, envelope) }
      ) else { return }
      state.cloud[key] = .init(fileDate: fileDate, modifiedAt: modifiedAt, deleted: false)
      state.known[key] = modifiedAt
      state.hashes[key] = hash
      summary.uploaded += 1
    } catch {
      summary.failures += 1
    }
  }

  private func download(
    _ id: UUID,
    entry: RecordSyncState.CloudEntry,
    expected: Date?,
    fetched: inout [UUID: RecordSyncEnvelope<Local.Record>],
    summary: inout RecordSyncSummary
  ) async {
    if fetched[id] == nil {
      fetched[id] = (try? cloud.read(Self.fileName(id)))?.first.flatMap { try? Self.decode($0) }
    }
    guard let record = fetched[id]?.record else { return }
    guard await local.write(record, id: id, modifiedAt: entry.modifiedAt, expected: expected)
    else { return }
    state.known[id.uuidString] = entry.modifiedAt
    state.hashes[id.uuidString] = Self.contentHash(record)
    summary.downloaded += 1
  }

  private func saveState() {
    guard let stateURL, let data = try? JSONEncoder().encode(state) else { return }
    try? FileManager.default.createDirectory(
      at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try? data.write(to: stateURL, options: .atomic)
  }

  static func fileName(_ id: UUID) -> String {
    "\(id.uuidString).\(RecordSyncFolder.fileExtension)"
  }

  static func id(fromFileName name: String) -> UUID? {
    let suffix = ".\(RecordSyncFolder.fileExtension)"
    guard name.hasSuffix(suffix) else { return nil }
    return UUID(uuidString: String(name.dropLast(suffix.count)))
  }

  static func encode(_ envelope: RecordSyncEnvelope<Local.Record>) throws -> Data {
    try (JSONEncoder().encode(envelope) as NSData).compressed(using: .lzfse) as Data
  }

  static func decode(_ data: Data) throws -> RecordSyncEnvelope<Local.Record> {
    let json = try (data as NSData).decompressed(using: .lzfse) as Data
    return try JSONDecoder().decode(RecordSyncEnvelope<Local.Record>.self, from: json)
  }
}
