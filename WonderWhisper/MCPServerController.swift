import AppKit
import Foundation

/// Owns the MCP server for Settings: the on/off switch, port, Tailscale hostname, the access
/// token and the server's status. Settings live in `AppConfig.defaults`; the token lives only in
/// the Keychain (and in memory while the app runs), never in preferences, logs or files.
@MainActor
final class MCPServerController: ObservableObject {
  /// Under the test runner the token lives in memory, never in the Keychain.
  static let shared = AppConfig.isTestRun
    ? MCPServerController(tokenStore: MCPInMemoryTokenStore())
    : MCPServerController()

  enum DefaultsKey {
    static let enabled = "mcp.server.enabled"
    static let port = "mcp.server.port"
    static let tailscaleHostname = "mcp.server.tailscaleHostname"
    /// Set when a regenerated token could not be saved and the old one could not be confirmed
    /// removed from the Keychain. While set, a stored token is never used. Not a secret.
    static let retiredTokenPending = "mcp.server.retiredTokenPending"
  }

  /// Not a common development port, and none of the ports other local tools here use.
  static let defaultPort = 7373
  static let portRange = 1024...65535

  enum Status: Equatable {
    case stopped
    case starting
    case running(port: Int)
    case portInUse(port: Int)
    case failed(String)
  }

  @Published private(set) var isEnabled: Bool
  @Published private(set) var port: Int
  @Published private(set) var tailscaleHostname: String
  @Published private(set) var status: Status = .stopped
  @Published private(set) var token: String?
  @Published private(set) var tokenError: String?

  private let defaults: UserDefaults
  private let tokenStore: any MCPTokenStoring
  private let meetingsDirectory: () -> URL
  private let limits: MCPServerLimits
  private let authenticator = MCPBearerTokenAuthenticator()
  private let limiter = MCPFailedAuthLimiter()
  private var gate: MCPRequestGate?
  private var server: MCPHTTPServer?
  private var generation = 0

  init(
    defaults: UserDefaults = AppConfig.defaults,
    tokenStore: any MCPTokenStoring = MCPKeychainTokenStore(),
    meetingsDirectory: @escaping () -> URL = { MCPMeetingReader.appMeetingsDirectory },
    limits: MCPServerLimits = .standard
  ) {
    self.defaults = defaults
    self.tokenStore = tokenStore
    self.meetingsDirectory = meetingsDirectory
    self.limits = limits
    let settings = Self.loadSettings(from: defaults)
    isEnabled = settings.enabled
    port = settings.port
    tailscaleHostname = settings.tailscaleHostname
  }

  /// Settings as stored, with defaults for anything missing or of the wrong type (older
  /// installs have none of these keys).
  static func loadSettings(
    from defaults: UserDefaults
  ) -> (enabled: Bool, port: Int, tailscaleHostname: String) {
    let enabled = defaults.object(forKey: DefaultsKey.enabled) as? Bool ?? false
    let storedPort = defaults.object(forKey: DefaultsKey.port) as? Int
    let port = storedPort.flatMap { portRange.contains($0) ? $0 : nil } ?? defaultPort
    let host = defaults.object(forKey: DefaultsKey.tailscaleHostname) as? String ?? ""
    return (enabled, port, host)
  }

  // MARK: - Derived values

  var localURL: String { "http://127.0.0.1:\(port)\(MCPProtocolHandler.endpointPath)" }

  var normalizedTailscaleHostname: String? {
    MCPHostPolicy.normalizedHostname(tailscaleHostname)
  }

  var remoteURL: String? {
    normalizedTailscaleHostname.map { "https://\($0)\(MCPProtocolHandler.endpointPath)" }
  }

  var tailscaleHostnameIsInvalid: Bool {
    !tailscaleHostname.trimmingCharacters(in: .whitespaces).isEmpty
      && normalizedTailscaleHostname == nil
  }

  // MARK: - Actions

  /// Called once at launch: starts the server if the user turned it on earlier.
  func startIfEnabled() {
    guard isEnabled, server == nil else { return }
    startServer()
  }

  func setEnabled(_ enabled: Bool) {
    guard enabled != isEnabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: DefaultsKey.enabled)
    if enabled {
      startServer()
    } else {
      stopServer()
    }
  }

  /// Applies a new port. Returns false (and changes nothing) when it is out of range.
  @discardableResult
  func setPort(_ newPort: Int) -> Bool {
    guard Self.portRange.contains(newPort) else { return false }
    guard newPort != port else { return true }
    port = newPort
    defaults.set(newPort, forKey: DefaultsKey.port)
    if isEnabled {
      stopServer()
      startServer()
    }
    return true
  }

  func setTailscaleHostname(_ value: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != tailscaleHostname else { return }
    tailscaleHostname = trimmed
    defaults.set(trimmed, forKey: DefaultsKey.tailscaleHostname)
    gate?.hostPolicy = hostPolicy
  }

  /// Loads the token for display, creating one if none exists yet.
  func loadToken() {
    guard token == nil else { return }
    if defaults.bool(forKey: DefaultsKey.retiredTokenPending) {
      // The stored token may be one the user retired: replace it rather than trust it.
      regenerateToken()
      return
    }
    switch tokenStore.load() {
    case let .found(stored) where stored.hasPrefix(MCPToken.prefix):
      token = stored
      tokenError = nil
    case .found, .notFound:
      regenerateToken()
    case let .failed(status):
      tokenError = "Couldn't read the token from the Keychain (status \(status))."
    }
    authenticator.setToken(token)
  }

  /// Makes a new token. The old one stops working at once, even if saving the new one fails.
  func regenerateToken() {
    authenticator.setToken(nil)
    token = nil
    let newToken: String
    do {
      newToken = try MCPToken.generate()
    } catch {
      tokenError = "Couldn't generate a token. Try again."
      return
    }
    do {
      try tokenStore.save(newToken)
      defaults.removeObject(forKey: DefaultsKey.retiredTokenPending)
      token = newToken
      tokenError = nil
      authenticator.setToken(newToken)
    } catch {
      // Never leave the old token usable: remove it and accept no token until a save works.
      if tokenStore.delete() {
        defaults.removeObject(forKey: DefaultsKey.retiredTokenPending)
        tokenError = "Couldn't save the new token in the Keychain. The old token no longer "
          + "works. Try Regenerate again."
      } else {
        // Fail closed: until a new token is saved, no stored token is used, also after a
        // restart.
        defaults.set(true, forKey: DefaultsKey.retiredTokenPending)
        tokenError = "Couldn't save the new token or confirm the old one was removed from "
          + "the Keychain. No token works, also after a restart, until Regenerate succeeds."
      }
    }
  }

  func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  /// Starts again after a failure such as a port in use.
  func restart() {
    guard isEnabled else { return }
    stopServer()
    startServer()
  }

  /// Stops the server, for app termination and tests.
  func shutdown() {
    stopServer()
  }

  // MARK: - Server

  private var hostPolicy: MCPHostPolicy {
    MCPHostPolicy(port: port, tailscaleHostname: tailscaleHostname)
  }

  private func startServer() {
    loadToken()
    let gate = MCPRequestGate(policy: hostPolicy, authenticator: authenticator,
                              limiter: limiter)
    let reader = MCPMeetingReader(rootDirectory: meetingsDirectory())
    let handler = MCPProtocolHandler(tools: MCPMeetingTools(reader: reader))
    generation += 1
    let generation = self.generation
    let server = MCPHTTPServer(port: port, limits: limits, gate: gate, handler: handler) {
      [weak self] state in
      Task { @MainActor [weak self] in
        guard let self, self.generation == generation else { return }
        self.apply(state)
      }
    }
    self.gate = gate
    self.server = server
    status = .starting
    server.start()
  }

  private func stopServer() {
    generation += 1
    server?.stop()
    server = nil
    gate = nil
    status = .stopped
  }

  private func apply(_ state: MCPHTTPServer.State) {
    switch state {
    case .stopped:
      status = .stopped
    case .starting:
      status = .starting
    case let .running(port):
      status = .running(port: Int(port))
    case let .failed(.portInUse(port)):
      status = .portInUse(port: Int(port))
      server = nil
      gate = nil
    case let .failed(.invalidPort(port)):
      status = .failed("Port \(port) is not valid.")
      server = nil
      gate = nil
    case let .failed(.other(message)):
      status = .failed(message)
      server = nil
      gate = nil
    }
  }
}
