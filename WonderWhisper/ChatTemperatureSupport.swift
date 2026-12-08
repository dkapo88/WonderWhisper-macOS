import Foundation

/// Chat models that answered HTTP 400 to `temperature`. Newer reasoning models (for example
/// Claude 5 through the Vercel AI Gateway) reject any non-default value, which would otherwise
/// fail every cleanup. Kept in memory only, and only after a retry without it succeeded.
enum ChatTemperatureSupport {
  /// Remembered models, oldest dropped first.
  static let capacity = 32
  private static let lock = NSLock()
  nonisolated(unsafe) private static var rejecting: [String] = []

  static func rejects(url: URL, model: String) -> Bool {
    let key = key(url: url, model: model)
    return lock.withLock { rejecting.contains(key) }
  }

  static func markRejected(url: URL, model: String) {
    let key = key(url: url, model: model)
    lock.withLock {
      rejecting.removeAll { $0 == key }
      rejecting.append(key)
      if rejecting.count > capacity { rejecting.removeFirst(rejecting.count - capacity) }
    }
  }

  private static func key(url: URL, model: String) -> String {
    "\(url.host ?? "")|\(model.lowercased())"
  }
}
