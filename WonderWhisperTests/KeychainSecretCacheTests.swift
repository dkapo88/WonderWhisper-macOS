import Foundation
import Security
import Testing
@testable import WonderWhisper

/// API keys (and missing keys) are read from the Keychain once and then served from memory, and a
/// write or delete is never hidden by that memory.
struct KeychainSecretCacheTests {
  final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
  }

  @Test func aValueThatWasFoundIsLoadedOnce() {
    let cache = KeychainSecretCache()
    var loads = 0
    let first = cache.value(forKey: "provider") {
      loads += 1
      return .found("made-up-key-one")
    }
    let second = cache.value(forKey: "provider") {
      loads += 1
      return .found("made-up-key-two")
    }
    #expect(first == "made-up-key-one")
    #expect(second == "made-up-key-one")
    #expect(loads == 1)
  }

  /// An unconfigured provider is checked often; its missing key is looked up once per lifetime.
  @Test func aMissingValueIsCachedAsMissingUntilItExpires() {
    let clock = Clock()
    let cache = KeychainSecretCache(lifetime: 300, clock: { clock.now })
    var loads = 0
    for _ in 0..<3 {
      let value = cache.value(forKey: "provider") {
        loads += 1
        return .notFound
      }
      #expect(value == nil)
    }
    #expect(loads == 1)
    clock.advance(299)
    #expect(cache.value(forKey: "provider") { .found("made-up-key") } == nil)
    // Once it expires, a key saved by another process is found.
    clock.advance(1)
    #expect(cache.value(forKey: "provider") { .found("made-up-key") } == "made-up-key")
  }

  @Test func aCachedMissIsDroppedAtOnceByAnInvalidation() {
    let cache = KeychainSecretCache()
    #expect(cache.value(forKey: "provider") { .notFound } == nil)
    cache.invalidate("provider")
    #expect(cache.value(forKey: "provider") { .found("made-up-key") } == "made-up-key")
  }

  /// A locked or denied Keychain is not "no key": the next read tries again.
  @Test func aFailedReadIsNeverCached() {
    let cache = KeychainSecretCache()
    var loads = 0
    for _ in 0..<2 {
      let value = cache.value(forKey: "provider") {
        loads += 1
        return .failed(errSecInteractionNotAllowed)
      }
      #expect(value == nil)
    }
    #expect(loads == 2)
    #expect(cache.value(forKey: "provider") { .found("made-up-key") } == "made-up-key")
  }

  /// A read that found nothing while a write landed must not cache the miss over the new key.
  @Test func aMissThatRacedAWriteStoresNothing() {
    let cache = KeychainSecretCache()
    let raced = cache.value(forKey: "provider") {
      cache.invalidate("provider")
      return .notFound
    }
    #expect(raced == nil)
    #expect(cache.value(forKey: "provider") { .found("made-up-key") } == "made-up-key")
  }

  @Test func invalidatingAKeyForcesTheNextReadToLoad() {
    let cache = KeychainSecretCache()
    _ = cache.value(forKey: "provider") { .found("old-made-up-key") }
    _ = cache.value(forKey: "other") { .found("other-made-up-key") }
    cache.invalidate("provider")
    let reloaded = cache.value(forKey: "provider") { .found("new-made-up-key") }
    #expect(reloaded == "new-made-up-key")
    // Only that key was dropped.
    let untouched = cache.value(forKey: "other") { .found("changed") }
    #expect(untouched == "other-made-up-key")
  }

  @Test func anEntryExpiresSoAnOutsideChangeIsPickedUp() {
    let clock = Clock()
    let cache = KeychainSecretCache(lifetime: 300, clock: { clock.now })
    _ = cache.value(forKey: "provider") { .found("old-made-up-key") }
    clock.advance(299)
    let stillCached = cache.value(forKey: "provider") { .found("new-made-up-key") }
    #expect(stillCached == "old-made-up-key")
    clock.advance(1)
    let expired = cache.value(forKey: "provider") { .found("new-made-up-key") }
    #expect(expired == "new-made-up-key")
  }

  /// A read that was already under way when the key was replaced must not put the old value
  /// back after the invalidation.
  @Test func aReadThatRacedAnInvalidationStoresNothing() {
    let cache = KeychainSecretCache()
    let raced = cache.value(forKey: "provider") {
      cache.invalidate("provider")
      return .found("old-made-up-key")
    }
    #expect(raced == "old-made-up-key")
    let next = cache.value(forKey: "provider") { .found("new-made-up-key") }
    #expect(next == "new-made-up-key")
  }

  /// Through `KeychainService` (in memory under the test host): a saved key is served from the
  /// cache, and saving or deleting it shows at once, from any instance.
  @Test func savingOrDeletingAKeyIsSeenByTheNextRead() throws {
    let alias = "WW_TEST_CACHE_\(UUID().uuidString)"
    let keychain = KeychainService()
    defer { keychain.deleteSecret(forKey: alias) }

    #expect(keychain.getSecret(forKey: alias) == nil)
    try keychain.setSecret("first-made-up-value", forKey: alias)
    #expect(keychain.getSecret(forKey: alias) == "first-made-up-value")
    #expect(KeychainService().getSecret(forKey: alias) == "first-made-up-value")

    try keychain.setSecret("second-made-up-value", forKey: alias)
    #expect(keychain.getSecret(forKey: alias) == "second-made-up-value")
    #expect(KeychainService().getSecret(forKey: alias) == "second-made-up-value")

    keychain.deleteSecret(forKey: alias)
    #expect(keychain.getSecret(forKey: alias) == nil)
    #expect(KeychainService().getSecret(forKey: alias) == nil)
  }

  /// A key checked while missing (cached as missing) shows as soon as it is saved, and is
  /// missing again as soon as it is deleted.
  @Test func aCachedMissIsReplacedAtOnceBySavingTheKey() throws {
    let alias = "WW_TEST_CACHE_MISS_\(UUID().uuidString)"
    let keychain = KeychainService()
    defer { keychain.deleteSecret(forKey: alias) }

    #expect(keychain.getSecret(forKey: alias) == nil)
    #expect(KeychainService().getSecret(forKey: alias) == nil)
    try keychain.setSecret("made-up-value", forKey: alias)
    #expect(KeychainService().getSecret(forKey: alias) == "made-up-value")
    keychain.deleteSecret(forKey: alias)
    #expect(KeychainService().getSecret(forKey: alias) == nil)
  }
}
