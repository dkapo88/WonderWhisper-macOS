import Foundation

/// Chat models that answered HTTP 400 to `temperature`. Newer reasoning models (for example
/// Claude 5 through the Vercel AI Gateway) reject any non-default value, which would otherwise
/// fail every cleanup. Kept in memory only: relearned with one extra request per launch.
enum ChatTemperatureSupport {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var rejecting: Set<String> = []

  static func rejects(url: URL, model: String) -> Bool {
    lock.withLock { rejecting.contains(key(url: url, model: model)) }
  }

  static func markRejected(url: URL, model: String) {
    _ = lock.withLock { rejecting.insert(key(url: url, model: model)) }
  }

  /// Only a 400 whose message names `temperature` counts; other 400s are real failures.
  static func isTemperatureRejection(_ error: Error) -> Bool {
    guard case .http(let status, let body)? = error as? ProviderError else { return false }
    return status == 400 && body.lowercased().contains("temperature")
  }

  private static func key(url: URL, model: String) -> String {
    "\(url.host ?? "")|\(model.lowercased())"
  }
}
