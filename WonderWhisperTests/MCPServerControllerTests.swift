import Darwin
import Foundation
import Testing
@testable import WonderWhisper

/// Settings behaviour of the MCP server: off by default, nothing listens when off, the token
/// stays out of preferences, and older preferences decode with defaults.
@MainActor
struct MCPServerControllerTests {
  private func makeDefaults() throws -> (UserDefaults, String) {
    let suite = "WonderWhisperTests.MCP.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, suite)
  }

  private func waitForStatus(
    _ controller: MCPServerController, _ matches: (MCPServerController.Status) -> Bool
  ) async throws {
    for _ in 0..<300 {
      if matches(controller.status) { return }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    Issue.record("status stayed \(controller.status)")
  }

  @Test func settingsDecodeWithDefaultsFromOldOrOddPreferences() throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let empty = MCPServerController.loadSettings(from: defaults)
    #expect(empty.enabled == false)
    #expect(empty.port == MCPServerController.defaultPort)
    #expect(empty.tailscaleHostname == "")
    #expect(![3210, 3211, 8096].contains(MCPServerController.defaultPort))

    defaults.set("yes", forKey: MCPServerController.DefaultsKey.enabled)
    defaults.set("not a port", forKey: MCPServerController.DefaultsKey.port)
    defaults.set(42, forKey: MCPServerController.DefaultsKey.tailscaleHostname)
    let odd = MCPServerController.loadSettings(from: defaults)
    #expect(odd.enabled == false)
    #expect(odd.port == MCPServerController.defaultPort)
    #expect(odd.tailscaleHostname == "")

    defaults.set(80, forKey: MCPServerController.DefaultsKey.port)
    #expect(MCPServerController.loadSettings(from: defaults).port
      == MCPServerController.defaultPort)
  }

  @Test func offByDefaultAndNothingListensWhenOff() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let port = MCPRawHTTP.freePort()
    defaults.set(port, forKey: MCPServerController.DefaultsKey.port)
    let store = try MCPTestMeetingStore()
    let controller = MCPServerController(defaults: defaults, tokenStore: MCPInMemoryTokenStore(),
                                         meetingsDirectory: { store.meetingsDirectory },
                                         funnel: .disabled)
    defer { controller.shutdown() }
    controller.startIfEnabled()
    #expect(controller.isEnabled == false)
    #expect(controller.status == .stopped)
    #expect(!MCPRawHTTP.canConnect(port: port))

    controller.setEnabled(true)
    try await waitForStatus(controller) { $0 == .running(port: port) }
    #expect(MCPRawHTTP.canConnect(port: port))
    #expect(defaults.bool(forKey: MCPServerController.DefaultsKey.enabled))

    controller.setEnabled(false)
    #expect(controller.status == .stopped)
    for _ in 0..<100 where MCPRawHTTP.canConnect(port: port) {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(!MCPRawHTTP.canConnect(port: port))
  }

  @Test func tokenLivesInTheStoreOnlyAndRegenerateInvalidatesTheOldOne() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let port = MCPRawHTTP.freePort()
    defaults.set(port, forKey: MCPServerController.DefaultsKey.port)
    let tokens = MCPInMemoryTokenStore()
    let controller = MCPServerController(defaults: defaults, tokenStore: tokens,
                                         meetingsDirectory: { FileManager.default
                                           .temporaryDirectory }, funnel: .disabled)
    defer { controller.shutdown() }
    controller.setEnabled(true)
    try await waitForStatus(controller) { $0 == .running(port: port) }
    let first = try #require(controller.token)
    #expect(tokens.load() == .found(first))

    func status(_ token: String) async -> Int? {
      let raw = MCPRawHTTP.request(
        port: port,
        headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(token)")],
        body: MCPTestServer.initialize)
      return await MCPRawHTTP.exchange(port: port, raw: raw)?.status
    }
    #expect(await status(first) == 200)

    controller.regenerateToken()
    let second = try #require(controller.token)
    #expect(second != first)
    #expect(tokens.load() == .found(second))
    #expect(await status(first) == 401)
    #expect(await status(second) == 200)

    // The token never reaches preferences.
    let stored = defaults.dictionaryRepresentation().values.map { "\($0)" }.joined()
    #expect(!stored.contains(first))
    #expect(!stored.contains(second))
    #expect(!stored.contains(MCPToken.prefix))
  }

  @Test func aFailedTokenSaveStillRetiresTheOldToken() throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let tokens = MCPInMemoryTokenStore(token: "wwmcp_old-made-up-token")
    let controller = MCPServerController(defaults: defaults, tokenStore: tokens,
                                         meetingsDirectory: { FileManager.default
                                           .temporaryDirectory }, funnel: .disabled)
    controller.loadToken()
    #expect(controller.token == "wwmcp_old-made-up-token")
    tokens.failSaves = true
    controller.regenerateToken()
    #expect(controller.token == nil)
    #expect(controller.tokenError != nil)
    #expect(tokens.load() == .notFound)

    // If the Keychain also refuses to delete the old token, say so: it would come back at the
    // next launch.
    let stuck = MCPInMemoryTokenStore(token: "wwmcp_old-made-up-token")
    let other = MCPServerController(defaults: defaults, tokenStore: stuck,
                                    meetingsDirectory: { FileManager.default
                                      .temporaryDirectory }, funnel: .disabled)
    other.loadToken()
    stuck.failSaves = true
    stuck.failDeletes = true
    other.regenerateToken()
    #expect(other.token == nil)
    #expect(other.tokenError?.contains("after a restart") == true)
  }

  @Test func anUnconfirmedTokenRemovalFailsClosedAcrossRestarts() throws {
    // Only a read that finds nothing proves the old token is gone; an unreadable Keychain
    // does not.
    #expect(MCPKeychainTokenStore.removalConfirmed(by: .notFound))
    #expect(!MCPKeychainTokenStore.removalConfirmed(by: .failed(errSecInteractionNotAllowed)))
    #expect(!MCPKeychainTokenStore.removalConfirmed(by: .found("wwmcp_old-made-up-token")))

    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let old = "wwmcp_old-made-up-token"
    let stuck = MCPInMemoryTokenStore(token: old)
    let directory = { FileManager.default.temporaryDirectory }
    let first = MCPServerController(defaults: defaults, tokenStore: stuck,
                                    meetingsDirectory: directory, funnel: .disabled)
    first.loadToken()
    stuck.failSaves = true
    stuck.failDeletes = true
    first.regenerateToken()
    #expect(first.token == nil)
    #expect(stuck.load() == .found(old))

    // The next launch must not bring the old token back while the Keychain still holds it.
    let relaunched = MCPServerController(defaults: defaults, tokenStore: stuck,
                                         meetingsDirectory: directory, funnel: .disabled)
    relaunched.loadToken()
    #expect(relaunched.token == nil)
    #expect(relaunched.tokenError != nil)

    // Once a new token is saved, the old one is replaced and the flag clears.
    stuck.failSaves = false
    let recovered = MCPServerController(defaults: defaults, tokenStore: stuck,
                                        meetingsDirectory: directory, funnel: .disabled)
    recovered.loadToken()
    let fresh = try #require(recovered.token)
    #expect(fresh != old)
    #expect(stuck.load() == .found(fresh))
    #expect(defaults.object(forKey: MCPServerController.DefaultsKey.retiredTokenPending) == nil)
  }

  @Test func aTakenPortShowsInUseAndKeepsThePort() async throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let (port, holder) = try #require(MCPRawHTTP.occupyFreePort())
    defer { close(holder) }
    defaults.set(port, forKey: MCPServerController.DefaultsKey.port)
    let controller = MCPServerController(defaults: defaults, tokenStore: MCPInMemoryTokenStore(),
                                         meetingsDirectory: { FileManager.default
                                           .temporaryDirectory }, funnel: .disabled)
    defer { controller.shutdown() }
    controller.setEnabled(true)
    try await waitForStatus(controller) { $0 == .portInUse(port: port) }
    #expect(controller.port == port)
    #expect(controller.localURL == "http://127.0.0.1:\(port)/mcp")
  }

  @Test func portAndHostnameInputsAreValidated() throws {
    let (defaults, suite) = try makeDefaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let controller = MCPServerController(defaults: defaults, tokenStore: MCPInMemoryTokenStore(),
                                         meetingsDirectory: { FileManager.default
                                           .temporaryDirectory }, funnel: .disabled)
    #expect(controller.setPort(80) == false)
    #expect(controller.setPort(70_000) == false)
    #expect(controller.port == MCPServerController.defaultPort)
    #expect(controller.setPort(8123))
    #expect(defaults.integer(forKey: MCPServerController.DefaultsKey.port) == 8123)

    controller.setTailscaleHostname("https://My-Mac.tail1234.ts.net/")
    #expect(controller.remoteURL == "https://my-mac.tail1234.ts.net/mcp")
    controller.setTailscaleHostname("not a host")
    #expect(controller.tailscaleHostnameIsInvalid)
    #expect(controller.remoteURL == nil)
    for invalid in ["localhost", "evil..example", "-bad.example", "a/b", "x"] {
      #expect(MCPHostPolicy.normalizedHostname(invalid) == nil, "\(invalid)")
    }
  }

  @Test func newKeysStayOnThisMac() {
    for key in [MCPServerController.DefaultsKey.enabled, MCPServerController.DefaultsKey.port,
                MCPServerController.DefaultsKey.tailscaleHostname,
                MCPServerController.DefaultsKey.retiredTokenPending] {
      #expect(SettingsSyncRegistry.excluded[key] != nil)
      #expect(!SettingsSyncRegistry.isSynced(key))
    }
  }
}
