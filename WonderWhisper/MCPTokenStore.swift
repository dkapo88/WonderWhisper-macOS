import Foundation
import Security

/// Where the MCP server's access token is kept. The app uses the Keychain; tests use memory.
protocol MCPTokenStoring: Sendable {
  func load() -> KeychainReadResult
  func save(_ token: String) throws
  /// Removes the token. Returns false when it is still stored afterwards.
  @discardableResult func delete() -> Bool
}

/// The token in the app's existing Keychain service (a QA build's own service in QA builds).
struct MCPKeychainTokenStore: MCPTokenStoring {
  static let alias = "MCP_SERVER_TOKEN"

  func load() -> KeychainReadResult {
    KeychainService().readSecret(forKey: Self.alias)
  }

  func save(_ token: String) throws {
    try KeychainService().setSecret(token, forKey: Self.alias)
  }

  @discardableResult func delete() -> Bool {
    KeychainService().deleteSecret(forKey: Self.alias)
    return Self.removalConfirmed(by: load())
  }

  /// Fails closed: only a read that finds no item proves the token is gone. An unreadable
  /// Keychain might still hold it.
  static func removalConfirmed(by result: KeychainReadResult) -> Bool {
    if case .notFound = result { return true }
    return false
  }
}

final class MCPInMemoryTokenStore: MCPTokenStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var token: String?
  var failSaves = false
  var failDeletes = false

  init(token: String? = nil) {
    self.token = token
  }

  func load() -> KeychainReadResult {
    lock.withLock { token.map(KeychainReadResult.found) ?? .notFound }
  }

  func save(_ token: String) throws {
    try lock.withLock {
      if failSaves { throw KeychainServiceError.securityStatus(errSecNotAvailable) }
      self.token = token
    }
  }

  @discardableResult func delete() -> Bool {
    lock.withLock {
      if failDeletes { return token == nil }
      token = nil
      return true
    }
  }
}

enum MCPToken {
  static let prefix = "wwmcp_"
  static let randomByteCount = 32

  enum GenerationError: Error {
    case randomSourceFailed(OSStatus)
  }

  /// `wwmcp_` plus 32 bytes from the system's secure random source, base64url without padding.
  static func generate() throws -> String {
    var bytes = [UInt8](repeating: 0, count: randomByteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else { throw GenerationError.randomSourceFailed(status) }
    let encoded = Data(bytes).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    return prefix + encoded
  }

  /// Whether a token is one `generate()` makes: the prefix and 32 random bytes (43 base64url
  /// characters). Public access needs one.
  static func isStrong(_ token: String) -> Bool {
    guard token.hasPrefix(prefix) else { return false }
    let body = token.dropFirst(prefix.count)
    let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    return body.count == 43 && body.allSatisfy(alphabet.contains)
  }

  /// A token with all but its prefix hidden, for display. It never depends on the token itself.
  static let masked = prefix + String(repeating: "•", count: 16)
}
