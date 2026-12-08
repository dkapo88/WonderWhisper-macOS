import Foundation

/// One request to the MCP server as Settings shows it. It holds no secrets and no request data:
/// no token, header value, address, tool argument or search query. Methods and tool names are
/// kept only when they are ones the server knows, so a client cannot write its own text here.
struct MCPAccessLogEntry: Identifiable, Equatable, Sendable {
  let id: Int
  let date: Date
  let isPublic: Bool
  /// `GET`, `POST`, `DELETE` and so on, or `other`.
  let httpMethod: String
  /// A known JSON-RPC method (`tools/call`, `initialize`), or nil when none was read.
  let rpcMethod: String?
  /// A known tool name for `tools/call`, or nil.
  let tool: String?
  let status: Int
  let outcome: MCPAccessOutcome

  /// "tools/call list_meetings", "initialize" or "POST".
  var summary: String {
    if let rpcMethod {
      return tool.map { "\(rpcMethod) \($0)" } ?? rpcMethod
    }
    return httpMethod
  }
}

/// The last requests to the MCP server, newest first, in memory only (never written to disk)
/// and capped so a flood of requests cannot grow it.
final class MCPAccessLog: @unchecked Sendable {
  static let defaultCapacity = 200

  static let knownHTTPMethods: Set<String> = [
    "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"
  ]
  static let knownRPCMethods: Set<String> = [
    "initialize", "notifications/initialized", "ping", "tools/list", "tools/call",
    "server/discover"
  ]

  let capacity: Int
  private let lock = NSLock()
  private var storage: [MCPAccessLogEntry] = []
  private var nextID = 0
  private let now: @Sendable () -> Date
  private let onChange: @Sendable ([MCPAccessLogEntry]) -> Void

  init(
    capacity: Int = defaultCapacity,
    now: @escaping @Sendable () -> Date = { Date() },
    onChange: @escaping @Sendable ([MCPAccessLogEntry]) -> Void = { _ in }
  ) {
    self.capacity = max(1, capacity)
    self.now = now
    self.onChange = onChange
  }

  /// Newest first.
  var entries: [MCPAccessLogEntry] {
    lock.withLock { storage }
  }

  func record(
    head: MCPHTTPRequestHead?, body: Data?, status: Int, outcome: MCPAccessOutcome,
    isPublic: Bool
  ) {
    let names = body.map(Self.methodAndTool) ?? (nil, nil)
    let method = head.map { Self.knownHTTPMethods.contains($0.method) ? $0.method : "other" }
    // `onChange` runs under the lock so observers get snapshots in order. It must not block.
    lock.withLock {
      let entry = MCPAccessLogEntry(
        id: nextID, date: now(), isPublic: isPublic, httpMethod: method ?? "other",
        rpcMethod: names.0, tool: names.1, status: status, outcome: outcome
      )
      nextID += 1
      storage.insert(entry, at: 0)
      if storage.count > capacity { storage.removeLast(storage.count - capacity) }
      onChange(storage)
    }
  }

  func clear() {
    lock.withLock {
      storage.removeAll()
      onChange([])
    }
  }

  /// The JSON-RPC method and, for `tools/call`, the tool name, when both are known names.
  static func methodAndTool(_ body: Data) -> (String?, String?) {
    guard !body.isEmpty, let message = try? MCPJSON.parse(body),
          let method = message["method"]?.stringValue else { return (nil, nil) }
    guard knownRPCMethods.contains(method) else { return ("other", nil) }
    guard method == "tools/call" else { return (method, nil) }
    let tool = message["params"]?["name"]?.stringValue
    return (method, tool.map { MCPMeetingTools.names.contains($0) ? $0 : "other" })
  }
}
