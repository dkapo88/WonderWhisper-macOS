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
      // A manifest that can't be read makes the listing incomplete: skip this pass.
      guard let date = modificationDate(id) else { return nil }
      dates[id] = date
    }
    return dates
  }

  /// The meeting and its date are taken in one main-actor turn, so no edit through the
  /// coordinator lands between them. A record always carries the whole transcript: when only
  /// the meeting's summary is in memory, `transcript.json` is read first (and not kept), and
  /// a transcript loaded meanwhile wins over it.
  func read(_ id: UUID) async -> (record: MeetingSession, modifiedAt: Date)? {
    guard let coordinator = await MainActor.run(body: { coordinator() }) else { return nil }
    let storedTranscript = await coordinator.storedTranscriptForSync(id)
    return await MainActor.run { () -> (record: MeetingSession, modifiedAt: Date)? in
      guard let session = coordinator.syncableSession(id, storedTranscript: storedTranscript),
            let date = modificationDate(id) else { return nil }
      return (session, date)
    }
  }

  /// The newer of the manifest's and the manual notes' dates; nil without a readable manifest.
  private func modificationDate(_ id: UUID) -> Date? {
    let directory = meetingsDirectory.appendingPathComponent(id.uuidString)
    let date = { (name: String) in
      try? directory.appendingPathComponent(name)
        .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    guard let manifest = date(MeetingSessionStore.manifestFilename) else { return nil }
    return max(manifest, date("manual-notes.md") ?? manifest)
  }

  func trash(_ id: UUID, if allowed: @escaping @Sendable () -> Bool) async -> Bool {
    guard let coordinator = await MainActor.run(body: { coordinator() }) else { return false }
    return await coordinator.trashSyncedSession(id, if: allowed)
  }
}
