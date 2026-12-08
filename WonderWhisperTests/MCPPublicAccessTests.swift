import Foundation
import Network
import Testing
@testable import WonderWhisper

/// Public access through Tailscale Funnel (issue #39): the Funnel commands against a made-up
/// `tailscale`, public request handling at the gate, stricter limits, the access log and the
/// rule that public access never opens without a strong token. Nothing here runs `tailscale`.
struct MCPPublicAccessTests {
  // MARK: - Localhost only

  @Test func funnelForwardsToLoopbackAndTheListenerStillBindsLoopbackOnly() throws {
    #expect(MCPTailscaleFunnel.proxyTarget(port: 7373) == "http://127.0.0.1:7373")
    let arguments = MCPTailscaleFunnel.enableArguments(port: 7373)
    #expect(arguments == ["funnel", "--bg", "--https=443", "http://127.0.0.1:7373"])
    #expect(!arguments.joined(separator: " ").contains("0.0.0.0"))
    let port = try #require(NWEndpoint.Port(rawValue: 7373))
    let parameters = MCPHTTPServer.listenerParameters(port: port)
    #expect(parameters.requiredInterfaceType == .loopback)
    #expect(parameters.acceptLocalOnly)
    guard case let .hostPort(host, _) = parameters.requiredLocalEndpoint else {
      Issue.record("The listener has no required local endpoint")
      return
    }
    #expect("\(host)" == "127.0.0.1")
  }

  // MARK: - Funnel commands and status

  @Test func statusReportsMissingCLIStoppedTailscaleAndMissingName() async {
    let fake = FakeTailscale()
    fake.installed = false
    guard case .unavailable = await fake.funnel.status(port: 7373) else {
      Issue.record("Expected unavailable without the CLI")
      return
    }
    #expect(fake.calls.isEmpty)

    fake.installed = true
    fake.backendRunning = false
    guard case .unavailable = await fake.funnel.status(port: 7373) else {
      Issue.record("Expected unavailable while Tailscale is stopped")
      return
    }
    fake.backendRunning = true
    fake.dnsName = nil
    guard case .unavailable = await fake.funnel.status(port: 7373) else {
      Issue.record("Expected unavailable without a tailnet name")
      return
    }
  }

  @Test func enableRunsTheExactCommandConfirmsItAndDisableRemovesOnlyOurRoute() async {
    let fake = FakeTailscale()
    let funnel = fake.funnel
    #expect(await funnel.status(port: 7373) == .off(hostname: FakeTailscale.hostname))
    #expect(await funnel.enable(port: 7373) == .success(FakeTailscale.hostname))
    #expect(fake.calls.contains(MCPTailscaleFunnel.enableArguments(port: 7373)))
    #expect(await funnel.status(port: 7373) == .on(hostname: FakeTailscale.hostname))
    // A Funnel to another port is not ours.
    #expect(await funnel.status(port: 7374) == .conflict(hostname: FakeTailscale.hostname))

    guard case .success = await funnel.disable(port: 7373) else {
      Issue.record("Disable failed")
      return
    }
    #expect(fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    #expect(await funnel.status(port: 7373) == .off(hostname: FakeTailscale.hostname))
  }

  @Test func someoneElsesRouteOn443IsNeitherReplacedNorRemoved() async {
    let fake = FakeTailscale()
    fake.otherHandlerOn443 = true
    #expect(await fake.funnel.enable(port: 7373)
      == .failure(.conflict(hostname: FakeTailscale.hostname)))
    guard case .success = await fake.funnel.disable(port: 7373) else {
      Issue.record("Disable with nothing of ours should succeed")
      return
    }
    let mutating = fake.calls.filter {
      $0 != MCPTailscaleFunnel.statusArguments && $0 != MCPTailscaleFunnel.serveStatusArguments
    }
    #expect(mutating.isEmpty)
  }

  @Test func funnelNotAllowedTimeoutsAndUnconfirmedChangesAreReported() async {
    let fake = FakeTailscale()
    fake.funnelAllowedInTailnet = false
    #expect(await fake.funnel.enable(port: 7373) == .failure(.notEnabled))
    // The CLI waits for the admin to allow Funnel; the timeout ends it with the same message.
    fake.enableTimesOut = true
    #expect(await fake.funnel.enable(port: 7373) == .failure(.notEnabled))

    fake.funnelAllowedInTailnet = true
    guard case .failure(.commandFailed) = await fake.funnel.enable(port: 7373) else {
      Issue.record("A timed-out enable must fail")
      return
    }
    fake.enableTimesOut = false
    #expect(await fake.funnel.enable(port: 7373) == .success(FakeTailscale.hostname))
    fake.ignoresOff = true
    guard case .failure(.notConfirmed) = await fake.funnel.disable(port: 7373) else {
      Issue.record("An off that changed nothing must not count as done")
      return
    }
  }

  @Test func disableFailsWhenTailscaleCannotBeReadInsteadOfClaimingItIsOff() async {
    let fake = FakeTailscale()
    #expect(await fake.funnel.enable(port: 7373) == .success(FakeTailscale.hostname))
    fake.backendRunning = false
    guard case .failure(.unavailable) = await fake.funnel.disable(port: 7373) else {
      Issue.record("An unreadable Tailscale must not count as Funnel removed")
      return
    }
    #expect(!fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    #expect(fake.funnelPort == 7373)
  }

  @Test func serveConfigParsingHandlesEmptyNoticesAndCaseAndSlashes() {
    let host = FakeTailscale.hostname
    #expect(MCPTailscaleFunnel.state(serveConfig: "", hostname: host, port: 7373)
      == .off(hostname: host))
    #expect(MCPTailscaleFunnel.state(serveConfig: "{}\n", hostname: host, port: 7373)
      == .off(hostname: host))
    let served = """
      Some notice first
      {"Web":{"MY-MAC.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373/"}}}},
       "AllowFunnel":{"my-mac.tail1234.ts.net:443":true}}
      """
    #expect(MCPTailscaleFunnel.state(serveConfig: served, hostname: host, port: 7373)
      == .on(hostname: host))
    // Served on the tailnet only (Serve, no Funnel) is not public.
    let serveOnly = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}}}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: serveOnly, hostname: host, port: 7373)
      == .off(hostname: host))
    #expect(MCPTailscaleFunnel.isOurProxy("http://localhost:7373", port: 7373))
    #expect(!MCPTailscaleFunnel.isOurProxy("http://0.0.0.0:7373", port: 7373))
    #expect(!MCPTailscaleFunnel.isOurProxy("http://127.0.0.1:73730", port: 7373))
    let node = MCPTailscaleFunnel.parseNode(
      #"{"BackendState":"Running","Self":{"DNSName":"My-Mac.tail1234.ts.net."}}"#
    )
    #expect(node?.running == true)
    #expect(node?.hostname == host)
  }

  // MARK: - Gate: public requests and authentication

  @Test func publicRequestsAreRefusedUntilPublicAccessIsOnAndAlwaysNeedTheToken() {
    let token = "wwmcp_gate-token"
    let gate = MCPRequestGate(
      policy: MCPHostPolicy(port: 7373, tailscaleHostname: FakeTailscale.hostname),
      authenticator: MCPBearerTokenAuthenticator(token: token)
    )
    let host = FakeTailscale.hostname
    let off = gate.evaluate(.post(port: 7373, token: token, isPublic: true, host: host))
    #expect(off.refusal?.status == 403)
    #expect(off.outcome == .publicAccessOff)
    #expect(off.isPublic)
    // Local requests are unaffected.
    #expect(gate.evaluate(.post(port: 7373, token: token)).refusal == nil)

    gate.publicAccessAllowed = true
    #expect(gate.evaluate(.post(port: 7373, token: token, isPublic: true, host: host))
      .refusal == nil)
    let missing = gate.evaluate(.post(port: 7373, token: nil, isPublic: true, host: host))
    #expect(missing.refusal?.status == 401)
    #expect(missing.outcome == .unauthorized)
    let wrong = gate.evaluate(.post(port: 7373, token: "wwmcp_gate-tokeN", isPublic: true,
                                    host: host))
    #expect(wrong.refusal?.status == 401)
    // A public client cannot pass as local through a loopback Host: still public, still 401.
    let spoofed = gate.evaluate(.post(port: 7373, token: nil, isPublic: true))
    #expect(spoofed.isPublic)
    #expect(spoofed.refusal?.status == 401)
  }

  @Test func constantTimeComparisonAndStrongTokens() throws {
    #expect(MCPConstantTime.equal([1, 2, 3], [1, 2, 3]))
    #expect(!MCPConstantTime.equal([1, 2, 3], [1, 2, 4]))
    #expect(!MCPConstantTime.equal([1, 2, 3], [1, 2, 3, 0]))
    #expect(!MCPConstantTime.equal([], [0]))
    let token = try MCPToken.generate()
    #expect(MCPToken.isStrong(token))
    #expect(!MCPToken.isStrong("wwmcp_short"))
    #expect(!MCPToken.isStrong(String(token.dropLast()) + "="))
    #expect(!MCPToken.isStrong("x" + token.dropFirst()))
  }

  // MARK: - Rate limits and lockout

  @Test func publicFailedAuthLocksOutSoonerAndBacksOff() {
    let clock = TestClock()
    let limiter = MCPFailedAuthLimiter.publicLimiter(now: { clock.now })
    #expect(limiter.threshold < MCPFailedAuthLimiter().threshold)
    for _ in 0..<limiter.threshold { limiter.recordFailure() }
    let first = limiter.lockedFor() ?? 0
    #expect(first == 60)
    clock.advance(61)
    #expect(limiter.lockedFor() == nil)
    for _ in 0..<limiter.threshold { limiter.recordFailure() }
    let second = limiter.lockedFor() ?? 0
    #expect(second == 120)
    clock.advance(121)
    for _ in 0..<limiter.threshold { limiter.recordFailure() }
    #expect(limiter.lockedFor() == 240)
    // A long quiet spell resets the back-off.
    clock.advance(241 + 15 * 60)
    for _ in 0..<limiter.threshold { limiter.recordFailure() }
    #expect(limiter.lockedFor() == 60)
  }

  @Test func lockoutCapsAtTheMaximum() {
    let clock = TestClock()
    let limiter = MCPFailedAuthLimiter(threshold: 1, window: 60, escalates: true,
                                       maximumLock: 300, now: { clock.now })
    var lengths: [Int] = []
    for _ in 0..<6 {
      limiter.recordFailure()
      let length = limiter.lockedFor() ?? 0
      lengths.append(length)
      clock.advance(TimeInterval(length + 1))
    }
    #expect(lengths == [60, 120, 240, 300, 300, 300])
  }

  @Test func publicRequestRateIsCappedAndLocalTrafficIsSeparate() {
    let clock = TestClock()
    let token = "wwmcp_rate-token"
    let gate = MCPRequestGate(
      policy: MCPHostPolicy(port: 7373, tailscaleHostname: FakeTailscale.hostname),
      authenticator: MCPBearerTokenAuthenticator(token: token),
      publicRateLimiter: MCPRequestRateLimiter(limit: 3, now: { clock.now })
    )
    gate.publicAccessAllowed = true
    let head = MCPHTTPRequestHead.post(port: 7373, token: token, isPublic: true,
                                       host: FakeTailscale.hostname)
    // The early look at a head does not count; only the final check does.
    for _ in 0..<5 { #expect(gate.evaluate(head, countsRequest: false).refusal == nil) }
    for _ in 0..<3 { #expect(gate.evaluate(head).refusal == nil) }
    let limited = gate.evaluate(head)
    #expect(limited.refusal?.status == 429)
    #expect(limited.outcome == .rateLimited)
    #expect(limited.refusal?.header("Retry-After") != nil)
    #expect(gate.evaluate(.post(port: 7373, token: token)).refusal == nil)
    clock.advance(61)
    #expect(gate.evaluate(head).refusal == nil)
    #expect(MCPRequestRateLimiter.publicLimiter().limit < MCPRequestRateLimiter.local().limit)
  }

  @Test func publicFailuresDoNotLockOutLocalClientsOrTheRightToken() {
    let token = "wwmcp_lock-token"
    let gate = MCPRequestGate(
      policy: MCPHostPolicy(port: 7373, tailscaleHostname: FakeTailscale.hostname),
      authenticator: MCPBearerTokenAuthenticator(token: token)
    )
    gate.publicAccessAllowed = true
    let host = FakeTailscale.hostname
    for _ in 0..<5 {
      #expect(gate.evaluate(.post(port: 7373, token: "wwmcp_bad", isPublic: true, host: host))
        .refusal?.status == 401)
    }
    let locked = gate.evaluate(.post(port: 7373, token: "wwmcp_bad", isPublic: true, host: host))
    #expect(locked.refusal?.status == 429)
    #expect(locked.outcome == .lockedOut)
    #expect(gate.evaluate(.post(port: 7373, token: "wwmcp_bad")).refusal?.status == 401)
    #expect(gate.evaluate(.post(port: 7373, token: token, isPublic: true, host: host))
      .refusal == nil)
  }

  // MARK: - Access log

  @Test func accessLogRecordsKnownNamesOnlyAndNeverSecrets() async throws {
    let log = MCPAccessLog()
    let store = try MCPTestMeetingStore()
    let server = try await MCPTestServer(store: store, tailscaleHostname: FakeTailscale.hostname,
                                         accessLog: log)
    server.gate.publicAccessAllowed = true
    #expect(await server.callTool("list_meetings")?.status == 200)
    #expect(await server.post(MCPTestServer.initialize, token: "wwmcp_wrong-secret")?.status
      == 401)
    _ = try #require(await server.post(
      #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"evil\nname","arguments":{"query":"made-up private words"}}}"#,
      headers: [(MCPRequestGate.funnelHeader, "?1"), ("MCP-Protocol-Version", "2025-11-25")],
      host: FakeTailscale.hostname
    ))
    _ = await server.post(#"{"jsonrpc":"2.0","id":3,"method":"made/up","params":{}}"#,
                          headers: [("MCP-Protocol-Version", "2025-11-25")])

    let entries = log.entries
    #expect(entries.count == 4)
    let newestFirst = entries.map(\.summary)
    #expect(newestFirst == ["other", "tools/call other", "POST", "tools/call list_meetings"])
    #expect(entries.map(\.isPublic) == [false, true, false, false])
    #expect(entries[2].outcome == .unauthorized)
    #expect(entries[2].status == 401)
    #expect(entries[3].outcome == .allowed)
    let dump = entries.map { "\($0)" }.joined(separator: "\n")
    for secret in [MCPTestServer.token, "wwmcp_wrong-secret", "made-up private words", "evil"] {
      #expect(!dump.contains(secret))
    }
  }

  @Test func accessLogIsCappedNewestFirstAndClears() {
    let clock = TestClock()
    let log = MCPAccessLog(capacity: 3, now: { clock.now })
    for status in [200, 401, 429, 403, 200] {
      log.record(head: .post(port: 1, token: nil), body: nil, status: status,
                 outcome: .allowed, isPublic: false)
      clock.advance(1)
    }
    #expect(log.entries.map(\.status) == [200, 403, 429])
    #expect(log.entries.first?.id == 4)
    log.clear()
    #expect(log.entries.isEmpty)
    #expect(MCPAccessLog.methodAndTool(Data("not json".utf8)) == (nil, nil))
    #expect(MCPAccessLog.methodAndTool(Data(#"{"method":"tools/list"}"#.utf8))
      == ("tools/list", nil))
  }
}

/// Public access from Settings' controller, with a made-up `tailscale`.
@MainActor
struct MCPPublicAccessControllerTests {
  private func makeController(
    fake: FakeTailscale, tokens: MCPInMemoryTokenStore = MCPInMemoryTokenStore()
  ) throws -> (MCPServerController, () -> Void) {
    let suite = "WonderWhisperTests.MCPPublic.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(MCPRawHTTP.freePort(), forKey: MCPServerController.DefaultsKey.port)
    let store = try MCPTestMeetingStore()
    let controller = MCPServerController(defaults: defaults, tokenStore: tokens,
                                         meetingsDirectory: { store.meetingsDirectory },
                                         funnel: fake.funnel)
    return (controller, {
      controller.shutdown()
      _ = store
      UserDefaults().removePersistentDomain(forName: suite)
    })
  }

  /// Turns the server on and waits until it runs and its first Funnel check is done.
  private func start(_ controller: MCPServerController) async {
    controller.setEnabled(true)
    await waitUntil { controller.status == .running(port: controller.port) }
    await controller.waitForPublicAccessWork()
  }

  private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<300 where !condition() {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  @Test func publicAccessIsRefusedWhileTheServerIsOffOrTheTokenIsBroken() async throws {
    let fake = FakeTailscale()
    let tokens = MCPInMemoryTokenStore()
    let (controller, cleanUp) = try makeController(fake: fake, tokens: tokens)
    defer { cleanUp() }

    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .failed("Turn on the MCP server first."))

    await start(controller)
    tokens.failSaves = true
    tokens.failDeletes = true
    controller.regenerateToken()
    #expect(controller.token == nil)
    #expect(controller.publicAccessBlocker != nil)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    guard case .failed = controller.publicAccess else {
      Issue.record("Public access must be refused without a token")
      return
    }
    #expect(!fake.calls.contains(MCPTailscaleFunnel.enableArguments(port: controller.port)))
    #expect(fake.funnelPort == nil)
  }

  @Test func turningOnServesPublicRequestsAndTurningOffRefusesThemAtOnce() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    let port = controller.port
    let token = try #require(controller.token)

    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .on(hostname: FakeTailscale.hostname))
    #expect(controller.publicURL == "https://\(FakeTailscale.hostname)/mcp")
    #expect(controller.tailscaleHostname == FakeTailscale.hostname)
    #expect(fake.funnelPort == port)

    let request = MCPRawHTTP.request(
      port: port, host: FakeTailscale.hostname,
      headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(token)"),
                                            (MCPRequestGate.funnelHeader, "?1")],
      body: MCPTestServer.initialize
    )
    #expect(await MCPRawHTTP.exchange(port: port, raw: request)?.status == 200)
    await waitUntil { !controller.accessLog.isEmpty }
    #expect(controller.accessLog.first?.isPublic == true)
    #expect(controller.accessLog.first?.summary == "initialize")

    controller.turnOffPublicAccess()
    // Refused before Tailscale has even answered.
    #expect(await MCPRawHTTP.exchange(port: port, raw: request)?.status == 403)
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)

    controller.clearAccessLog()
    await waitUntil { controller.accessLog.isEmpty }
    #expect(controller.accessLog.isEmpty)
  }

  @Test func turningTheServerOffOrBreakingTheTokenTakesFunnelDown() async throws {
    let fake = FakeTailscale()
    let tokens = MCPInMemoryTokenStore()
    let (controller, cleanUp) = try makeController(fake: fake, tokens: tokens)
    defer { cleanUp() }
    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)

    controller.setEnabled(false)
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)

    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)
    tokens.failSaves = true
    controller.regenerateToken()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)
  }

  @Test func aPortHeldByAnotherProgramIsNeverPublished() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    let holder = try #require(MCPRawHTTP.occupy(port: controller.port))
    defer { close(holder) }
    controller.setEnabled(true)
    await waitUntil { controller.status == .portInUse(port: controller.port) }
    #expect(controller.status == .portInUse(port: controller.port))
    #expect(controller.publicAccessBlocker != nil)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(!controller.publicAccess.isOn)
    #expect(!fake.calls.contains(MCPTailscaleFunnel.enableArguments(port: controller.port)))
    #expect(fake.funnelPort == nil)
  }

  @Test func turnOffRightAfterTurnOnEndsOff() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    controller.turnOnPublicAccess()
    controller.turnOffPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)
  }

  @Test func aFunnelFoundAtLaunchIsShownOrTakenDownWhenNotAllowed() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    fake.funnelPort = controller.port
    // Server off: the route found is removed rather than trusted.
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)

    await start(controller)
    fake.funnelPort = controller.port
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .on(hostname: FakeTailscale.hostname))

    fake.installed = false
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    guard case .unavailable = controller.publicAccess else {
      Issue.record("Expected unavailable without the CLI")
      return
    }
  }
}
