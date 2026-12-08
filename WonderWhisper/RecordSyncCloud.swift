import Foundation

/// The cloud side of history and meeting sync: a flat folder of record files. Production uses
/// `RecordSyncFolder` in iCloud Drive; tests use an in-memory fake. Methods block on IO and run
/// off the main thread.
protocol RecordSyncCloud: Sendable {
  /// False when iCloud Drive is off or signed out; the sync pass then does nothing.
  var isAvailable: Bool { get }
  /// Every record file, with its modification date. A file iCloud has not downloaded yet is
  /// requested and listed with `.distantPast`: it exists, but can't be read this pass.
  /// A file with unresolved conflict versions is listed with `.distantFuture`: read it every pass.
  func list() throws -> [String: Date]
  /// The current file first, then any unresolved iCloud conflict versions of it.
  func read(_ name: String) throws -> [Data]
  /// Drops the conflict versions with these contents, once the merged winner is the current
  /// file. Versions that arrived after they were read stay for the next pass.
  func resolveConflicts(_ name: String, read: [Data])
  /// Writes unless `superseded` says the current file must be kept, checked inside the same
  /// coordinated write. Returns the written file's modification date (so the next pass doesn't
  /// read it back), or nil when the write was skipped.
  func write(_ data: Data, to name: String, unless superseded: ((Data) -> Bool)?) throws -> Date?
}

/// A folder in iCloud Drive (`iCloud Drive/WonderWhisper/History`, `.../Meetings`), read and
/// written with `NSFileCoordinator` like the settings file. No iCloud entitlement is needed
/// because the app is unsandboxed.
struct RecordSyncFolder: RecordSyncCloud {
  static let fileExtension = "lzfse"

  let directory: URL
  /// `~/Library/Mobile Documents/com~apple~CloudDocs`, or a stand-in in tests and QA.
  let iCloudRoot: URL

  var isAvailable: Bool { SettingsSyncFileStore.isICloudDriveAvailable(root: iCloudRoot) }

  func list() throws -> [String: Date] {
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let urls = try fileManager.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: []
    )
    var files: [String: Date] = [:]
    for url in urls {
      let name = url.lastPathComponent
      // An evicted file shows up as ".<name>.icloud"; ask for it and pick it up next pass.
      if name.hasPrefix("."), name.hasSuffix(".icloud") {
        let real = String(name.dropFirst().dropLast(".icloud".count))
        try? fileManager.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
        if real.hasSuffix(".\(Self.fileExtension)") { files[real] = .distantPast }
        continue
      }
      guard url.pathExtension == Self.fileExtension else { continue }
      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      // A conflict version can arrive without the current file changing: keep reading it.
      let conflicted = NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty == false
      files[name] = conflicted ? .distantFuture : values?.contentModificationDate ?? .distantPast
    }
    return files
  }

  func read(_ name: String) throws -> [Data] {
    let url = directory.appendingPathComponent(name)
    var data: Data?
    var failure: Error?
    var coordination: NSError?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { url in
      do { data = try Data(contentsOf: url) } catch { failure = error }
    }
    if let error = coordination ?? failure { throw error }
    // Two Macs writing one record at once leave conflict versions; the engine merges them.
    let conflicts = (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [])
      .compactMap { try? Data(contentsOf: $0.url) }
    return [data ?? Data()] + conflicts
  }

  func resolveConflicts(_ name: String, read: [Data]) {
    let url = directory.appendingPathComponent(name)
    var pending = read
    var unresolved = 0
    for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
      if let data = try? Data(contentsOf: version.url), let index = pending.firstIndex(of: data) {
        pending.remove(at: index)
        version.isResolved = true
      } else {
        unresolved += 1
      }
    }
    if unresolved == 0 { try? NSFileVersion.removeOtherVersionsOfItem(at: url) }
  }

  func write(
    _ data: Data, to name: String, unless superseded: ((Data) -> Bool)?
  ) throws -> Date? {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var written: Date? = .distantPast
    try coordinateWrite(name, options: .forMerging) { url in
      if let superseded, let current = try? Data(contentsOf: url), superseded(current) {
        written = nil
        return
      }
      try data.write(to: url, options: .atomic)
      written = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
        .contentModificationDate ?? .distantPast
    }
    return written
  }

  private func coordinateWrite(
    _ name: String, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void
  ) throws {
    var failure: Error?
    var coordination: NSError?
    NSFileCoordinator().coordinate(
      writingItemAt: directory.appendingPathComponent(name), options: options, error: &coordination
    ) { url in
      do { try body(url) } catch { failure = error }
    }
    if let error = coordination ?? failure { throw error }
  }
}
