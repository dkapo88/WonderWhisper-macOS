import Foundation
import LocalAuthentication
import Security

enum KeychainServiceError: LocalizedError {
    case emptySecret
    case invalidGroqKey
    case securityStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptySecret:
            return "The API key field is empty."
        case .invalidGroqKey:
            return "Groq API keys should start with gsk_ and must not include spaces or extra text."
        case .securityStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return message
            }
            return "Keychain returned status \(status)."
        }
    }
}

/// The outcome of a Keychain read that must tell "no item" apart from "item unreadable".
enum KeychainReadResult: Equatable {
    case found(String)
    case notFound
    case failed(OSStatus)
}

final class KeychainService {
    /// The service name used under the test runner. Never the shipping or legacy one.
    static let testService = "com.danekapoor.hermeswhisper.tests"

    // A QA build reads and writes only its own items, never the user's. Tests use their own
    // name and, below, never touch the Keychain at all.
    static let service = AppConfig.isTestRun
        ? testService : AppConfig.qaBundleIdentifier ?? AppConfig.bundleIdentifier
    static let originalService = AppConfig.isTestRun
        ? testService : AppConfig.qaBundleIdentifier ?? AppConfig.originalBundleIdentifier

    /// Under the test runner, secrets live in this process's memory only, so tests can neither
    /// see the developer's saved keys nor leave items behind. Nil in the app and QA builds.
    private static let testSecrets: TestSecretStore? = AppConfig.isTestRun ? TestSecretStore() : nil

    /// Values `getSecret` has already read, so a dictation's requests do not each go back to
    /// the Keychain for their API key. Every write and delete below drops the key.
    private static let cache = KeychainSecretCache()

    /// QA builds only (compiled out of Release): a key handed to this launch through the
    /// `WW_QA_KEY_<alias>` environment variable, so hands-on QA never reads, writes or
    /// prompts for Keychain items.
    private static func qaLaunchSecret(forKey key: String) -> String? {
        #if DEBUG
        guard AppConfig.isQABuild,
              let value = ProcessInfo.processInfo.environment["WW_QA_KEY_\(key)"] else {
            return nil
        }
        let normalized = normalizedSecret(value)
        return normalized.isEmpty ? nil : normalized
        #else
        return nil
        #endif
    }

    static func normalizedSecret(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isPlausibleGroqAPIKey(_ value: String) -> Bool {
        let normalized = normalizedSecret(value)
        return normalized.hasPrefix("gsk_")
            && normalized.count >= 20
            && normalized.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    func setSecret(_ value: String, forKey key: String) throws {
        let normalized = Self.normalizedSecret(value)
        guard !normalized.isEmpty else { throw KeychainServiceError.emptySecret }
        // Dropped before and after the write, so no reader can keep the old value.
        Self.cache.invalidate(key)
        defer { Self.cache.invalidate(key) }
        if let store = Self.testSecrets {
            store.set(normalized, forKey: key)
            return
        }
        let data = Data(normalized.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: Self.service
        ]
        SecItemDelete(query as CFDictionary)
        var add: [String: Any] = query
        add[kSecValueData as String] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainServiceError.securityStatus(status) }
    }

    /// Removes the item from both the current and the original Keychain service.
    func deleteSecret(forKey key: String) {
        Self.cache.invalidate(key)
        defer { Self.cache.invalidate(key) }
        if let store = Self.testSecrets {
            store.set(nil, forKey: key)
            return
        }
        for service in [Self.service, Self.originalService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: key,
                kSecAttrService as String: service
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    func getSecret(forKey key: String) -> String? {
        if let value = Self.qaLaunchSecret(forKey: key) { return value }
        return Self.cache.value(forKey: key) { loadSecret(forKey: key) }
    }

    private func loadSecret(forKey key: String) -> String? {
        if let store = Self.testSecrets { return store.value(forKey: key) }
        if let value = getSecret(forKey: key, service: Self.service) {
            return value
        }

        if let value = getSecret(forKey: key, service: Self.originalService) {
            try? setSecret(value, forKey: key)
            return value
        }

        return nil
    }

    /// Like `getSecret(forKey:)`, but reports a read failure (locked Keychain, denied access)
    /// separately from a missing item, so callers never mistake one for the other.
    func readSecret(forKey key: String) -> KeychainReadResult {
        if let value = Self.qaLaunchSecret(forKey: key) { return .found(value) }
        if let store = Self.testSecrets {
            return store.value(forKey: key).map(KeychainReadResult.found) ?? .notFound
        }
        let current = readSecret(forKey: key, service: Self.service)
        guard current == .notFound else { return current }
        let original = readSecret(forKey: key, service: Self.originalService)
        if case let .found(value) = original {
            try? setSecret(value, forKey: key)
        }
        return original
    }

    private func readSecret(forKey key: String, service: String) -> KeychainReadResult {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .notFound }
        guard status == errSecSuccess else { return .failed(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return .failed(errSecDecode)
        }
        return .found(Self.normalizedSecret(value))
    }

    private func getSecret(forKey key: String, service: String) -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8).map(Self.normalizedSecret)
    }
}

/// The test runner's stand-in for the Keychain: one process, memory only.
private final class TestSecretStore: @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]

    func value(forKey key: String) -> String? {
        lock.withLock { secrets[key] }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock { secrets[key] = value }
    }
}
