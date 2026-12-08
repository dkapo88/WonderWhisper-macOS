import Foundation

/// Meetings as `RecordSyncEngine` sees them: the coordinator's sessions, dated by their files
/// on disk (`manifest.json`, `manual-notes.md`). Only finished meetings that are not being
/// recorded, processed or edited travel. Audio never does; neither do this Mac's audio file
/// list or export path.
struct MeetingSyncLocal: RecordSyncLocal {
  let coordinator: MeetingCoordinator
  let meetingsDirectory: URL

  func list() async -> [UUID: Date]? {
    guard let ids = await coordinator.syncSessionIDs else { return nil }
    var dates: [UUID: Date] = [:]
    for id in ids {
      let folder = meetingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
      let modified = ["manifest.json", "manual-notes.md"].compactMap {
        try? folder.appendingPathComponent($0)
          .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      }
      if let date = modified.max() { dates[id] = date }
    }
    return dates
  }

  func windowLimit() async -> Int? { nil }

  func read(_ id: UUID) async -> MeetingSession? {
    guard var session = await coordinator.syncableSession(id) else { return nil }
    session.audioFiles = []
    session.exportedMarkdownPath = nil
    return session
  }

  func write(_ record: MeetingSession, id: UUID, modifiedAt: Date) async -> Bool {
    guard record.id == id else { return false }
    return await coordinator.applySyncedSession(record, modifiedAt: modifiedAt)
  }

  func remove(_ id: UUID) async -> Bool {
    await coordinator.removeSyncedSession(id)
  }
}
