import Foundation

/// This Mac's own history entries (`History/entries/*.json`). Audio and screenshots never travel.
struct HistorySyncLocal: RecordSyncLocal {
  let historyDirectory: URL

  private var entriesDirectory: URL { historyDirectory.appendingPathComponent("entries") }

  private func entryURL(_ id: UUID) -> URL {
    entriesDirectory.appendingPathComponent("\(id.uuidString).json")
  }

  func list() async -> [UUID: Date]? {
    guard let urls = try? FileManager.default.contentsOfDirectory(
      at: entriesDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else {
      return FileManager.default.fileExists(atPath: entriesDirectory.path) ? nil : [:]
    }
    var dates: [UUID: Date] = [:]
    for url in urls where url.pathExtension == "json" {
      guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
        continue
      }
      // An entry whose date can't be read makes the listing incomplete, not shorter.
      guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate else { return nil }
      dates[id] = date
    }
    return dates
  }

  func read(_ id: UUID) async -> HistoryEntry? {
    guard var entry = load(id) else { return nil }
    entry.audioFilename = nil
    entry.screenImageFilename = nil
    entry.screenImageMimeType = nil
    entry.screenImageWidth = nil
    entry.screenImageHeight = nil
    return entry
  }

  func trash(_ id: UUID, if allowed: @escaping @Sendable () -> Bool) async -> Bool {
    allowed() && Self.moveToBin(id, in: historyDirectory)
  }

  /// The entry, then its audio and screenshot, go to the Bin (also a user's delete while sync
  /// is on). False when the entry is still there.
  static func moveToBin(_ id: UUID, in historyDirectory: URL) -> Bool {
    let local = HistorySyncLocal(historyDirectory: historyDirectory)
    let entry = local.load(id)
    guard (try? FileManager.default.trashItem(at: local.entryURL(id), resultingItemURL: nil)) != nil
    else { return !FileManager.default.fileExists(atPath: local.entryURL(id).path) }
    let media = [("audio", entry?.audioFilename), ("images", entry?.screenImageFilename)]
    for (folder, name) in media {
      guard let name else { continue }
      let url = historyDirectory.appendingPathComponent(folder).appendingPathComponent(name)
      try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
    return true
  }

  private func load(_ id: UUID) -> HistoryEntry? {
    (try? Data(contentsOf: entryURL(id))).flatMap {
      try? JSONDecoder().decode(HistoryEntry.self, from: $0)
    }
  }
}
