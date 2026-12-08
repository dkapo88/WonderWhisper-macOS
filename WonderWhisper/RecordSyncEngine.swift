import Foundation

/// One of this Mac's own records as published in its iCloud folder.
struct RecordSyncEnvelope<Record: Codable & Sendable>: Codable, Sendable {
  static var currentSchema: Int { 1 }
  var schema = RecordSyncEnvelope.currentSchema
  var id: UUID
  var owner: String
  var modifiedAt: Date
  var record: Record
}

/// This Mac's own records of one kind. Sync never writes or edits them; it only moves one to
/// the Bin after a user's delete on some Mac.
protocol RecordSyncLocal: Sendable {
  associatedtype Record: Codable & Sendable
  /// Nil when the records can't be listed right now, so a failed listing never reads as empty.
  func list() async -> [UUID: Date]?
  /// The record with its modification date, both from one snapshot, so an edit landing after
  /// `list` is published under its own date, never under the older listed one. Nil when
  /// unreadable, busy (recording, processing) or changed while being read.
  func read(_ id: UUID) async -> (record: Record, modifiedAt: Date)?
  /// False when the record is busy and must wait for a later pass. `allowed` is checked again
  /// right before the move, so a switch-off or sign-out meanwhile stops it.
  func trash(_ id: UUID, if allowed: @escaping @Sendable () -> Bool) async -> Bool
}

/// One pass of one-way sync for one kind (history or meetings).
///
/// Each Mac is the only writer of its own folder (`<root>/<folder id>/<kind>/`), so no two Macs
/// can overwrite each other. Other Macs' records are a rebuildable cache (`state.imported`).
/// A user's delete anywhere is a `<folder id>/tombstones/<id>.json` tombstone, never removed, so
/// delete always wins; nothing else ever removes a local record.
actor RecordSyncEngine<Local: RecordSyncLocal> {
  typealias Record = Local.Record
  typealias Envelope = RecordSyncEnvelope<Record>

  struct Imported: Codable, Sendable {
    var folder: String
    var fileDate: Date
    var envelope: Envelope
  }

  struct State: Codable, Sendable {
    /// Own records: the local modification date last published.
    var published: [UUID: Date] = [:]
    var imported: [UUID: Imported] = [:]
    /// Every valid tombstone seen, so a folder that can't be listed later can't bring a record
    /// back. Only checked tombstone files get in.
    var tombstones: Set<UUID> = []
  }

  struct Summary: Sendable {
    var published = 0
    var unpublished = 0
    var trashed = 0
    var failures = 0
  }

  static var tombstones: String { "tombstones" }

  let kind: String
  let folderID: String
  private let owner: String
  private let local: Local
  private let cloud: any RecordSyncCloud
  private let stateURL: URL?
  private let journalURL: URL
  private let isOn: @Sendable () -> Bool
  /// Loaded on first use inside the actor, so a large cache never decodes on the main actor.
  private(set) lazy var state: State = Self.load(stateURL)
  /// Saving re-encodes the whole state (tens of MB with meetings), so only a change is saved.
  private var isDirty = false
  /// Bumped when the imported copies change; `onImported` runs only for a version not yet sent.
  private var importsVersion = 0
  private var sentImportsVersion: Int?

  init(
    kind: String, folderID: String, owner: String, local: Local, cloud: any RecordSyncCloud,
    stateURL: URL?, journalURL: URL, isOn: @escaping @Sendable () -> Bool
  ) {
    (self.kind, self.folderID, self.owner, self.local) = (kind, folderID, owner, local)
    (self.cloud, self.stateURL, self.journalURL, self.isOn) = (cloud, stateURL, journalURL, isOn)
  }

  private static func load(_ url: URL?) -> State {
    url.flatMap { try? Data(contentsOf: $0) }
      .flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
  }

  /// The cached copies, minus any delete already journaled or seen, so a delete made just
  /// before a quit can't bring a record back at the next launch.
  var importedRecords: [(record: Record, owner: String)] {
    let deleted = RecordSyncJournal.read(journalURL).union(state.tombstones)
    return state.imported.values.filter { !deleted.contains($0.envelope.id) }
      .sorted { $0.envelope.id.uuidString < $1.envelope.id.uuidString }
      .map { ($0.envelope.record, $0.envelope.owner) }
  }

  func clearImported() {
    setImported([:])
    save()
  }

  /// The next pass sends the imported copies again (after the lists were cleared).
  func resendImports() {
    sentImportsVersion = nil
  }

  private func setImported(_ imported: [UUID: Imported]) {
    let signature = { (records: [UUID: Imported]) in
      records.mapValues { "\($0.folder) \($0.fileDate.timeIntervalSinceReferenceDate)" }
    }
    guard signature(imported) != signature(state.imported) else { return }
    state.imported = imported
    isDirty = true
    importsVersion += 1
  }

  /// Rechecked after every suspension: a switch-off, sign-out or cancel mid-pass must stop the
  /// very next write.
  private func allowed() -> Bool {
    !Task.isCancelled && isOn() && cloud.isAvailable
  }

  /// `onImported` gets other Macs' records as soon as they are known, before this Mac's own
  /// records are published, so a first enable with a large library shows them in seconds.
  func sync(
    onImported: (@Sendable ([(record: Record, owner: String)]) async -> Void)? = nil
  ) async -> Summary {
    var summary = Summary()
    guard allowed() else { return summary }
    defer { save() }
    let journal = RecordSyncJournal.read(journalURL)
    let folders = try? cloud.folders()

    // 1. Deletes from every Mac. The journal counts at once, even before its tombstone lands.
    // Only a downloaded file that decodes as this record's tombstone counts; anything else is
    // ignored and left in place.
    var mine: Set<UUID>?
    for folder in Set((folders ?? []) + [folderID]).sorted() {
      guard let files = try? cloud.list(folder, Self.tombstones) else { continue }
      var ids = Set<UUID>()
      for (name, file) in files {
        guard file != .pending, let id = Self.id(fromFileName: name) else { continue }
        if state.tombstones.contains(id) || Self.isTombstone(
          try? cloud.read(folder, Self.tombstones, name), for: id
        ) { ids.insert(id) }
      }
      if !ids.isSubset(of: state.tombstones) {
        state.tombstones.formUnion(ids)
        isDirty = true
      }
      if folder == folderID { mine = ids }
    }
    let deleted = journal.union(state.tombstones)
    for id in journal.subtracting(mine ?? journal).sorted(by: Self.order) {
      guard allowed() else { return summary }
      do {
        let data = try JSONEncoder().encode(RecordSyncTombstone(id: id))
        try cloud.write(data, to: folderID, Self.tombstones, Self.fileName(id))
      } catch {
        summary.failures += 1
      }
    }

    // 2. Own records: deleted ones go to the Bin.
    var ownListing = await local.list()
    if var own = ownListing {
      for id in own.keys.filter(deleted.contains).sorted(by: Self.order) {
        guard allowed() else { return summary }
        let isOn = isOn, cloud = cloud
        if await local.trash(id, if: { isOn() && cloud.isAvailable }) {
          summary.trashed += 1
          own.removeValue(forKey: id)
        }
      }
      ownListing = own.filter { !deleted.contains($0.key) }
    }

    // 3. Other Macs' records. Not downloaded or unreadable never means gone: the cached copy
    //    stays until a readable listing no longer has it.
    var next = state.imported
    if let folders {
      next = [:]
      for folder in folders.sorted() where folder != folderID {
        let cachedHere = state.imported.filter { $0.value.folder == folder }
        guard let files = try? cloud.list(folder, kind) else {
          next.merge(cachedHere) {
            $0.envelope.modifiedAt.isOnOrAfter($1.envelope.modifiedAt) ? $0 : $1
          }
          continue
        }
        for (name, file) in files.sorted(by: { $0.key < $1.key }) {
          guard let id = Self.id(fromFileName: name) else { continue }
          var candidate = cachedHere[id]
          if case .ready(let date) = file, candidate?.fileDate != date,
             let data = try? cloud.read(folder, kind, name),
             let envelope = Self.decode(data), envelope.id == id {
            candidate = Imported(folder: folder, fileDate: date, envelope: envelope)
          }
          // Two folders with one record (a cloned Mac): the newer copy wins.
          guard let candidate else { continue }
          if let other = next[id],
             other.envelope.modifiedAt.isOnOrAfter(candidate.envelope.modifiedAt) {
            continue
          }
          next[id] = candidate
        }
      }
    }
    guard isOn(), cloud.isAvailable else { return summary }
    // A delete journaled while this pass was suspended counts too.
    let late = RecordSyncJournal.read(journalURL)
    setImported(next.filter {
      !deleted.contains($0.key) && !late.contains($0.key) && ownListing?[$0.key] == nil
    })
    save()
    if let onImported, sentImportsVersion != importsVersion {
      sentImportsVersion = importsVersion
      await onImported(importedRecords)
    }

    // 4. The own folder mirrors the rest of this Mac's records.
    if let own = ownListing {
      let publishedFiles = try? cloud.list(folderID, kind)
      for (id, date) in own.sorted(by: { Self.order($0.key, $1.key) }) {
        let present = publishedFiles.map { $0[Self.fileName(id)] != nil } ?? true
        guard state.published[id] != date || !present, !(present && ownIsNewer(id)),
              let snapshot = await local.read(id) else { continue }
        guard allowed() else { return summary }
        let envelope = Envelope(
          id: id, owner: owner, modifiedAt: snapshot.modifiedAt, record: snapshot.record
        )
        do {
          try cloud.write(Self.encode(envelope), to: folderID, kind, Self.fileName(id))
          state.published[id] = snapshot.modifiedAt
          isDirty = true
          summary.published += 1
          // A quit during a long first publish keeps what is already up.
          if summary.published.isMultiple(of: 100) { save() }
        } catch {
          summary.failures += 1
        }
      }
      for name in (publishedFiles ?? [:]).keys.sorted() {
        guard let id = Self.id(fromFileName: name), own[id] == nil, !ownIsNewer(id) else {
          continue
        }
        guard allowed() else { return summary }
        do {
          try cloud.remove(folderID, kind, name)
          state.published.removeValue(forKey: id)
          isDirty = true
          summary.unpublished += 1
        } catch {
          summary.failures += 1
        }
      }
    }

    // A delete journaled while own records were published leaves the cache too.
    let later = RecordSyncJournal.read(journalURL)
    setImported(state.imported.filter { !later.contains($0.key) })
    return summary
  }

  /// A file in this Mac's own folder from a newer build (before a downgrade): left as it is.
  private func ownIsNewer(_ id: UUID) -> Bool {
    guard let data = try? cloud.read(folderID, kind, Self.fileName(id)),
          let header = try? JSONDecoder().decode(RecordSyncSchemaHeader.self, from: data) else {
      return false
    }
    return header.schema > Envelope.currentSchema
  }

  private func save() {
    guard isDirty, let stateURL, let data = try? JSONEncoder().encode(state) else { return }
    try? FileManager.default.createDirectory(
      at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    if (try? data.write(to: stateURL, options: .atomic)) != nil { isDirty = false }
  }

  static func order(_ lhs: UUID, _ rhs: UUID) -> Bool { lhs.uuidString < rhs.uuidString }

  static func fileName(_ id: UUID) -> String { "\(id.uuidString).json" }

  static func id(fromFileName name: String) -> UUID? {
    guard name.hasSuffix(".json") else { return nil }
    return UUID(uuidString: String(name.dropLast(".json".count)))
  }

  static func encode(_ envelope: Envelope) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(envelope)
  }

  static func isTombstone(_ data: Data?, for id: UUID) -> Bool {
    guard let data, let tombstone = try? JSONDecoder().decode(RecordSyncTombstone.self, from: data)
    else { return false }
    return tombstone.kind == "tombstone" && tombstone.id == id
      && tombstone.schema <= RecordSyncTombstone.currentSchema
  }

  /// Nil for a newer schema: it is ignored, and never rewritten since only its owner writes it.
  static func decode(_ data: Data) -> Envelope? {
    guard let header = try? JSONDecoder().decode(RecordSyncSchemaHeader.self, from: data),
          header.schema <= Envelope.currentSchema else { return nil }
    return try? JSONDecoder().decode(Envelope.self, from: data)
  }
}

/// The contents of `tombstones/<id>.json`: a user deleted record `id` on that Mac.
struct RecordSyncTombstone: Codable {
  static let currentSchema = 1
  var schema = RecordSyncTombstone.currentSchema
  var kind = "tombstone"
  var id: UUID
}

private struct RecordSyncSchemaHeader: Decodable {
  let schema: Int
}

/// User deletes, one id per line, flushed to disk before the record is removed so a quit in
/// between can't lose the delete. Append-only, since tombstones are never withdrawn.
enum RecordSyncJournal {
  static func append(_ id: UUID, to url: URL) -> Bool {
    let manager = FileManager.default
    do {
      try manager.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
      )
      if !manager.fileExists(atPath: url.path) { try Data().write(to: url) }
      let handle = try FileHandle(forUpdating: url)
      defer { try? handle.close() }
      let end = try handle.seekToEnd()
      var line = Data("\(id.uuidString)\n".utf8)
      if end > 0 {
        // A line cut short by a crash must not swallow this id.
        try handle.seek(toOffset: end - 1)
        if try handle.read(upToCount: 1) != Data("\n".utf8) { line.insert(10, at: 0) }
      }
      try handle.write(contentsOf: line)
      try handle.synchronize()
      return true
    } catch {
      return false
    }
  }

  static func read(_ url: URL) -> Set<UUID> {
    // Bad bytes or lines are skipped; the valid ids around them still count.
    let text = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return Set(text.split(whereSeparator: \.isNewline).compactMap { UUID(uuidString: String($0)) })
  }
}
