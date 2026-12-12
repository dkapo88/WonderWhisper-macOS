import Foundation

/// Secrets already read from the Keychain, kept in this process's memory so a request does not
/// pay a Keychain round trip for its API key. A key that is not in the Keychain is remembered as
/// missing too, so checks for an unconfigured provider stop going back to the Keychain; a read
/// that failed (locked Keychain, denied access) is never kept. A write or delete drops the key
/// at once, and an entry expires after `lifetime` so a change made outside the app (Keychain
/// Access, another process) is picked up.
final class KeychainSecretCache: @unchecked Sendable {
  static let defaultLifetime: TimeInterval = 300

  private struct Entry {
    /// Nil: the Keychain had no item for the key.
    var value: String?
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

  /// The cached value (or cached miss), else the result of `load`, cached when it found a value
  /// or found no item. `load` runs without the lock held, so it may itself write or delete
  /// secrets.
  func value(forKey key: String, load: () -> KeychainReadResult) -> String? {
    let startedAt = now()
    let (cached, generationAtStart) = lock.withLock { () -> (Entry?, Int) in
      if let entry = entries[key], startedAt - entry.storedAt < lifetime {
        return (entry, generation)
      }
      entries[key] = nil
      return (nil, generation)
    }
    if let cached { return cached.value }
    let value: String?
    switch load() {
    case .found(let found): value = found
    case .notFound: value = nil
    case .failed: return nil
    }
    lock.withLock {
      guard generation == generationAtStart else { return }
      entries[key] = Entry(value: value, storedAt: now())
    }
    return value
  }

  func invalidate(_ key: String) {
    lock.withLock {
      entries[key] = nil
      generation += 1
    }
  }
}
