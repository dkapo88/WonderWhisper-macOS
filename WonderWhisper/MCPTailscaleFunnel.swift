import Foundation

/// What running a command produced.
struct MCPProcessResult: Equatable, Sendable {
  var exitCode: Int32
  var output: String
  var timedOut = false
  var launchFailed = false

  static func launchFailure() -> MCPProcessResult {
    MCPProcessResult(exitCode: -1, output: "", launchFailed: true)
  }
}

/// Runs a program with arguments. The app uses `MCPSystemProcessRunner`; tests use a fake, so
/// they never run `tailscale` or change any network settings.
protocol MCPProcessRunning: Sendable {
  /// Runs a short command to completion, with no shell.
  func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async
    -> MCPProcessResult
  /// Starts a long-running program that ends when this app ends, or nil when it can't start.
  func launch(_ executable: URL, _ arguments: [String]) -> (any MCPRunningProcess)?
}

/// `Process` with arguments passed directly (no shell), output captured and a hard timeout.
struct MCPSystemProcessRunner: MCPProcessRunning {
  static let maximumOutputBytes = 256 * 1024

  func launch(_ executable: URL, _ arguments: [String]) -> (any MCPRunningProcess)? {
    MCPWatchedProcess(executable: executable, arguments: arguments)
  }

  func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async
    -> MCPProcessResult {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(returning: Self.runBlocking(executable, arguments, timeout: timeout))
      }
    }
  }

  private static func runBlocking(
    _ executable: URL, _ arguments: [String], timeout: TimeInterval
  ) -> MCPProcessResult {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    do {
      try process.run()
    } catch {
      return .launchFailure()
    }
    // Read while it runs so a full pipe cannot block the child.
    let collected = OutputCollector()
    let reader = DispatchQueue(label: "WonderWhisper.MCPProcessOutput")
    reader.async {
      collected.consume(pipe.fileHandleForReading, limit: maximumOutputBytes)
    }
    var timedOut = false
    if finished.wait(timeout: .now() + timeout) == .timedOut {
      timedOut = true
      process.terminate()
      if finished.wait(timeout: .now() + 2) == .timedOut {
        kill(process.processIdentifier, SIGKILL)
        finished.wait()
      }
    }
    reader.sync {}
    return MCPProcessResult(exitCode: process.terminationStatus, output: collected.text,
                            timedOut: timedOut)
  }

  private final class OutputCollector: @unchecked Sendable {
    private var data = Data()

    func consume(_ handle: FileHandle, limit: Int) {
      while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        if data.count < limit { data.append(chunk.prefix(limit - data.count)) }
      }
    }

    var text: String { String(decoding: data, as: UTF8.self) }
  }
}

/// Where Funnel stands for this Mac and the MCP port.
enum MCPFunnelState: Equatable, Sendable {
  /// The `tailscale` command isn't installed, Tailscale isn't running or not signed in.
  case unavailable(String)
  /// Funnel does not serve the MCP server. `hostname` is this Mac's tailnet name when known.
  case off(hostname: String?)
  /// A persistent (`--bg`) Funnel route publishes `https://<hostname>` to the MCP port. The app
  /// never makes these and never trusts one: it outlives the app, so after a quit or crash
  /// another program could take the port and receive what agents send.
  case on(hostname: String)
  /// Port 443 on this Mac's tailnet name already serves something else, which the app leaves
  /// alone.
  case conflict(hostname: String)
  /// A public Funnel route the app can't remove forwards to the MCP port: one shared with other
  /// services (removing it would remove those too), or another process's foreground Funnel
  /// (only that process can end it). The app leaves it, but treats the port as reachable.
  case external(hostname: String)
}

enum MCPFunnelError: Error, Equatable, Sendable {
  case unavailable(String)
  /// Funnel is not allowed for this tailnet or this Mac (an admin has to turn it on).
  case notEnabled
  case conflict(hostname: String)
  case external(hostname: String)
  case commandFailed(String)
  case notConfirmed
  /// The listener went away (or public access was turned off) before Funnel launched.
  case cancelled

  var message: String {
    switch self {
    case let .unavailable(reason):
      return reason
    case .notEnabled:
      return "Funnel isn't turned on for your tailnet. Allow it in the Tailscale admin "
        + "console (Access controls › Funnel), then try again."
    case let .conflict(hostname):
      return "https://\(hostname) already serves something else. Turn that off in Tailscale "
        + "first; WonderWhisper won't replace it."
    case let .external(hostname):
      return "A Funnel route WonderWhisper didn't create on https://\(hostname) forwards to the "
        + "MCP server (shared with other services, or another running `tailscale funnel`). "
        + "Remove it in Tailscale (see `tailscale funnel status`); WonderWhisper keeps the port "
        + "but refuses every MCP request meanwhile."
    case let .commandFailed(detail):
      return detail.isEmpty ? "The tailscale command failed." : detail
    case .notConfirmed:
      return "Tailscale didn't confirm the change. Check `tailscale funnel status`."
    case .cancelled:
      return "Public access was turned off before Funnel started."
    }
  }
}

/// Publishes the MCP server with Tailscale Funnel: `https://<this Mac's tailnet name>` (port 443,
/// the only port cloud agents accept) forwards to `http://127.0.0.1:<port>`. The server itself
/// keeps listening on 127.0.0.1 only; Tailscale does the public HTTPS.
///
/// Funnel runs in the foreground, as a child of the app under `MCPWatchedProcess`. Tailscale
/// drops a foreground route as soon as that process ends. The app keeps its listener bound
/// until Funnel has ended (also on a normal quit); after a crash the watchdog ends Funnel on a
/// best-effort basis, seconds at most after the listener goes. Persistent (`--bg`)
/// routes to the MCP port are only ever removed. Nothing else in the serve config is touched.
struct MCPTailscaleFunnel: Sendable {
  /// Where the Tailscale CLI is on a Mac: the app's bundled CLI, then Homebrew and manual
  /// installs.
  static let candidatePaths = [
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    "/opt/homebrew/bin/tailscale",
    "/usr/local/bin/tailscale"
  ]
  static let httpsPort = 443
  static let commandTimeout: TimeInterval = 20

  let runner: any MCPProcessRunning
  let isExecutable: @Sendable (String) -> Bool
  /// How long a foreground Funnel has to report it is up.
  let startTimeout: TimeInterval

  init(
    runner: any MCPProcessRunning = MCPSystemProcessRunner(),
    startTimeout: TimeInterval = commandTimeout,
    isExecutable: @escaping @Sendable (String) -> Bool = {
      FileManager.default.isExecutableFile(atPath: $0)
    }
  ) {
    self.runner = runner
    self.startTimeout = startTimeout
    self.isExecutable = isExecutable
  }

  /// A Funnel that never finds Tailscale, for the test runner's shared controller.
  static let disabled = MCPTailscaleFunnel(isExecutable: { _ in false })

  var executable: URL? {
    Self.candidatePaths.first(where: isExecutable).map { URL(fileURLWithPath: $0) }
  }

  /// The local address Funnel forwards to. Always the loopback address the server binds.
  static func proxyTarget(port: Int) -> String {
    "http://\(MCPHTTPServer.bindHost):\(port)"
  }

  /// Foreground Funnel: no `--bg`, so the route lasts only as long as the process.
  static func foregroundArguments(port: Int) -> [String] {
    ["funnel", "--https=\(httpsPort)", proxyTarget(port: port)]
  }

  /// `--yes` skips Tailscale's prompt when several handlers are removed; the app only removes
  /// a route whose handlers all point at the MCP port.
  static let disableArguments = ["funnel", "--https=\(httpsPort)", "--yes", "off"]
  static let statusArguments = ["status", "--json"]
  static let serveStatusArguments = ["funnel", "status", "--json"]

  // MARK: - Commands

  func status(port: Int) async -> MCPFunnelState {
    switch await readState(port: port) {
    case let .success(state): return state
    case let .failure(error): return .unavailable(error.message)
    }
  }

  /// Starts a foreground Funnel for the MCP port and waits until Tailscale says it is public.
  /// A persistent route to the port is removed first; one for something else is a conflict.
  /// The Funnel process is launched through `slot`, and only while `ticket` is still open: once
  /// the listener goes away the slot is closed, so a start already under way never publishes
  /// the port afterwards.
  /// Any persistent route it finds is recorded in `routes` before removal is tried, and
  /// cleared only once the removal is confirmed.
  func start(
    port: Int, in slot: MCPFunnelSessionSlot, ticket: Int, routes: MCPFunnelRouteTracker? = nil
  ) async -> Result<MCPFunnelSession, MCPFunnelError> {
    let found = await readState(port: port)
    if case let .success(state) = found { routes?.note(state, port: port) }
    switch found {
    case let .success(.unavailable(reason)):
      return .failure(.unavailable(reason))
    case let .success(.conflict(hostname)):
      return .failure(.conflict(hostname: hostname))
    case let .success(.external(hostname)):
      return .failure(.external(hostname: hostname))
    case .success(.on):
      let removal = await disable(port: port)
      routes?.note(removal: removal, port: port)
      if case let .failure(error) = removal { return .failure(error) }
    case .success(.off):
      break
    case let .failure(error):
      return .failure(error)
    }
    guard case let .success(.off(hostname)) = await readState(port: port),
          let hostname else {
      return .failure(.notConfirmed)
    }
    guard let executable else { return .failure(.unavailable(Self.notInstalled)) }
    let launched = slot.launch(ticket: ticket) {
      runner.launch(executable, Self.foregroundArguments(port: port))
        .map { MCPFunnelSession(hostname: hostname, process: $0) }
    }
    let session: MCPFunnelSession
    switch launched {
    case .closed:
      return .failure(.cancelled)
    case .failed:
      return .failure(.unavailable("Couldn't run the tailscale command."))
    case let .launched(started):
      session = started
    }
    let deadline = Date().addingTimeInterval(startTimeout)
    while true {
      let output = session.output
      if Self.isNotEnabled(output) {
        await Self.discard(session, from: slot)
        return .failure(.notEnabled)
      }
      if output.lowercased().contains("available on the internet") {
        return .success(session)
      }
      if !session.isRunning {
        _ = slot.take(ifCurrent: session)
        return .failure(Self.failure(of: MCPProcessResult(exitCode: 1, output: output))
          ?? .commandFailed("Tailscale Funnel stopped."))
      }
      if Date().isOnOrAfter(deadline) {
        await Self.discard(session, from: slot)
        return .failure(.commandFailed("Tailscale Funnel didn't start in time."))
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
  }

  private static func discard(_ session: MCPFunnelSession, from slot: MCPFunnelSessionSlot) async {
    _ = slot.take(ifCurrent: session)
    await session.stop()
  }

  /// Removes a persistent Funnel route to the MCP port. Does nothing when none exists, so a
  /// route the user set up for something else is never removed. When Tailscale's state can't
  /// be read, it fails rather than claim the route is gone.
  func disable(port: Int) async -> Result<Void, MCPFunnelError> {
    var found = await readState(port: port)
    // The app's own foreground route can outlive its process for a moment.
    for _ in 0..<4 {
      guard case .success(.external) = found else { break }
      try? await Task.sleep(nanoseconds: 500_000_000)
      found = await readState(port: port)
    }
    switch found {
    case .success(.on):
      break
    case .success(.off), .success(.conflict):
      return .success(())
    case let .success(.external(hostname)):
      return .failure(.external(hostname: hostname))
    case let .success(.unavailable(reason)):
      return .failure(.unavailable(reason))
    case let .failure(error):
      return .failure(error)
    }
    guard let executable else { return .failure(.unavailable(Self.notInstalled)) }
    let result = await runner.run(executable, Self.disableArguments,
                                  timeout: Self.commandTimeout)
    if let error = Self.failure(of: result) { return .failure(error) }
    switch await readState(port: port) {
    case .success(.off), .success(.conflict):
      return .success(())
    default:
      return .failure(.notConfirmed)
    }
  }

  // MARK: - Reading state

  static let notInstalled = "Tailscale isn't installed. Install it from tailscale.com and "
    + "sign in."

  private func readState(port: Int) async -> Result<MCPFunnelState, MCPFunnelError> {
    guard let executable else { return .success(.unavailable(Self.notInstalled)) }
    let status = await runner.run(executable, Self.statusArguments, timeout: Self.commandTimeout)
    guard !status.launchFailed, !status.timedOut else {
      return .success(.unavailable("Couldn't run the tailscale command."))
    }
    let node = Self.parseNode(status.output)
    guard let node, node.running else {
      return .success(.unavailable("Tailscale isn't connected. Open Tailscale and sign in."))
    }
    guard let hostname = node.hostname else {
      return .success(.unavailable("Tailscale didn't report this Mac's tailnet name. Turn "
        + "on MagicDNS in the Tailscale admin console."))
    }
    let serve = await runner.run(executable, Self.serveStatusArguments,
                                 timeout: Self.commandTimeout)
    if let error = Self.failure(of: serve) { return .failure(error) }
    return .success(Self.state(serveConfig: serve.output, hostname: hostname, port: port))
  }

  /// The parts of `tailscale status --json` the app needs: whether Tailscale is running and
  /// this Mac's tailnet name without the trailing dot.
  static func parseNode(_ output: String) -> (running: Bool, hostname: String?)? {
    guard let object = jsonObject(output) else { return nil }
    let running = object["BackendState"] as? String == "Running"
    let dnsName = (object["Self"] as? [String: Any])?["DNSName"] as? String
    return (running, dnsName.flatMap(MCPHostPolicy.normalizedHostname))
  }

  /// Funnel's state for `hostname:443` from `tailscale funnel status --json`: on when Funnel is
  /// allowed there and `/` proxies to the MCP server, a conflict when that address serves
  /// anything else, off otherwise.
  static func state(serveConfig output: String, hostname: String, port: Int) -> MCPFunnelState {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    // An empty serve config prints `{}` or nothing.
    guard !trimmed.isEmpty, let config = jsonObject(trimmed) else {
      return .off(hostname: hostname)
    }
    let key = "\(hostname):\(httpsPort)"
    let web = (config["Web"] as? [String: Any]).flatMap { entry(in: $0, key: key) }
    let handlers = (web as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
    let tcp = (config["TCP"] as? [String: Any])?[String(httpsPort)] as? [String: Any]
    let funnelAllowed = (config["AllowFunnel"] as? [String: Any])
      .flatMap { entry(in: $0, key: key) } as? Bool ?? false
    let proxies = handlers.values.map { ($0 as? [String: Any])?["Proxy"] as? String }
    let ours = !proxies.isEmpty && tcp?["TCPForward"] == nil
      && proxies.allSatisfy { pointsAtPort($0, port: port) }
    // Every other public entry is scanned before the route is called removable or off: one
    // the app can't remove keeps the port reachable. Routes of foreground Funnels (another
    // `tailscale funnel` process, or the app's own while it runs) are kept under `Foreground`,
    // one config per session.
    var others = config
    if ours, var webEntries = config["Web"] as? [String: Any] {
      webEntries = webEntries.filter { $0.key.lowercased() != key }
      others["Web"] = webEntries
    }
    let foreground = (config["Foreground"] as? [String: Any] ?? [:]).values
      .compactMap { $0 as? [String: Any] }
    if publicRouteReachesPort(others, port: port)
        || foreground.contains(where: { publicRouteReachesPort($0, port: port) }) {
      return .external(hostname: hostname)
    }
    if ours {
      return funnelAllowed ? .on(hostname: hostname) : .off(hostname: hostname)
    }
    if !handlers.isEmpty || tcp?["TCPForward"] != nil {
      return .conflict(hostname: hostname)
    }
    return .off(hostname: hostname)
  }

  /// Whether any Funnel-enabled entry, on any host and port, forwards to the MCP port: a web
  /// handler (whatever its path) or a TCP forward.
  static func publicRouteReachesPort(_ config: [String: Any], port: Int) -> Bool {
    let allowed = (config["AllowFunnel"] as? [String: Any] ?? [:])
      .filter { $0.value as? Bool == true }.keys.map { $0.lowercased() }
    guard !allowed.isEmpty else { return false }
    let web = config["Web"] as? [String: Any] ?? [:]
    for (key, value) in web where allowed.contains(key.lowercased()) {
      let handlers = (value as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
      if handlers.values.contains(where: {
        pointsAtPort(($0 as? [String: Any])?["Proxy"] as? String, port: port)
      }) { return true }
    }
    let allowedPorts = Set(allowed.compactMap { $0.split(separator: ":").last.map(String.init) })
    let tcp = config["TCP"] as? [String: Any] ?? [:]
    return tcp.contains { entry in
      allowedPorts.contains(entry.key)
        && pointsAtPort((entry.value as? [String: Any])?["TCPForward"] as? String, port: port)
    }
  }

  /// Whether a proxy or forward target is this Mac's loopback at the MCP port, with or without
  /// a scheme or path.
  static func pointsAtPort(_ target: String?, port: Int) -> Bool {
    guard var value = target?.lowercased(), !value.isEmpty else { return false }
    if !value.contains("://") { value = "tcp://" + value }
    guard let url = URL(string: value), let host = url.host else { return false }
    return url.port == port && ["127.0.0.1", "localhost", "::1"].contains(host)
  }

  private static func entry(in dictionary: [String: Any], key: String) -> Any? {
    dictionary.first { $0.key.lowercased() == key }?.value
  }

  private static func jsonObject(_ output: String) -> [String: Any]? {
    // Some versions print a notice before the JSON; read from the first brace.
    guard let start = output.firstIndex(of: "{") else { return nil }
    let data = Data(output[start...].utf8)
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func isNotEnabled(_ output: String) -> Bool {
    let lowered = output.lowercased()
    return lowered.contains("funnel is not enabled") || lowered.contains("funnel not available")
      || lowered.contains("login.tailscale.com/f/funnel")
  }

  /// Nil for success, else what went wrong. Output is shortened and never logged.
  static func failure(of result: MCPProcessResult) -> MCPFunnelError? {
    if result.launchFailed { return .unavailable("Couldn't run the tailscale command.") }
    if isNotEnabled(result.output) { return .notEnabled }
    if result.timedOut {
      return .commandFailed("The tailscale command didn't finish in time.")
    }
    guard result.exitCode != 0 else { return nil }
    let firstLine = result.output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    return .commandFailed(String(firstLine.prefix(200)))
  }
}

/// A foreground Funnel the app started. Public while its process runs.
final class MCPFunnelSession: @unchecked Sendable {
  let hostname: String
  private let process: any MCPRunningProcess

  init(hostname: String, process: any MCPRunningProcess) {
    self.hostname = hostname
    self.process = process
  }

  var isRunning: Bool { process.isRunning }

  var output: String { process.output }

  func onExit(_ handler: @escaping @Sendable () -> Void) {
    process.setExitHandler(handler)
  }

  /// Ends the Funnel and waits for it (see `MCPRunningProcess.stop(timeout:)`).
  func stop(timeout: TimeInterval = MCPFunnelSession.stopTimeout) async {
    await process.stop(timeout: timeout)
  }

  /// Longer than the watchdog's own 3-second escalation, so this normally just waits for it.
  static let stopTimeout: TimeInterval = 5

  /// For app termination: closes the watchdog's pipe so Tailscale drops the route.
  func stopNow() {
    process.stopNow()
  }
}
