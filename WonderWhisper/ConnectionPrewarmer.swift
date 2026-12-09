import Foundation

/// Opens a cloud host's connection ahead of the request that needs it.
///
/// A dictation's cleanup (and a batch engine's upload) goes out the moment recording stops.
/// After a few idle minutes the pooled connection is gone, so that request would first pay DNS,
/// TCP and TLS. Warming sends one small request with no key and no body on the same session
/// while the user is still talking, so the real request finds the connection open. The answer
/// is ignored; a failure only means the real request connects as it always did.
final class ConnectionPrewarmer: @unchecked Sendable {
  /// A host warmed this recently still has its connection, so it is not warmed again.
  static let defaultMinimumInterval: TimeInterval = 20
  /// The app's prewarmer. Off under the test runner, where no request may leave the process.
  static let shared = ConnectionPrewarmer(isEnabled: !AppConfig.isTestRun)

  private let lock = NSLock()
  private var lastWarmedAt: [String: TimeInterval] = [:]
  private let minimumInterval: TimeInterval
  private let isEnabled: Bool
  private let now: @Sendable () -> TimeInterval

  init(
    isEnabled: Bool = true,
    minimumInterval: TimeInterval = ConnectionPrewarmer.defaultMinimumInterval,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.isEnabled = isEnabled
    self.minimumInterval = minimumInterval
    self.now = clock
  }

  /// Warms the connection to `url`'s host on `session` unless that host was warmed within the
  /// minimum interval. Returns at once: the request runs in a detached background task, which
  /// is returned so a test can wait for it (nil when nothing was sent).
  @discardableResult
  func warm(_ url: URL, session: @escaping @Sendable () -> URLSession) -> Task<Void, Never>? {
    guard isEnabled, let request = Self.request(for: url),
          shouldWarm(Self.hostKey(for: url)) else { return nil }
    return Task.detached(priority: .utility) {
      _ = try? await session().data(for: request)
    }
  }

  /// Whether `host` is due, recording the attempt when it is.
  func shouldWarm(_ host: String) -> Bool {
    let time = now()
    return lock.withLock {
      if let last = lastWarmedAt[host], time - last < minimumInterval { return false }
      lastWarmedAt[host] = time
      return true
    }
  }

  /// A `HEAD` for the endpoint itself: it reaches the same host and port, costs nothing at the
  /// provider, and carries no credentials. Only HTTPS endpoints have a handshake worth warming.
  static func request(for url: URL) -> URLRequest? {
    guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
    request.httpMethod = "HEAD"
    return request
  }

  private static func hostKey(for url: URL) -> String {
    "\(url.host?.lowercased() ?? ""):\(url.port ?? 443)"
  }
}
