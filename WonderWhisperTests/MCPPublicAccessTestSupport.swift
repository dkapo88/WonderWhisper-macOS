import Foundation
@testable import WonderWhisper

/// A made-up `tailscale` CLI. It answers `status --json`, `funnel status --json`, the off
/// command for persistent routes, and starts made-up foreground Funnels, all from its own
/// state, and records every call. Nothing runs and no network settings change.
final class FakeTailscale: MCPProcessRunning, @unchecked Sendable {
  static let hostname = "my-mac.tail1234.ts.net"
  static let path = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

  private let lock = NSLock()
  private var _calls: [[String]] = []
  private var _funnelPort: Int?
  private var _process: FakeFunnelProcess?
  var installed = true
  var backendRunning = true
  var dnsName: String? = hostname + "."
  /// Whether the tailnet's policy allows Funnel for this Mac.
  var funnelAllowedInTailnet = true
  /// Something else (not the MCP server) is already served on port 443.
  var otherHandlerOn443 = false
  /// A public route on 443 serves something else at `/` and this port at `/mcp`.
  var mixedRoutePort: Int?
  /// The off command is accepted but nothing changes.
  var ignoresOff = false
  /// The foreground Funnel prints nothing and keeps running.
  var startHangs = false
  /// How long each status command takes, so a start can be caught while under way.
  var statusDelay: TimeInterval = 0
  private var _stopsHeld = false
  private var _stopRequests = 0

  /// While held, a started Funnel asked to stop (not `stopNow`) keeps running until
  /// `releaseStops()`: a Funnel that is slow to end, without depending on timing.
  func holdStops() { lock.withLock { _stopsHeld = true } }
  func releaseStops() { lock.withLock { _stopsHeld = false } }
  var stopsHeld: Bool { lock.withLock { _stopsHeld } }
  /// How many times a started Funnel was asked to stop.
  var stopRequests: Int { lock.withLock { _stopRequests } }
  fileprivate func noteStopRequest() { lock.withLock { _stopRequests += 1 } }

  var calls: [[String]] { lock.withLock { _calls } }
  /// The running foreground Funnel the app started, if any.
  var process: FakeFunnelProcess? {
    lock.withLock { _process.flatMap { $0.isRunning ? $0 : nil } }
  }
  /// The persistent (`--bg`) route's port, if one exists.
  var funnelPort: Int? {
    get { lock.withLock { _funnelPort } }
    set { lock.withLock { _funnelPort = newValue } }
  }

  var funnel: MCPTailscaleFunnel {
    MCPTailscaleFunnel(runner: self, startTimeout: 0.5, isExecutable: { [self] path in
      self.installed && path == FakeTailscale.path
    })
  }

  func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async
    -> MCPProcessResult {
    lock.withLock { _calls.append(arguments) }
    if statusDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(statusDelay * 1e9)) }
    switch arguments {
    case MCPTailscaleFunnel.statusArguments:
      var object: [String: Any] = ["BackendState": backendRunning ? "Running" : "Stopped"]
      if let dnsName { object["Self"] = ["DNSName": dnsName] }
      return Self.json(object)
    case MCPTailscaleFunnel.serveStatusArguments:
      return Self.json(serveConfig())
    case MCPTailscaleFunnel.disableArguments:
      if !ignoresOff { funnelPort = nil }
      return MCPProcessResult(exitCode: 0, output: "")
    default:
      return MCPProcessResult(exitCode: 1, output: "unknown command")
    }
  }

  func launch(_ executable: URL, _ arguments: [String]) -> (any MCPRunningProcess)? {
    lock.withLock { _calls.append(arguments) }
    guard arguments.starts(with: ["funnel", "--https=443"]), arguments.count == 3 else {
      return nil
    }
    let output: String
    if !funnelAllowedInTailnet {
      output = "Funnel is not enabled on your tailnet.\nTo enable, visit:\n\n"
        + "    https://login.tailscale.com/f/funnel?node=made-up\n"
    } else if startHangs {
      output = ""
    } else {
      output = "Available on the internet:\n\nhttps://\(Self.hostname)/\n"
    }
    let process = FakeFunnelProcess(output: output, target: arguments[2], tailscale: self)
    lock.withLock { _process = process }
    return process
  }

  private func serveConfig() -> [String: Any] {
    let key = "\(Self.hostname):443"
    if let port = mixedRoutePort {
      return ["TCP": ["443": ["HTTPS": true]],
              "Web": [key: ["Handlers": ["/": ["Proxy": "http://127.0.0.1:3000"],
                                         "/mcp": ["Proxy": "http://127.0.0.1:\(port)"]]]],
              "AllowFunnel": [key: true]]
    }
    if otherHandlerOn443 {
      return ["TCP": ["443": ["HTTPS": true]],
              "Web": [key: ["Handlers": ["/": ["Proxy": "http://127.0.0.1:3000"]]]]]
    }
    guard let port = funnelPort else { return [:] }
    return ["TCP": ["443": ["HTTPS": true]],
            "Web": [key: ["Handlers": ["/": ["Proxy": "http://127.0.0.1:\(port)"]]]],
            "AllowFunnel": [key: true]]
  }

  private static func json(_ object: [String: Any]) -> MCPProcessResult {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return MCPProcessResult(exitCode: 0, output: String(decoding: data, as: UTF8.self))
  }
}

extension MCPTailscaleFunnel {
  /// A start through a fresh, open slot, for tests of the Funnel wrapper alone.
  func start(port: Int) async -> Result<MCPFunnelSession, MCPFunnelError> {
    let slot = MCPFunnelSessionSlot()
    return await start(port: port, in: slot, ticket: slot.open())
  }
}

extension MCPHTTPRequestHead {
  /// A POST to /mcp with these headers, for gate tests.
  static func post(port: Int, token: String?, isPublic: Bool = false,
                   host: String? = nil) -> MCPHTTPRequestHead {
    var headers: [(name: String, value: String)] = [(name: "Host",
                                                      value: host ?? "127.0.0.1:\(port)")]
    if let token { headers.append((name: "Authorization", value: "Bearer \(token)")) }
    if isPublic { headers.append((name: MCPRequestGate.funnelHeader, value: "?1")) }
    return MCPHTTPRequestHead(method: "POST", path: "/mcp", version: "HTTP/1.1",
                              headers: headers)
  }
}

/// A made-up foreground `tailscale funnel` process.
final class FakeFunnelProcess: MCPRunningProcess, @unchecked Sendable {
  let target: String
  private let lock = NSLock()
  private let text: String
  private var running = true
  private weak var tailscale: FakeTailscale?
  private var handler: (@Sendable () -> Void)?

  init(output: String, target: String, tailscale: FakeTailscale? = nil) {
    self.text = output
    self.target = target
    self.tailscale = tailscale
  }

  var output: String { text }
  var isRunning: Bool { lock.withLock { running } }

  func setExitHandler(_ handler: @escaping @Sendable () -> Void) {
    let now: Bool = lock.withLock {
      if !running { return true }
      self.handler = handler
      return false
    }
    if now { handler() }
  }

  func stopNow() { end() }
  /// Honours cancellation like the real process, but not the deadline, so tests that hold a
  /// stop never depend on how fast the machine runs.
  func stop(timeout: TimeInterval) async {
    tailscale?.noteStopRequest()
    while tailscale?.stopsHeld == true, !Task.isCancelled {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    end()
  }

  /// Ends the process as if Tailscale had quit.
  func end() {
    let handler: (@Sendable () -> Void)? = lock.withLock {
      guard running else { return nil }
      running = false
      defer { self.handler = nil }
      return self.handler
    }
    handler?()
  }
}
