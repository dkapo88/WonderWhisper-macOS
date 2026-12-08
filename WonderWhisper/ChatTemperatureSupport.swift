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

  /// A 400 whose error message says the temperature parameter is unsupported, not allowed or
  /// deprecated. Only the extracted message counts, so metadata or an echoed word never does.
  static func isTemperatureRejection(_ error: Error) -> Bool {
    guard case .http(400, let body)? = error as? ProviderError else { return false }
    let message = OpenRouterStreamParser.errorMessage(in: Data(body.utf8)).lowercased()
    return message.range(of: rejectionPattern, options: .regularExpression) != nil
  }

  private static let rejectionPattern =
    #"(unsupported|unknown|invalid) (parameter|value)[^.]{0,40}temperature"#
    + #"|temperature[^.]{0,60}(not supported|unsupported|not allowed|not permitted|deprecated|does not support|only the default)"#

  private static func key(url: URL, model: String) -> String {
    "\(url.host ?? "")|\(model.lowercased())"
  }
}
