import Darwin
import Foundation
import Network
import Testing
@testable import WonderWhisper

/// Every security requirement of the MCP server (issue #38), against a real server on an
/// ephemeral 127.0.0.1 port with a made-up meeting store under `$TMPDIR`.
struct MCPServerSecurityTests {
  private static let secretTitle = "Made-up secret planning call"

  private func storeWithMeeting() throws -> MCPTestMeetingStore {
    let store = try MCPTestMeetingStore()
    try store.add(MCPTestMeetingStore.meeting(
      title: Self.secretTitle, startedAt: Date(timeIntervalSince1970: 1_800_000_000),
      notes: "Made-up notes that must never leak."
    ))
    return store
  }

  // MARK: - Authentication

  @Test func initializeWithoutAuthorizationHeaderIs401WithNoData() async throws {
    let store = try storeWithMeeting()
    let server = try await MCPTestServer(store: store)
    let response = try #require(await server.post(MCPTestServer.initialize, token: nil))
    #expect(response.status == 401)
    #expect(response.headers["www-authenticate"]?.hasPrefix("Bearer") == true)
    #expect(!response.text.contains("protocolVersion"))
    #expect(!response.text.contains("WonderWhisper meetings"))
  }

  @Test func wrongTokenIs401ForInitializeAndToolCalls() async throws {
    let store = try storeWithMeeting()
    let server = try await MCPTestServer(store: store)
    let initialize = try #require(await server.post(MCPTestServer.initialize,
                                                    token: "wwmcp_wrong"))
    #expect(initialize.status == 401)
    let call = try #require(await server.callTool("list_meetings", token: "wwmcp_wrong"))
    #expect(call.status == 401)
    #expect(!call.text.contains(Self.secretTitle))
    // A prefix of the real token is not the token.
    let prefix = String(MCPTestServer.token.dropLast())
    #expect(await server.callTool("list_meetings", token: prefix)?.status == 401)
  }

  @Test func malformedAuthorizationHeadersAre401() async throws {
    let store = try storeWithMeeting()
    let server = try await MCPTestServer(store: store)
    let variants: [[(String, String)]] = [
      [("Authorization", "Basic \(MCPTestServer.token)")],
      [("Authorization", MCPTestServer.token)],
      [("Authorization", "Bearer")],
      [("Authorization", "Bearer \(MCPTestServer.token)"),
       ("Authorization", "Bearer \(MCPTestServer.token)")]
    ]
    for headers in variants {
      let response = try #require(await server.post(MCPTestServer.initialize, token: nil,
                                                    headers: headers))
      #expect(response.status == 401)
      #expect(!response.text.contains(Self.secretTitle))
    }
  }

  @Test func correctTokenIsAcceptedAndSchemeIsCaseInsensitive() async throws {
    let server = try await MCPTestServer()
    #expect(await server.post(MCPTestServer.initialize)?.status == 200)
    let lower = try #require(await server.post(
      MCPTestServer.initialize, token: nil,
      headers: [("authorization", "bearer \(MCPTestServer.token)")]
    ))
    #expect(lower.status == 200)
  }

  @Test func replacingTheTokenInvalidatesTheOldOneImmediately() async throws {
    let server = try await MCPTestServer()
    #expect(await server.post(MCPTestServer.initialize)?.status == 200)
    server.authenticator.setToken("wwmcp_new-token")
    #expect(await server.post(MCPTestServer.initialize)?.status == 401)
    #expect(await server.post(MCPTestServer.initialize, token: "wwmcp_new-token")?.status == 200)
    server.authenticator.setToken(nil)
    #expect(await server.post(MCPTestServer.initialize, token: "wwmcp_new-token")?.status == 401)
  }

  @Test func aBodyCompletedAfterRegenerateIsCheckedAgainstTheNewToken() async throws {
    let server = try await MCPTestServer()
    let raw = MCPRawHTTP.request(
      port: server.port,
      headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(MCPTestServer.token)")],
      body: MCPTestServer.initialize)
    let split = try #require(raw.range(of: Data("\r\n\r\n".utf8))).upperBound
    let fd = try #require(MCPRawHTTP.connectSocket(port: server.port))
    defer { close(fd) }
    // The head passes with the current token; the body is held back until after Regenerate.
    #expect(MCPRawHTTP.sendAll(fd, Data(raw[..<split])))
    try await Task.sleep(nanoseconds: 200_000_000)
    server.authenticator.setToken("wwmcp_new-token")
    #expect(MCPRawHTTP.sendAll(fd, Data(raw[split...])))
    let response = MCPRawHTTP.parse(await MCPRawHTTP.receiveAll(fd))
    #expect(response?.status == 401)
    #expect(response?.text.contains("serverInfo") == false)
  }

  @Test func constantTimeComparisonIsCorrectForEqualAndUnequalInputs() {
    #expect(MCPConstantTime.equal([1, 2, 3], [1, 2, 3]))
    #expect(!MCPConstantTime.equal([1, 2, 3], [1, 2, 4]))
    #expect(!MCPConstantTime.equal([9, 2, 3], [1, 2, 3]))
    #expect(!MCPConstantTime.equal([1, 2], [1, 2, 3]))
    #expect(MCPConstantTime.equal([], []))
    #expect(!MCPConstantTime.equal([], [0]))
    #expect(!MCPConstantTime.equal([1, 2, 3, 0], [1, 2, 3]))
  }

  @Test func generatedTokensCarry32SecureRandomBytes() throws {
    var seen: Set<String> = []
    for _ in 0..<200 {
      let token = try MCPToken.generate()
      #expect(token.hasPrefix(MCPToken.prefix))
      let encoded = String(token.dropFirst(MCPToken.prefix.count))
      #expect(encoded.count == 43)
      #expect(encoded.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-"
        || $0 == "_") })
      var base64 = encoded.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
      base64 += "="
      #expect(Data(base64Encoded: base64)?.count == 32)
      seen.insert(token)
    }
    #expect(seen.count == 200)
    #expect(MCPToken.masked.hasPrefix(MCPToken.prefix))
    #expect(!seen.contains { MCPToken.masked.contains($0.dropFirst(MCPToken.prefix.count)) })
  }

  // MARK: - Failed-auth rate limit

  @Test func failedAttemptsAreRateLimitedWithoutLockingOutTheRealToken() async throws {
    let clock = TestClock()
    let limiter = MCPFailedAuthLimiter(threshold: 3, window: 60, now: { clock.now })
    let server = try await MCPTestServer(limiter: limiter)
    for _ in 0..<3 {
      #expect(await server.post(MCPTestServer.initialize, token: "wwmcp_bad")?.status == 401)
    }
    let limited = try #require(await server.post(MCPTestServer.initialize, token: "wwmcp_bad"))
    #expect(limited.status == 429)
    #expect(Int(limited.headers["retry-after"] ?? "") ?? 0 >= 1)
    #expect(await server.post(MCPTestServer.initialize, token: nil)?.status == 429)
    // The real agent still gets in while the limit holds.
    #expect(await server.post(MCPTestServer.initialize)?.status == 200)
    clock.advance(61)
    #expect(await server.post(MCPTestServer.initialize, token: "wwmcp_bad")?.status == 401)
  }

  // MARK: - Host and Origin (DNS rebinding)

  @Test func hostOutsideTheAllowListIs403() async throws {
    let store = try storeWithMeeting()
    let server = try await MCPTestServer(store: store)
    for host in ["evil.example", "evil.example:\(server.port)", "127.0.0.1:1",
                 "localhost.evil.example:\(server.port)", "", "my-mac.tail1234.ts.net",
                 // A loopback name must carry the server's port.
                 "localhost", "127.0.0.1", "[::1]"] {
      let response = try #require(await server.post(MCPTestServer.initialize, host: host))
      #expect(response.status == 403 || response.status == 400, "host \(host)")
      #expect(!response.text.contains(Self.secretTitle))
    }
    for host in ["127.0.0.1:\(server.port)", "localhost:\(server.port)", "[::1]:\(server.port)",
                 "LOCALHOST:\(server.port)"] {
      #expect(await server.post(MCPTestServer.initialize, host: host)?.status == 200,
              "host \(host)")
    }
  }

  @Test func tailscaleHostnameIsAllowedOnlyOnceConfigured() async throws {
    let server = try await MCPTestServer()
    let host = "my-mac.tail1234.ts.net"
    #expect(await server.post(MCPTestServer.initialize, host: host)?.status == 403)
    server.gate.hostPolicy = MCPHostPolicy(port: server.port,
                                           tailscaleHostname: "https://My-Mac.tail1234.ts.net/")
    #expect(await server.post(MCPTestServer.initialize, host: host)?.status == 200)
    #expect(await server.post(MCPTestServer.initialize, host: "\(host):443")?.status == 200)
    #expect(await server.post(MCPTestServer.initialize, host: "\(host):8443")?.status == 403)
    #expect(await server.post(
      MCPTestServer.initialize, headers: [("Origin", "https://\(host)")], host: host
    )?.status == 200)
  }

  @Test func browserCrossOriginRequestsAre403() async throws {
    let store = try storeWithMeeting()
    let server = try await MCPTestServer(store: store)
    for origin in ["https://evil.example", "http://localhost:3000", "null",
                   "http://127.0.0.1:\(server.port + 1)", "https://127.0.0.1:\(server.port)"] {
      let response = try #require(await server.post(MCPTestServer.initialize,
                                                    headers: [("Origin", origin)]))
      #expect(response.status == 403, "origin \(origin)")
      #expect(!response.text.contains(Self.secretTitle))
    }
    // Its own origin, and no Origin at all (non-browser agents), are fine.
    #expect(await server.post(MCPTestServer.initialize,
                              headers: [("Origin", "http://localhost:\(server.port)")])?
      .status == 200)
    #expect(await server.post(MCPTestServer.initialize)?.status == 200)
  }

  @Test func originIsCheckedEvenWithAValidToken() async throws {
    let server = try await MCPTestServer()
    let response = try #require(await server.callTool("list_meetings"))
    #expect(response.status == 200)
    let rebinding = try #require(await server.post(
      MCPTestServer.initialize, headers: [("Origin", "http://attacker.example")],
      host: "127.0.0.1:\(server.port)"
    ))
    #expect(rebinding.status == 403)
  }

  // MARK: - Bind address

  @Test func serverBindsTo127001Only() async throws {
    let server = try await MCPTestServer()
    #expect(MCPHTTPServer.bindHost == "127.0.0.1")
    let parameters = try #require(server.server.activeParameters)
    guard case let .hostPort(host, _)? = parameters.requiredLocalEndpoint else {
      Issue.record("listener has no required local endpoint")
      return
    }
    #expect("\(host)" == "127.0.0.1")
    #expect(parameters.requiredInterfaceType == .loopback)
    #expect(parameters.acceptLocalOnly)
    #expect(MCPRawHTTP.canConnect(port: server.port, host: "127.0.0.1"))
    // Not reachable on this Mac's network address.
    if let address = MCPRawHTTP.nonLoopbackIPv4() {
      #expect(!MCPRawHTTP.canConnect(port: server.port, host: address), "reached on \(address)")
    }
  }

  // MARK: - Size limits and timeouts

  @Test func oversizedBodiesAndHeadersAreRefusedUnread() async throws {
    let server = try await MCPTestServer()
    let declared = MCPRawHTTP.request(
      port: server.port,
      headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(MCPTestServer.token)")],
      body: ""
    )
    // Claim a 10 MB body but send none: the server must answer at once, not wait for it.
    let raw = String(decoding: declared, as: UTF8.self)
      .replacingOccurrences(of: "Content-Length: 0", with: "Content-Length: 10485760")
    #expect(await MCPRawHTTP.exchange(port: server.port, raw: Data(raw.utf8))?.status == 413)

    let bigBody = String(repeating: "a", count: 70 * 1024)
    #expect(await server.post("{\"x\":\"\(bigBody)\"}")?.status == 413)

    let bigHeader = String(repeating: "b", count: 20 * 1024)
    #expect(await server.post(MCPTestServer.initialize,
                              headers: [("X-Padding", bigHeader)])?.status == 431)
  }

  @Test func chunkedBodiesOverTheLimitAreRefused() async throws {
    let server = try await MCPTestServer()
    var text = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n"
    text += "Authorization: Bearer \(MCPTestServer.token)\r\n"
    text += "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"
    text += String(70 * 1024, radix: 16) + "\r\n"
    let response = await MCPRawHTTP.exchange(port: server.port, raw: Data(text.utf8))
    #expect(response?.status == 413)
  }

  @Test func smugglingStyleFramingIsRefused() async throws {
    let server = try await MCPTestServer()
    var text = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n"
    text += "Authorization: Bearer \(MCPTestServer.token)\r\n"
    text += "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    #expect(await MCPRawHTTP.exchange(port: server.port, raw: Data(text.utf8))?.status == 400)
  }

  @Test func slowClientsAreTimedOut() async throws {
    var limits = MCPServerLimits.standard
    limits.headerTimeout = 0.3
    limits.requestTimeout = 0.6
    limits.connectionLifetime = 2
    let server = try await MCPTestServer(limits: limits)
    let started = Date()
    // Half a request line, then silence.
    let partial = await MCPRawHTTP.exchange(port: server.port, raw: Data("POST /mc".utf8))
    #expect(partial?.status == 408)
    // Headers but a body that never arrives.
    let head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nAuthorization: Bearer "
      + "\(MCPTestServer.token)\r\nContent-Type: application/json\r\nContent-Length: 50\r\n\r\n{"
    let body = await MCPRawHTTP.exchange(port: server.port, raw: Data(head.utf8))
    #expect(body?.status == 408)
    #expect(Date().timeIntervalSince(started) < 10)
    // The server drops its record of a connection just after the reply is sent.
    for _ in 0..<200 where server.server.openConnectionCount > 0 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(server.server.openConnectionCount == 0)
  }

  @Test func connectionsBeyondTheCapAreClosedAtOnce() async throws {
    var limits = MCPServerLimits.standard
    limits.maximumConnections = 2
    limits.headerTimeout = 3
    let server = try await MCPTestServer(limits: limits)
    let idle = (0..<2).compactMap { _ in MCPRawHTTP.connectSocket(port: server.port) }
    defer { idle.forEach { close($0) } }
    #expect(idle.count == 2)
    try await Task.sleep(nanoseconds: 200_000_000)
    let extra = try #require(MCPRawHTTP.connectSocket(port: server.port))
    defer { close(extra) }
    // The server closes it without a reply.
    #expect(await MCPRawHTTP.receiveAll(extra).isEmpty)
  }

  // MARK: - Port and threading

  @Test func aTakenPortIsReportedNotSwapped() async throws {
    let (port, holder) = try #require(MCPRawHTTP.occupyFreePort())
    defer { close(holder) }
    let gate = MCPRequestGate(policy: MCPHostPolicy(port: port, tailscaleHostname: nil),
                              authenticator: MCPBearerTokenAuthenticator(token: "x"))
    let server = MCPHTTPServer(port: port, gate: gate, handler: MCPProtocolHandler(
      tools: MCPMeetingTools(reader: MCPMeetingReader(
        rootDirectory: FileManager.default.temporaryDirectory))))
    server.start()
    var state = server.state
    for _ in 0..<200 {
      state = server.state
      if case .failed = state { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(state == .failed(.portInUse(UInt16(port))))
    server.stop()
  }

  @Test func requestsAreHandledOffTheMainThread() async throws {
    let probe = ThreadProbe()
    let server = try await MCPTestServer(handler: probe)
    #expect(await server.post("{}")?.status == 200)
    #expect(probe.ranOnMain == false)
  }

  @MainActor
  @Test func serverAnswersWhileTheMainThreadIsBlocked() async throws {
    let server = try await MCPTestServer()
    let port = server.port
    let request = MCPRawHTTP.request(
      port: port,
      headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(MCPTestServer.token)")],
      body: MCPTestServer.initialize
    )
    let done = DispatchSemaphore(value: 0)
    let status = StatusBox()
    Thread.detachNewThread {
      if let fd = MCPRawHTTP.connectSocket(port: port) {
        _ = MCPRawHTTP.sendAll(fd, request)
        status.value = MCPRawHTTP.parse(MCPRawHTTP.readAll(fd))?.status
        close(fd)
      }
      done.signal()
    }
    // Block the main thread outright: the server must not need it. The client thread
    // signals once the server closes the connection, so this waits on the reply itself (the
    // server's own connection lifetime bounds it), not on a clock that a busy suite can beat.
    done.wait()
    #expect(status.value == 200)
  }
}

final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current = Date(timeIntervalSince1970: 1_900_000_000)
  var now: Date { lock.withLock { current } }
  func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

final class StatusBox: @unchecked Sendable {
  var value: Int?
}

final class ThreadProbe: MCPRequestHandling, @unchecked Sendable {
  private let lock = NSLock()
  private var onMain: Bool?
  var ranOnMain: Bool? { lock.withLock { onMain } }

  func handle(_ request: MCPHTTPRequest) async -> MCPHTTPResponse {
    let main = Thread.isMainThread
    lock.withLock { onMain = main }
    return .json(200, ["ok": true])
  }
}
