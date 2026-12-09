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
    let arguments = MCPTailscaleFunnel.foregroundArguments(port: 7373)
    // Foreground (no --bg): the route lasts only as long as the app's process.
    #expect(arguments == ["funnel", "--https=443", "http://127.0.0.1:7373"])
    #expect(!arguments.contains("--bg"))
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

  @Test func startRunsAForegroundFunnelAndStoppingItEndsTheRoute() async throws {
    let fake = FakeTailscale()
    let result = await fake.funnel.start(port: 7373)
    guard case let .success(session) = result else {
      Issue.record("Start failed: \(result)")
      return
    }
    #expect(session.hostname == FakeTailscale.hostname)
    #expect(fake.calls.contains(MCPTailscaleFunnel.foregroundArguments(port: 7373)))
    #expect(!fake.calls.contains { $0.contains("--bg") })
    let process = try #require(fake.process)
    #expect(process.target == "http://127.0.0.1:7373")
    // Nothing persistent was written.
    #expect(fake.funnelPort == nil)
    await session.stop()
    #expect(!session.isRunning)
    #expect(fake.process == nil)
  }

  @Test func aPersistentRouteToOurPortIsRemovedAndOneForSomethingElseIsLeftAlone() async {
    let fake = FakeTailscale()
    fake.funnelPort = 7373
    #expect(await fake.funnel.status(port: 7373) == .on(hostname: FakeTailscale.hostname))
    guard case .success = await fake.funnel.start(port: 7373) else {
      Issue.record("Start should replace a persistent route to our port")
      return
    }
    #expect(fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    #expect(fake.funnelPort == nil)

    let other = FakeTailscale()
    other.otherHandlerOn443 = true
    guard case .failure(.conflict) = await other.funnel.start(port: 7373) else {
      Issue.record("Another service on 443 is a conflict")
      return
    }
    guard case .success = await other.funnel.disable(port: 7373) else {
      Issue.record("Disable with nothing of ours should succeed")
      return
    }
    let mutating = other.calls.filter {
      $0 != MCPTailscaleFunnel.statusArguments && $0 != MCPTailscaleFunnel.serveStatusArguments
    }
    #expect(mutating.isEmpty)
  }

  @Test func funnelNotAllowedHangsAndUnconfirmedChangesAreReported() async {
    let fake = FakeTailscale()
    fake.funnelAllowedInTailnet = false
    guard case .failure(.notEnabled) = await fake.funnel.start(port: 7373) else {
      Issue.record("Expected notEnabled")
      return
    }
    #expect(fake.process == nil)

    fake.funnelAllowedInTailnet = true
    fake.startHangs = true
    guard case .failure(.commandFailed) = await fake.funnel.start(port: 7373) else {
      Issue.record("A Funnel that never comes up must fail")
      return
    }
    #expect(fake.process == nil)

    fake.funnelPort = 7373
    fake.ignoresOff = true
    guard case .failure(.notConfirmed) = await fake.funnel.disable(port: 7373) else {
      Issue.record("An off that changed nothing must not count as done")
      return
    }
  }

  @Test func disableFailsWhenTailscaleCannotBeReadInsteadOfClaimingItIsOff() async {
    let fake = FakeTailscale()
    fake.funnelPort = 7373
    fake.backendRunning = false
    guard case .failure(.unavailable) = await fake.funnel.disable(port: 7373) else {
      Issue.record("An unreadable Tailscale must not count as Funnel removed")
      return
    }
    #expect(!fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    #expect(fake.funnelPort == 7373)
  }

  @Test func aClosedOrReopenedSlotRefusesToLaunch() {
    let slot = MCPFunnelSessionSlot()
    var launches = 0
    let make: () -> MCPFunnelSession? = {
      launches += 1
      return MCPFunnelSession(hostname: FakeTailscale.hostname,
                              process: FakeFunnelProcess(output: "", target: "t"))
    }
    let stale = slot.open()
    _ = slot.close()
    guard case .closed = slot.launch(ticket: stale, make) else {
      Issue.record("A closed slot must not launch")
      return
    }
    let fresh = slot.open()
    guard case .closed = slot.launch(ticket: stale, make) else {
      Issue.record("An older ticket must not launch after a reopen")
      return
    }
    guard case let .launched(session) = slot.launch(ticket: fresh, make) else {
      Issue.record("An open ticket launches")
      return
    }
    #expect(launches == 1)
    #expect(slot.current === session)
    // A session taken out to be stopped is still handed back until its process has exited.
    #expect(slot.take() === session)
    #expect(slot.current == nil)
    #expect(slot.close().map(ObjectIdentifier.init) == [ObjectIdentifier(session)])
    session.stopNow()
    #expect(slot.close().isEmpty)
  }

  @Test func theWatchdogEndsTheProgramWhenItsPipeCloses() async throws {
    // A real child under the real watchdog, with /bin/sleep standing in for tailscale.
    let process = try #require(MCPWatchedProcess(
      executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["600"]
    ))
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(process.isRunning)
    let ended = MCPTestFlag()
    process.setExitHandler { ended.set() }
    // Left alone the program runs for 10 minutes; the wide margin keeps a stalled test machine
    // from failing this, while still proving the watchdog ended it.
    let deadline = Date().addingTimeInterval(60)
    process.stopNow()
    while process.isRunning, !Date().isOnOrAfter(deadline) {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    #expect(!process.isRunning)
    for _ in 0..<100 where !ended.isSet {
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    #expect(ended.isSet)

    // Arguments reach the program as they are, never through the shell.
    let echo = try #require(MCPWatchedProcess(
      executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["$HOME;", "`id`"]
    ))
    let echoDeadline = Date().addingTimeInterval(60)
    while echo.isRunning, !Date().isOnOrAfter(echoDeadline) {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(echo.output.trimmingCharacters(in: .whitespacesAndNewlines) == "$HOME; `id`")
  }

  @Test func stoppingEscalatesUntilAStubbornOrSuspendedProgramIsGone() async throws {
    // A program that ignores SIGTERM and is then suspended: only SIGKILL ends it, and the
    // watchdog must not report it ended before it really has.
    let process = try #require(MCPWatchedProcess(
      executable: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", "trap '' TERM; echo $$; while :; do sleep 1; done"]
    ))
    var pid: pid_t?
    for _ in 0..<100 where pid == nil {
      pid = pid_t(process.output.trimmingCharacters(in: .whitespacesAndNewlines))
      if pid == nil { try await Task.sleep(nanoseconds: 50_000_000) }
    }
    let child = try #require(pid)
    #expect(kill(child, SIGSTOP) == 0)

    // A long timeout: the watchdog's own escalation (SIGKILL after 3 s) ends it.
    await process.stop(timeout: 30)
    #expect(!process.isRunning)
    #expect(kill(child, 0) == -1)
    #expect(errno == ESRCH)
  }

  /// Starts a program that ignores SIGTERM and returns it with its pid. Its watchdog waits
  /// 10 minutes before its own SIGKILL, so only an immediate kill can end it during a test.
  private func stubbornProgram() async throws -> (MCPWatchedProcess, pid_t) {
    let process = try #require(MCPWatchedProcess(
      executable: URL(fileURLWithPath: "/bin/sh"),
      arguments: ["-c", "trap '' TERM; echo $$; while :; do sleep 1; done"],
      killAfter: 600
    ))
    var pid: pid_t?
    for _ in 0..<100 where pid == nil {
      pid = pid_t(process.output.trimmingCharacters(in: .whitespacesAndNewlines))
      if pid == nil { try await Task.sleep(nanoseconds: 50_000_000) }
    }
    return (process, try #require(pid))
  }

  @Test func stopKillsAtOnceAtItsDeadlineOrWhenCancelled() async throws {
    // Nothing but the deadline or cancellation can end these programs before 10 minutes, so
    // finding them gone proves stop() killed them at once. The time limits are loose on
    // purpose: a stalled test machine must not fail this.
    let (timed, timedPID) = try await stubbornProgram()
    var start = Date()
    await timed.stop(timeout: 0.2)
    #expect(!timed.isRunning)
    #expect(kill(timedPID, 0) == -1)
    #expect(Date().timeIntervalSince(start) < 120)

    let (cancelled, cancelledPID) = try await stubbornProgram()
    start = Date()
    let stopping = Task { await cancelled.stop(timeout: 300) }
    try await Task.sleep(nanoseconds: 200_000_000)
    stopping.cancel()
    await stopping.value
    #expect(!cancelled.isRunning)
    #expect(kill(cancelledPID, 0) == -1)
    #expect(Date().timeIntervalSince(start) < 120)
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
    #expect(MCPTailscaleFunnel.pointsAtPort("http://localhost:7373", port: 7373))
    #expect(MCPTailscaleFunnel.pointsAtPort("http://127.0.0.1:7373/mcp", port: 7373))
    #expect(MCPTailscaleFunnel.pointsAtPort("127.0.0.1:7373", port: 7373))
    #expect(!MCPTailscaleFunnel.pointsAtPort("http://0.0.0.0:7373", port: 7373))
    #expect(!MCPTailscaleFunnel.pointsAtPort("http://127.0.0.1:73730", port: 7373))
    #expect(!MCPTailscaleFunnel.pointsAtPort("http://example.com:7373", port: 7373))

    // Only handlers to the MCP port (any path): ours, removable with `off`.
    let pathOnly = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/mcp":{"Proxy":"http://127.0.0.1:7373"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: pathOnly, hostname: host, port: 7373)
      == .on(hostname: host))
    // The MCP port next to something else: still reachable, but not ours to remove.
    let mixed = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"},"/mcp":{"Proxy":"http://127.0.0.1:7373"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: mixed, hostname: host, port: 7373)
      == .external(hostname: host))
    // A public route to the MCP port on another Funnel port counts too.
    let otherPort = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}},"my-mac.tail1234.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:8443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: otherPort, hostname: host, port: 7373)
      == .external(hostname: host))
    // Another process's foreground Funnel to the MCP port: reachable, and not ours to end.
    let foreground = #"{"Foreground":{"session-1":{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:443":true}}}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: foreground, hostname: host, port: 7373)
      == .external(hostname: host))
    // A tailnet-only 443 route to the port doesn't hide a public 8443 one to it.
    let serveOnlyAndPublic = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}},"my-mac.tail1234.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:8443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: serveOnlyAndPublic, hostname: host, port: 7373)
      == .external(hostname: host))
    // Nor does the app's own removable 443 route hide a public TCP forward on 8443.
    let ownedAndTCP = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7373"}}}},"TCP":{"8443":{"TCPForward":"127.0.0.1:7373"}},"AllowFunnel":{"my-mac.tail1234.ts.net:443":true,"my-mac.tail1234.ts.net:8443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: ownedAndTCP, hostname: host, port: 7373)
      == .external(hostname: host))
    // Removing several handlers would otherwise wait for a confirmation nobody can give.
    #expect(MCPTailscaleFunnel.disableArguments.contains("--yes"))
    // Something else only: a conflict that leaves the MCP port alone.
    let other = #"{"Web":{"my-mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}},"AllowFunnel":{"my-mac.tail1234.ts.net:443":true}}"#
    #expect(MCPTailscaleFunnel.state(serveConfig: other, hostname: host, port: 7373)
      == .conflict(hostname: host))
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
    // A gate that serves nothing refuses even a local request with the right token.
    gate.servesRequests = false
    #expect(gate.evaluate(.post(port: 7373, token: token)).refusal?.status == 503)
    gate.servesRequests = true
    #expect(gate.evaluate(.post(port: 7373, token: token)).refusal == nil)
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

    // A request is logged as its connection ends, which can be just after the reply arrives.
    for _ in 0..<1000 where log.entries.count < 4 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let entries = log.entries
    try #require(entries.count == 4)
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

  @Test func aFloodOfRefusedRequestsFoldsAndNotifiesOnce() {
    let notices = MCPTestCounter()
    let log = MCPAccessLog(capacity: 3) { notices.increment() }
    log.record(head: .post(port: 1, token: nil), body: nil, status: 200, outcome: .allowed,
               isPublic: false)
    for _ in 0..<10_000 {
      log.record(head: .post(port: 1, token: nil), body: nil, status: 401,
                 outcome: .unauthorized, isPublic: true)
    }
    // One entry for the flood, and the earlier request is still there.
    #expect(log.entries.count == 2)
    #expect(log.entries.first?.repeats == 10_000)
    #expect(log.entries.last?.outcome == .allowed)
    // Observers were told once, not once per request, until they read the changes.
    #expect(notices.value == 1)
    _ = log.takeChanges()
    log.record(head: .post(port: 1, token: nil), body: nil, status: 429, outcome: .lockedOut,
               isPublic: true)
    log.clear()
    #expect(notices.value == 2)
    #expect(log.takeChanges().isEmpty)

    // Allowed requests are never folded.
    log.record(head: .post(port: 1, token: nil), body: nil, status: 200, outcome: .allowed,
               isPublic: false)
    log.record(head: .post(port: 1, token: nil), body: nil, status: 200, outcome: .allowed,
               isPublic: false)
    #expect(log.entries.count == 2)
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
    #expect(!fake.calls.contains(MCPTailscaleFunnel.foregroundArguments(port: controller.port)))
    #expect(fake.process == nil)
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
    #expect(fake.process?.target == "http://127.0.0.1:\(port)")
    #expect(fake.funnelPort == nil)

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
    #expect(fake.process == nil)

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
    #expect(fake.process == nil)

    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)
    tokens.failSaves = true
    controller.regenerateToken()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.process == nil)
  }

  @Test func aPortHeldByAnotherProgramIsNeverPublished() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    let (port, holder) = try #require(MCPRawHTTP.occupyFreePort())
    defer { close(holder) }
    controller.setPort(port)
    controller.setEnabled(true)
    await waitUntil { controller.status == .portInUse(port: controller.port) }
    #expect(controller.status == .portInUse(port: controller.port))
    #expect(controller.publicAccessBlocker != nil)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(!controller.publicAccess.isOn)
    #expect(!fake.calls.contains(MCPTailscaleFunnel.foregroundArguments(port: controller.port)))
    #expect(fake.process == nil)
  }

  @Test func aStartUnderWayNeverLaunchesFunnelOnceTheServerIsOff() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    // Tailscale is slow to answer, so the start is still checking state when the server stops.
    fake.statusDelay = 0.2
    controller.turnOnPublicAccess()
    controller.setEnabled(false)
    await controller.waitForPublicAccessWork()
    #expect(!controller.publicAccess.isOn)
    #expect(!fake.calls.contains(MCPTailscaleFunnel.foregroundArguments(port: controller.port)))
    #expect(fake.process == nil)
  }

  @Test func theListenerStaysBoundUntilFunnelHasEnded() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    let port = controller.port
    fake.holdStops()
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)

    controller.setEnabled(false)
    // Funnel is still ending: the port stays ours, so no other program can take it.
    await waitUntil { fake.stopRequests > 0 }
    #expect(fake.process != nil)
    let early = MCPRawHTTP.occupy(port: port)
    if let early { close(early) }
    #expect(early == nil)

    fake.releaseStops()
    await controller.waitForRetiredListeners()
    #expect(fake.process == nil)
    var holder: Int32?
    for _ in 0..<100 {
      holder = MCPRawHTTP.occupy(port: port)
      if holder != nil { break }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    if let holder { close(holder) }
    #expect(holder != nil)

    // A restart on the same port during that window starts once the old listener is gone.
    await start(controller)
    fake.holdStops()
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)
    controller.restart()
    #expect(controller.status == .starting)
    fake.releaseStops()
    await controller.waitForRetiredListeners()
    await waitUntil { controller.status == .running(port: port) }
    #expect(controller.status == .running(port: port))
    #expect(fake.process == nil)
  }

  @Test func aTurnOffStillEndingFunnelKeepsTheListenerBound() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    let port = controller.port
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess.isOn)

    // Turn Off has taken the session and is waiting for Funnel to end when the server stops.
    fake.holdStops()
    controller.turnOffPublicAccess()
    await waitUntil { fake.stopRequests > 0 }
    #expect(fake.stopRequests > 0)
    #expect(fake.process != nil)
    controller.setEnabled(false)
    let early = MCPRawHTTP.occupy(port: port)
    if let early { close(early) }
    #expect(early == nil)

    fake.releaseStops()
    await controller.waitForRetiredListeners()
    #expect(fake.process == nil)
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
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
    // The Funnel the first operation started is stopped by the second.
    #expect(fake.process == nil)
  }

  @Test func aPersistentRouteFoundLaterIsRemovedNeverTrusted() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    // As at a relaunch after a crash: the server comes up with a good token and finds the
    // route at its first check. It is removed, not trusted.
    fake.funnelPort = controller.port
    await start(controller)
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)
    #expect(controller.publicURL == nil)
    #expect(fake.calls.contains(MCPTailscaleFunnel.disableArguments))

    // Found again later, with the server off.
    controller.setEnabled(false)
    fake.funnelPort = controller.port
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(fake.funnelPort == nil)

    fake.installed = false
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    guard case .unavailable = controller.publicAccess else {
      Issue.record("Expected unavailable without the CLI")
      return
    }
  }

  @Test func funnelEndingOnItsOwnClosesPublicAccess() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    let process = try #require(fake.process)
    #expect(controller.publicAccess.isOn)
    process.end()
    await waitUntil { !controller.publicAccess.isOn }
    guard case .failed = controller.publicAccess else {
      Issue.record("Expected a failure after Funnel stopped, got \(controller.publicAccess)")
      return
    }
    #expect(controller.publicURL == nil)
  }

  @Test func quittingEndsTheFunnel() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    let process = try #require(fake.process)
    controller.endPublicAccessForQuit()
    #expect(!process.isRunning)
  }

  @Test func aNormalQuitWaitsForFunnelToEndWithTheListenerStillBound() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    let port = controller.port
    #expect(!controller.hasRunningFunnel)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.hasRunningFunnel)

    fake.holdStops()
    let quitting = try #require(controller.beginQuitShutdown())
    await waitUntil { fake.stopRequests > 0 }
    // Funnel is still ending: the app has not let go of the port.
    #expect(controller.hasRunningFunnel)
    let early = MCPRawHTTP.occupy(port: port)
    if let early { close(early) }
    #expect(early == nil)

    fake.releaseStops()
    #expect(await quitting.value)
    #expect(!controller.hasRunningFunnel)
    #expect(fake.process == nil)
    #expect(controller.status == .running(port: port))
  }

  @Test func aQuitWhileATurnOnIsUnderWayNeverLaunchesFunnel() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    // Tailscale is slow to answer, so the Turn On is still checking state at the quit.
    fake.statusDelay = 0.2
    controller.turnOnPublicAccess()
    #expect(!controller.hasRunningFunnel)
    // The quit closes Funnel first, so the start can't launch, then drains it.
    let quitting = try #require(controller.beginQuitShutdown())
    #expect(await quitting.value)
    await controller.waitForPublicAccessWork()
    #expect(!fake.calls.contains(MCPTailscaleFunnel.foregroundArguments(port: controller.port)))
    #expect(fake.process == nil)
    #expect(!controller.hasRunningFunnel)
  }

  /// Starts the server with a persistent route to its port that Tailscale won't remove yet.
  private func startWithStubbornRoute(
    _ controller: MCPServerController, fake: FakeTailscale
  ) async {
    controller.routeRetryInterval = 0.05
    await start(controller)
    fake.funnelPort = controller.port
    fake.ignoresOff = true
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
  }

  @Test func aPersistentRouteStillBeingRemovedKeepsTheListenerBound() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await startWithStubbornRoute(controller, fake: fake)
    let port = controller.port
    guard case .failed = controller.publicAccess else {
      Issue.record("Expected a failed removal, got \(controller.publicAccess)")
      return
    }

    controller.setEnabled(false)
    try await Task.sleep(nanoseconds: 300_000_000)
    // The route still points at the port, so the app keeps it while retrying the removal.
    let held = MCPRawHTTP.occupy(port: port)
    if let held { close(held) }
    #expect(held == nil)
    #expect(fake.funnelPort == port)

    fake.ignoresOff = false
    await controller.waitForRetiredListeners()
    #expect(fake.funnelPort == nil)
    var holder: Int32?
    for _ in 0..<100 {
      holder = MCPRawHTTP.occupy(port: port)
      if holder != nil { break }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    if let holder { close(holder) }
    #expect(holder != nil)
  }

  @Test func aQuitRemovesAPersistentRouteButNeverWaitsPastItsLimit() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await startWithStubbornRoute(controller, fake: fake)
    let port = controller.port

    let start = Date()
    let stuck = try #require(controller.beginQuitShutdown(limit: 0.3))
    // The route is still there: the quit is refused, promptly, instead of freeing the port.
    #expect(await stuck.value == false)
    #expect(Date().timeIntervalSince(start) < 10)
    #expect(fake.funnelPort == port)

    // Tailscale can't be read: that proves nothing, so the quit is still refused.
    fake.installed = false
    let unreadable = try #require(controller.beginQuitShutdown(limit: 0.3))
    #expect(await unreadable.value == false)

    fake.installed = true
    fake.ignoresOff = false
    let quitting = try #require(controller.beginQuitShutdown())
    #expect(await quitting.value)
    #expect(fake.funnelPort == nil)
  }

  @Test func anUnreadableTailscaleNeverReleasesAPortARouteMayStillReach() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await startWithStubbornRoute(controller, fake: fake)
    let port = controller.port

    // The CLI stops answering while the route is still configured.
    fake.installed = false
    controller.setEnabled(false)
    try await Task.sleep(nanoseconds: 300_000_000)
    let held = MCPRawHTTP.occupy(port: port)
    if let held { close(held) }
    #expect(held == nil)

    fake.installed = true
    fake.ignoresOff = false
    await controller.waitForRetiredListeners()
    #expect(fake.funnelPort == nil)
  }

  @Test func aRouteFoundByAFailedTurnOnStaysTrackedUntilRemoved() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    controller.routeRetryInterval = 0.05
    await start(controller)
    let port = controller.port
    // Added after the first check, and Tailscale won't remove it yet.
    fake.funnelPort = port
    fake.ignoresOff = true
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(!controller.publicAccess.isOn)
    #expect(fake.process == nil)

    controller.setEnabled(false)
    try await Task.sleep(nanoseconds: 300_000_000)
    let held = MCPRawHTTP.occupy(port: port)
    if let held { close(held) }
    #expect(held == nil)

    fake.ignoresOff = false
    await controller.waitForRetiredListeners()
    #expect(fake.funnelPort == nil)
  }

  @Test func aMixedRouteToThePortKeepsItAndStopsAQuit() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    controller.routeRetryInterval = 0.05
    await start(controller)
    let port = controller.port
    let token = try #require(controller.token)
    let local = MCPRawHTTP.request(
      port: port, headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(token)")],
      body: MCPTestServer.initialize
    )
    fake.mixedRoutePort = port
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    guard case .failed = controller.publicAccess else {
      Issue.record("Expected the mixed route to be reported, got \(controller.publicAccess)")
      return
    }
    // The app never runs `off` on it: that would remove the other service too.
    #expect(!fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    // A raw TCP forward carries no Funnel header, so nothing is served while the route is there.
    #expect(await MCPRawHTTP.exchange(port: port, raw: local)?.status == 503)
    fake.mixedRoutePort = nil
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(await MCPRawHTTP.exchange(port: port, raw: local)?.status == 200)
    fake.mixedRoutePort = port
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()

    let stuck = try #require(controller.beginQuitShutdown(limit: 0.3))
    #expect(await stuck.value == false)

    // Once the user removes it in Tailscale, the quit goes ahead.
    fake.mixedRoutePort = nil
    let quitting = try #require(controller.beginQuitShutdown())
    #expect(await quitting.value)
  }

  @Test func aServerRestartedAfterAnExternalRouteIsGoneServesAgain() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    controller.routeRetryInterval = 0.05
    await start(controller)
    let port = controller.port
    let token = try #require(controller.token)
    let local = MCPRawHTTP.request(
      port: port, headers: MCPTestServer.jsonHeaders + [("Authorization", "Bearer \(token)")],
      body: MCPTestServer.initialize
    )
    fake.mixedRoutePort = port
    controller.refreshPublicAccess()
    await controller.waitForPublicAccessWork()

    // Turned off and on again while the route is there: the port is held, then reused.
    controller.setEnabled(false)
    controller.setEnabled(true)
    fake.mixedRoutePort = nil
    await controller.waitForRetiredListeners()
    await waitUntil { controller.status == .running(port: port) }
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
    #expect(await MCPRawHTTP.exchange(port: port, raw: local)?.status == 200)
  }

  @Test func aRouteSetUpWhileTheServerWasOffIsFoundWhenItStartsAgain() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    #expect(controller.publicAccess == .off)
    let port = controller.port
    controller.setEnabled(false)
    await controller.waitForRetiredListeners()
    fake.funnelPort = port

    await start(controller)
    // The persistent route is never trusted: it is found and removed.
    #expect(fake.calls.contains(MCPTailscaleFunnel.disableArguments))
    #expect(fake.funnelPort == nil)
    #expect(controller.publicAccess == .off)
  }

  @Test func aQuitBeforeRouteDiscoveryFinishesIsNotAllowedSilently() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    // A status check that outlasts the quit's limit.
    fake.statusDelay = 2
    controller.refreshPublicAccess()
    let quitting = try #require(controller.beginQuitShutdown(limit: 0.2))
    #expect(await quitting.value == false)
    fake.statusDelay = 0

    // The user keeps the app running: the controls must not stay stuck on that check.
    controller.quitWasCancelled()
    await controller.waitForPublicAccessWork()
    #expect(controller.publicAccess == .off)
  }

  @Test func aQuitNeverWaitsPastItsLimit() async throws {
    let fake = FakeTailscale()
    let (controller, cleanUp) = try makeController(fake: fake)
    defer { cleanUp() }
    await start(controller)
    controller.turnOnPublicAccess()
    await controller.waitForPublicAccessWork()
    #expect(controller.hasRunningFunnel)

    // Funnel would never end on its own; the limit must end the quit's wait anyway.
    fake.holdStops()
    let safety = Task {
      try? await Task.sleep(nanoseconds: 20_000_000_000)
      fake.releaseStops()
    }
    defer { safety.cancel() }
    let start = Date()
    let quitting = try #require(controller.beginQuitShutdown(limit: 0.3))
    // The app's own Funnel was killed at the limit, and no persistent route exists.
    #expect(await quitting.value)
    #expect(Date().timeIntervalSince(start) < 10)
    #expect(fake.process == nil)
    #expect(!controller.hasRunningFunnel)
  }
}

final class MCPTestCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}

final class MCPTestFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var isSet: Bool { lock.withLock { value } }
  func set() { lock.withLock { value = true } }
}
