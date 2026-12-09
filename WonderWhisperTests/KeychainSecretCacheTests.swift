import Foundation
import Testing
@testable import WonderWhisper

/// API keys are read from the Keychain once and then served from memory, and a write or delete
/// is never hidden by that memory.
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
      return "made-up-key-one"
    }
    let second = cache.value(forKey: "provider") {
      loads += 1
      return "made-up-key-two"
    }
    #expect(first == "made-up-key-one")
    #expect(second == "made-up-key-one")
    #expect(loads == 1)
  }

  @Test func aMissingValueIsLookedUpAgainEachTime() {
    let cache = KeychainSecretCache()
    var loads = 0
    for _ in 0..<3 {
      let value = cache.value(forKey: "provider") {
        loads += 1
        return nil
      }
      #expect(value == nil)
    }
    #expect(loads == 3)
    // Once it exists (saved by another process, say) it is found without any invalidation.
    let found = cache.value(forKey: "provider") { "made-up-key" }
    #expect(found == "made-up-key")
  }

  @Test func invalidatingAKeyForcesTheNextReadToLoad() {
    let cache = KeychainSecretCache()
    _ = cache.value(forKey: "provider") { "old-made-up-key" }
    _ = cache.value(forKey: "other") { "other-made-up-key" }
    cache.invalidate("provider")
    let reloaded = cache.value(forKey: "provider") { "new-made-up-key" }
    #expect(reloaded == "new-made-up-key")
    // Only that key was dropped.
    let untouched = cache.value(forKey: "other") { "changed" }
    #expect(untouched == "other-made-up-key")
  }

  @Test func anEntryExpiresSoAnOutsideChangeIsPickedUp() {
    let clock = Clock()
    let cache = KeychainSecretCache(lifetime: 300, clock: { clock.now })
    _ = cache.value(forKey: "provider") { "old-made-up-key" }
    clock.advance(299)
    let stillCached = cache.value(forKey: "provider") { "new-made-up-key" }
    #expect(stillCached == "old-made-up-key")
    clock.advance(1)
    let expired = cache.value(forKey: "provider") { "new-made-up-key" }
    #expect(expired == "new-made-up-key")
  }

  /// A read that was already under way when the key was replaced must not put the old value
  /// back after the invalidation.
  @Test func aReadThatRacedAnInvalidationStoresNothing() {
    let cache = KeychainSecretCache()
    let raced = cache.value(forKey: "provider") {
      cache.invalidate("provider")
      return "old-made-up-key"
    }
    #expect(raced == "old-made-up-key")
    let next = cache.value(forKey: "provider") { "new-made-up-key" }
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
}
