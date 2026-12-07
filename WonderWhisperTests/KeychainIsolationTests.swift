import Foundation
import LocalAuthentication
import Security
import Testing
@testable import WonderWhisper

/// Under the test host, `KeychainService` must never resolve to the shipping or legacy service,
/// and secrets must stay in memory, so tests can't see or change the developer's saved keys.
struct KeychainIsolationTests {
  @Test func testHostNeverResolvesToTheShippingOrLegacyService() {
    #expect(AppConfig.isTestRun)
    let shipping: Set = [AppConfig.bundleIdentifier, AppConfig.originalBundleIdentifier]
    #expect(!shipping.contains(KeychainService.service))
    #expect(!shipping.contains(KeychainService.originalService))
    #expect(KeychainService.service == KeychainService.testService)
    #expect(KeychainService.originalService == KeychainService.testService)
  }

  @Test func secretsStayInMemoryUnderTheTestHost() {
    let alias = "WW_TEST_ISOLATION_\(UUID().uuidString)"
    let keychain = KeychainService()
    #expect(keychain.readSecret(forKey: alias) == .notFound)
    #expect(throws: Never.self) { try keychain.setSecret("made-up-value", forKey: alias) }
    #expect(keychain.getSecret(forKey: alias) == "made-up-value")
    #expect(keychain.readSecret(forKey: alias) == .found("made-up-value"))

    // Nothing reached the real Keychain, not even under the test-only service name.
    let context = LAContext()
    context.interactionNotAllowed = true
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: alias,
      kSecAttrService as String: KeychainService.testService,
      kSecMatchLimit as String: kSecMatchLimitOne,
      kSecUseAuthenticationContext as String: context
    ]
    #expect(SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound)

    keychain.deleteSecret(forKey: alias)
    #expect(keychain.readSecret(forKey: alias) == .notFound)
  }
}
