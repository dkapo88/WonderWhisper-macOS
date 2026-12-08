import Foundation
import IOKit

/// A listed file: readable, or present but not on this Mac yet. Both mean it exists.
enum RecordSyncFile: Equatable, Sendable {
  case ready(Date)
  case pending
}

/// The shared iCloud area: one folder per Mac, each with `history`, `meetings` and `tombstones`.
/// Listing throws when it can't be listed, so a failure never reads as an empty folder.
protocol RecordSyncCloud: Sendable {
  var isAvailable: Bool { get }
  func folders() throws -> [String]
  func list(_ folder: String, _ area: String) throws -> [String: RecordSyncFile]
  func read(_ folder: String, _ area: String, _ name: String) throws -> Data
  func write(_ data: Data, to folder: String, _ area: String, _ name: String) throws
  func remove(_ folder: String, _ area: String, _ name: String) throws
}

/// `iCloud Drive/WonderWhisper/Records` through `NSFileCoordinator`. The iCloud Drive root is
/// never created, so a signed-out Mac writes nothing.
struct RecordSyncFolder: RecordSyncCloud {
  let iCloudRoot: URL

  var root: URL {
    iCloudRoot.appendingPathComponent(SettingsSyncFileStore.folderName, isDirectory: true)
      .appendingPathComponent("Records", isDirectory: true)
  }

  var isAvailable: Bool { SettingsSyncFileStore.isICloudDriveAvailable(root: iCloudRoot) }

  func folders() throws -> [String] {
    guard isAvailable else { throw CocoaError(.fileReadNoSuchFile) }
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: root.path)
      .filter { !$0.hasPrefix(".") }
  }

  private func url(_ folder: String, _ area: String, _ name: String? = nil) -> URL {
    let directory = root.appendingPathComponent(folder).appendingPathComponent(area)
    return name.map { directory.appendingPathComponent($0) } ?? directory
  }

  func list(_ folder: String, _ area: String) throws -> [String: RecordSyncFile] {
    guard isAvailable else { throw CocoaError(.fileReadNoSuchFile) }
    let directory = url(folder, area)
    guard FileManager.default.fileExists(atPath: directory.path) else { return [:] }
    let keys: [URLResourceKey] = [
      .ubiquitousItemDownloadingStatusKey, .contentModificationDateKey, .isRegularFileKey
    ]
    let urls = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: keys, options: []
    )
    var files: [String: RecordSyncFile] = [:]
    for file in urls {
      var name = file.lastPathComponent
      // Older systems show an evicted file as ".<name>.icloud".
      if name.hasPrefix("."), name.hasSuffix(".icloud") {
        name = String(name.dropFirst().dropLast(".icloud".count))
      }
      guard name.hasSuffix(".json"), !name.hasPrefix(".") else { continue }
      let values = try? file.resourceValues(forKeys: Set(keys))
      if values?.isRegularFile == false { continue } // a directory is never a record
      if let values, values.ubiquitousItemDownloadingStatus != .notDownloaded,
         file.lastPathComponent == name {
        files[name] = .ready(values.contentModificationDate ?? .distantPast)
      } else {
        let real = directory.appendingPathComponent(name)
        try? FileManager.default.startDownloadingUbiquitousItem(at: real)
        files[name] = .pending
      }
    }
    return files
  }

  func read(_ folder: String, _ area: String, _ name: String) throws -> Data {
    var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
    var coordination: NSError?
    NSFileCoordinator().coordinate(
      readingItemAt: url(folder, area, name), options: [], error: &coordination
    ) { file in result = Result { try Data(contentsOf: file) } }
    if let coordination { throw coordination }
    return try result.get()
  }

  func write(_ data: Data, to folder: String, _ area: String, _ name: String) throws {
    guard isAvailable else { throw CocoaError(.fileWriteNoPermission) }
    let manager = FileManager.default
    try manager.createDirectory(at: url(folder, area), withIntermediateDirectories: true)
    try coordinate(url(folder, area, name), .forReplacing) {
      try data.write(to: $0, options: .atomic)
    }
  }

  func remove(_ folder: String, _ area: String, _ name: String) throws {
    guard isAvailable else { throw CocoaError(.fileWriteNoPermission) }
    try coordinate(url(folder, area, name), .forDeleting) {
      if FileManager.default.fileExists(atPath: $0.path) {
        try FileManager.default.removeItem(at: $0)
      }
    }
  }

  private func coordinate(
    _ url: URL, _ options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void
  ) throws {
    var failure: Error?
    var coordination: NSError?
    NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordination) {
      do { try body($0) } catch { failure = error }
    }
    if let error = coordination ?? failure { throw error }
  }
}

/// A random folder id kept with the hardware UUID that made it: a Migration Assistant clone
/// copies the file onto other hardware, so it mints its own id instead of sharing a folder.
enum RecordSyncIdentity {
  private struct Stored: Codable {
    var folderID: String
    var hardwareID: String?
  }

  static func folderID(at url: URL, hardwareID: String? = platformUUID()) -> String {
    if let data = try? Data(contentsOf: url),
       let stored = try? JSONDecoder().decode(Stored.self, from: data),
       hardwareID == nil || stored.hardwareID == hardwareID {
      return stored.folderID
    }
    let fresh = Stored(folderID: UUID().uuidString, hardwareID: hardwareID)
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try? JSONEncoder().encode(fresh).write(to: url, options: .atomic)
    return fresh.folderID
  }

  static func platformUUID() -> String? {
    let service = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice")
    )
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(
      service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0
    )?.takeRetainedValue() as? String
  }
}
