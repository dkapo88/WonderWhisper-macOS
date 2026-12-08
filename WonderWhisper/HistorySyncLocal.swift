import Foundation

/// History entries as `RecordSyncEngine` sees them: the JSON files in `History/entries`, dated
/// by file modification date (the order `HistoryStore` lists and trims them by). Audio and
/// screenshots never travel; a downloaded entry keeps this Mac's own audio and image, if any.
struct HistorySyncLocal: RecordSyncLocal {
  let historyDirectory: URL
  let defaults: UserDefaults

  private var entriesDirectory: URL { historyDirectory.appendingPathComponent("entries") }

  private func entryURL(_ id: UUID) -> URL {
    entriesDirectory.appendingPathComponent("\(id.uuidString).json")
  }

  func list() async -> [UUID: Date]? {
    guard let urls = try? FileManager.default.contentsOfDirectory(
      at: entriesDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else { return [:] }
    var dates: [UUID: Date] = [:]
    for url in urls where url.pathExtension == "json" {
      guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
              .contentModificationDate else { continue }
      dates[id] = date
    }
    return dates
  }

  func windowLimit() async -> Int? {
    max(1, defaults.object(forKey: HistoryStore.maxEntriesKey) as? Int ?? 50)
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

  func write(_ record: HistoryEntry, id: UUID, modifiedAt: Date) async -> Bool {
    var entry = record
    if let existing = load(id) {
      entry.audioFilename = existing.audioFilename
      entry.screenImageFilename = existing.screenImageFilename
      entry.screenImageMimeType = existing.screenImageMimeType
      entry.screenImageWidth = existing.screenImageWidth
      entry.screenImageHeight = existing.screenImageHeight
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    let url = entryURL(id)
    do {
      try FileManager.default.createDirectory(at: entriesDirectory, withIntermediateDirectories: true)
      try encoder.encode(entry).write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
      return true
    } catch {
      return false
    }
  }

  func remove(_ id: UUID) async -> Bool {
    let fileManager = FileManager.default
    if let entry = load(id) {
      for (folder, name) in [("audio", entry.audioFilename), ("images", entry.screenImageFilename)] {
        guard let name else { continue }
        try? fileManager.removeItem(
          at: historyDirectory.appendingPathComponent(folder).appendingPathComponent(name)
        )
      }
    }
    try? fileManager.removeItem(at: entryURL(id))
    return !fileManager.fileExists(atPath: entryURL(id).path)
  }

  private func load(_ id: UUID) -> HistoryEntry? {
    (try? Data(contentsOf: entryURL(id))).flatMap {
      try? JSONDecoder().decode(HistoryEntry.self, from: $0)
    }
  }
}
