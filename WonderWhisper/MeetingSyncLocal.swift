import Foundation

/// This Mac's own meetings, through `MeetingCoordinator` so a meeting that is recording,
/// processing or being edited is never read or moved. Audio never travels.
struct MeetingSyncLocal: RecordSyncLocal {
  let meetingsDirectory: URL
  let coordinator: @Sendable @MainActor () -> MeetingCoordinator?

  func list() async -> [UUID: Date]? {
    guard let ids = await MainActor.run(body: { coordinator()?.syncSessionIDs }) else { return nil }
    var dates: [UUID: Date] = [:]
    for id in ids {
      let directory = meetingsDirectory.appendingPathComponent(id.uuidString)
      dates[id] = ["manifest.json", "manual-notes.md"].compactMap {
        try? directory.appendingPathComponent($0)
          .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      }.max() ?? .distantPast
    }
    return dates
  }

  func read(_ id: UUID) async -> MeetingSession? {
    await MainActor.run { coordinator()?.syncableSession(id) }
  }

  func trash(_ id: UUID) async -> Bool {
    guard let coordinator = await MainActor.run(body: { coordinator() }) else { return false }
    return await coordinator.trashSyncedSession(id)
  }
}
