import Foundation

/// One request to the MCP server as Settings shows it. It holds no secrets and no request data:
/// no token, header value, address, tool argument or search query. Methods and tool names are
/// kept only when they are ones the server knows, so a client cannot write its own text here.
struct MCPAccessLogEntry: Identifiable, Equatable, Sendable {
  let id: Int
  /// When the request (or, for repeats, the latest of them) came in.
  var date: Date
  let isPublic: Bool
  /// `GET`, `POST`, `DELETE` and so on, or `other`.
  let httpMethod: String
  /// A known JSON-RPC method (`tools/call`, `initialize`), or nil when none was read.
  let rpcMethod: String?
  /// A known tool name for `tools/call`, or nil.
  let tool: String?
  let status: Int
  let outcome: MCPAccessOutcome
  /// How many identical refused requests in a row this entry stands for.
  var repeats = 1

  /// Whether `other` is the same kind of refused request, to fold into this entry.
  func isRepeat(of other: MCPAccessLogEntry) -> Bool {
    outcome != .allowed && outcome == other.outcome && status == other.status
      && isPublic == other.isPublic && httpMethod == other.httpMethod
      && rpcMethod == other.rpcMethod && tool == other.tool
  }

  /// "tools/call list_meetings", "initialize" or "POST".
  var summary: String {
    if let rpcMethod {
      return tool.map { "\(rpcMethod) \($0)" } ?? rpcMethod
    }
    return httpMethod
  }
}

/// The last requests to the MCP server, newest first, in memory only (never written to disk)
/// and capped so a flood of requests cannot grow it. Identical refused requests in a row fold
/// into one entry with a count, so a flood of bad requests can't push out the rest.
///
/// Observers are told only that something changed, at most once until they read it with
/// `takeChanges()`, so a flood never queues more than one update.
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
  private var changePending = false
  private let now: @Sendable () -> Date
  private let onChange: @Sendable () -> Void

  init(
    capacity: Int = defaultCapacity,
    now: @escaping @Sendable () -> Date = { Date() },
    onChange: @escaping @Sendable () -> Void = {}
  ) {
    self.capacity = max(1, capacity)
    self.now = now
    self.onChange = onChange
  }

  /// Newest first.
  var entries: [MCPAccessLogEntry] {
    lock.withLock { storage }
  }

  /// The entries, newest first, and lets the next change notify again.
  func takeChanges() -> [MCPAccessLogEntry] {
    lock.withLock {
      changePending = false
      return storage
    }
  }

  func record(
    head: MCPHTTPRequestHead?, body: Data?, status: Int, outcome: MCPAccessOutcome,
    isPublic: Bool
  ) {
    let names = body.map(Self.methodAndTool) ?? (nil, nil)
    let method = head.map { Self.knownHTTPMethods.contains($0.method) ? $0.method : "other" }
    let notify: Bool = lock.withLock {
      let entry = MCPAccessLogEntry(
        id: nextID, date: now(), isPublic: isPublic, httpMethod: method ?? "other",
        rpcMethod: names.0, tool: names.1, status: status, outcome: outcome
      )
      if let newest = storage.first, newest.isRepeat(of: entry) {
        storage[0].repeats += 1
        storage[0].date = entry.date
      } else {
        nextID += 1
        storage.insert(entry, at: 0)
        if storage.count > capacity { storage.removeLast(storage.count - capacity) }
      }
      return markChanged()
    }
    if notify { onChange() }
  }

  func clear() {
    let notify: Bool = lock.withLock {
      storage.removeAll()
      return markChanged()
    }
    if notify { onChange() }
  }

  /// Called with the lock held. True when observers have not been told yet.
  private func markChanged() -> Bool {
    defer { changePending = true }
    return !changePending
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
