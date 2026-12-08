import Foundation
@testable import WonderWhisper

/// A made-up `tailscale` CLI. It answers `status --json`, `funnel status --json` and the
/// app's Funnel on/off commands from its own state, and records every call. Nothing runs and
/// no network settings change.
final class FakeTailscale: MCPProcessRunning, @unchecked Sendable {
  static let hostname = "my-mac.tail1234.ts.net"
  static let path = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

  private let lock = NSLock()
  private var _calls: [[String]] = []
  private var _funnelPort: Int?
  var installed = true
  var backendRunning = true
  var dnsName: String? = hostname + "."
  /// Whether the tailnet's policy allows Funnel for this Mac.
  var funnelAllowedInTailnet = true
  /// Something else (not the MCP server) is already served on port 443.
  var otherHandlerOn443 = false
  var enableTimesOut = false
  /// The off command is accepted but nothing changes.
  var ignoresOff = false

  var calls: [[String]] { lock.withLock { _calls } }
  var funnelPort: Int? {
    get { lock.withLock { _funnelPort } }
    set { lock.withLock { _funnelPort = newValue } }
  }

  var funnel: MCPTailscaleFunnel {
    MCPTailscaleFunnel(runner: self, isExecutable: { [self] path in
      self.installed && path == FakeTailscale.path
    })
  }

  func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async
    -> MCPProcessResult {
    lock.withLock { _calls.append(arguments) }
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
      guard arguments.starts(with: ["funnel", "--bg", "--https=443"]),
            let target = arguments.last,
            let port = Int(target.split(separator: ":").last ?? "") else {
        return MCPProcessResult(exitCode: 1, output: "unknown command")
      }
      if !funnelAllowedInTailnet {
        return MCPProcessResult(
          exitCode: 1,
          output: "Funnel is not enabled on your tailnet.\nTo enable, visit:\n\n"
            + "    https://login.tailscale.com/f/funnel?node=made-up\n",
          timedOut: enableTimesOut
        )
      }
      if enableTimesOut {
        return MCPProcessResult(exitCode: 15, output: "", timedOut: true)
      }
      funnelPort = port
      return MCPProcessResult(exitCode: 0, output: "Available on the internet:\n")
    }
  }

  private func serveConfig() -> [String: Any] {
    let key = "\(Self.hostname):443"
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
