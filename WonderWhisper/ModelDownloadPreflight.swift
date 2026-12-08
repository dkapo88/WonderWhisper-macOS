import Foundation

/// Free-space check before a local model download, so a full disk fails up front with a clear
/// message instead of partway through, and a download never fills the disk to zero.
///
/// FluidAudio and the Qwen downloader already retry dropped connections, reject HTML error
/// pages, check sizes and move each finished file into place, so this is the only gap.
enum ModelDownloadPreflight {
  /// Rounded up from the largest local model download (Hugging Face, Dec 2026: Parakeet models
  /// 0.56–0.67 GB, Qwen3-ASR 0.68 GB, Cohere Nano under 1 GB).
  static let modelBytes: Int64 = 1 << 30
  /// Room for partial files and CoreML's compiled copy beside the download.
  static let headroomBytes: Int64 = 32 << 20

  /// Bytes available on the volume holding `directory`, or nil when unknown.
  typealias CapacityReader = @Sendable (URL) -> Int64?

  struct InsufficientSpace: LocalizedError, Equatable {
    let required: Int64
    let available: Int64

    var errorDescription: String? {
      let style = ByteCountFormatter.CountStyle.file
      let need = ByteCountFormatter.string(fromByteCount: required, countStyle: style)
      let free = ByteCountFormatter.string(fromByteCount: available, countStyle: style)
      return "Not enough disk space to download this model: it needs \(need) free and "
        + "\(free) is available."
    }
  }

  /// Throws `InsufficientSpace` when the volume has less than twice the download plus headroom.
  /// An unreadable capacity never blocks a download.
  static func ensureSpace(
    forDownloadOf bytes: Int64 = modelBytes,
    into directory: URL,
    capacity: CapacityReader = volumeCapacity
  ) throws {
    guard let available = capacity(directory) else { return }
    let required = bytes * 2 + headroomBytes
    if available < required { throw InsufficientSpace(required: required, available: available) }
  }

  /// Capacity "for important usage" (counts purgeable space macOS would free), else the plain
  /// figure, read at the nearest existing folder of `directory`.
  static let volumeCapacity: CapacityReader = { directory in
    var probe = directory.standardizedFileURL
    while !FileManager.default.fileExists(atPath: probe.path) {
      let parent = probe.deletingLastPathComponent()
      if parent.path == probe.path { return nil }
      probe = parent
    }
    let keys: Set<URLResourceKey> = [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
    ]
    guard let values = try? probe.resourceValues(forKeys: keys) else { return nil }
    if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
      return important
    }
    return values.volumeAvailableCapacity.map(Int64.init)
  }
}
