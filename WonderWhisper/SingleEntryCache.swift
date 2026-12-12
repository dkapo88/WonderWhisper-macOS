import Foundation
import os

/// Remembers the value derived from the most recent key, for settings text (vocabulary,
/// replacement rules) that is parsed on every dictation but changes rarely. Thread-safe.
final class SingleEntryCache<Key: Equatable & Sendable, Value: Sendable>: Sendable {
  private let entry = OSAllocatedUnfairLock<(key: Key, value: Value)?>(initialState: nil)

  /// The cached value for `key`, or `make(key)` (stored for next time) when the key changed.
  /// `make` runs outside the lock, so two threads may both build a value for a new key.
  func value(for key: Key, make: (Key) -> Value) -> Value {
    if let cached = entry.withLock({ $0 }), cached.key == key { return cached.value }
    let value = make(key)
    entry.withLock { $0 = (key, value) }
    return value
  }
}
