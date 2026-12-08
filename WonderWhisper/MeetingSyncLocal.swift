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
      let date = { (name: String) in
        try? directory.appendingPathComponent(name)
          .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      }
      // A manifest that can't be read makes the listing incomplete: skip this pass.
      guard let manifest = date("manifest.json") else { return nil }
      dates[id] = max(manifest, date("manual-notes.md") ?? manifest)
    }
    return dates
  }

  func read(_ id: UUID) async -> MeetingSession? {
    await MainActor.run { coordinator()?.syncableSession(id) }
  }

  func trash(_ id: UUID, if allowed: @escaping @Sendable () -> Bool) async -> Bool {
    guard let coordinator = await MainActor.run(body: { coordinator() }) else { return false }
    return await coordinator.trashSyncedSession(id, if: allowed)
  }
}
