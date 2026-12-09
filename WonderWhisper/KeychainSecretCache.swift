import Foundation

/// Secrets already read from the Keychain, kept in this process's memory so a request does not
/// pay a Keychain round trip for its API key. Only values that were found are kept; a missing
/// key is looked up again each time. A write or delete drops the key at once, and an entry
/// expires after `lifetime` so a change made outside the app (Keychain Access) is picked up.
final class KeychainSecretCache: @unchecked Sendable {
  static let defaultLifetime: TimeInterval = 300

  private struct Entry {
    var value: String
    var storedAt: TimeInterval
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  /// Bumped by every invalidation, so a read that raced a write never stores its old value.
  private var generation = 0
  private let lifetime: TimeInterval
  private let now: @Sendable () -> TimeInterval

  init(
    lifetime: TimeInterval = KeychainSecretCache.defaultLifetime,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.lifetime = lifetime
    self.now = clock
  }

  /// The cached value, or the result of `load` (cached when it finds one). `load` runs without
  /// the lock held, so it may itself write or delete secrets.
  func value(forKey key: String, load: () -> String?) -> String? {
    let startedAt = now()
    let (cached, generationAtStart) = lock.withLock { () -> (String?, Int) in
      if let entry = entries[key], startedAt - entry.storedAt < lifetime {
        return (entry.value, generation)
      }
      entries[key] = nil
      return (nil, generation)
    }
    if let cached { return cached }
    guard let loaded = load() else { return nil }
    lock.withLock {
      guard generation == generationAtStart else { return }
      entries[key] = Entry(value: loaded, storedAt: now())
    }
    return loaded
  }

  func invalidate(_ key: String) {
    lock.withLock {
      entries[key] = nil
      generation += 1
    }
  }
}
