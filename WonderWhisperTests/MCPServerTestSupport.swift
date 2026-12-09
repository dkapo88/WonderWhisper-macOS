import Darwin
import Foundation
import Testing
@testable import WonderWhisper

/// A meeting store under `$TMPDIR` with made-up meetings. Never the app's real store.
final class MCPTestMeetingStore {
  let root: URL
  let meetingsDirectory: URL

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("WW-MCP-Tests-\(UUID().uuidString)", isDirectory: true)
    meetingsDirectory = root.appendingPathComponent("Meetings", isDirectory: true)
    try FileManager.default.createDirectory(at: meetingsDirectory,
                                            withIntermediateDirectories: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  @discardableResult
  func add(_ session: MeetingSession, manualNotes: String? = nil) throws -> URL {
    let directory = meetingsDirectory.appendingPathComponent(session.id.uuidString,
                                                             isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(session).write(to: directory.appendingPathComponent("manifest.json"))
    if let manualNotes {
      try Data(manualNotes.utf8).write(to: directory.appendingPathComponent("manual-notes.md"))
    }
    return directory
  }

  /// Every file's bytes, to prove nothing was written.
  func snapshot() throws -> [String: Data] {
    var result: [String: Data] = [:]
    let enumerator = FileManager.default.enumerator(at: meetingsDirectory,
                                                    includingPropertiesForKeys: nil)
    while let url = enumerator?.nextObject() as? URL {
      var isDirectory: ObjCBool = false
      FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
      if !isDirectory.boolValue {
        result[url.path] = try Data(contentsOf: url)
      }
    }
    return result
  }

  static func token(
    _ source: MeetingAudioSource, _ start: TimeInterval, _ text: String, speaker: String? = nil
  ) -> MeetingTranscriptToken {
    MeetingTranscriptToken(source: source, startTime: start, endTime: start + 0.8, text: text,
                           speaker: speaker)
  }

  /// A made-up finished meeting.
  static func meeting(
    title: String,
    startedAt: Date,
    minutes: Double = 30,
    attendees: [String] = [],
    notes: String? = nil,
    tokens: [MeetingTranscriptToken] = [],
    status: MeetingStatus = .completed
  ) -> MeetingSession {
    MeetingSession(
      title: title,
      startedAt: startedAt,
      endedAt: startedAt.addingTimeInterval(minutes * 60),
      recordedDuration: minutes * 60,
      status: status,
      transcriptTokens: tokens,
      notesMarkdown: notes,
      attendees: attendees
    )
  }
}

/// A raw HTTP/1.1 client on a POSIX socket, so tests control every byte (Host, Origin,
/// framing) and nothing is added by URLSession.
enum MCPRawHTTP {
  struct Response {
    let status: Int
    let headers: [String: String]
    let body: Data

    var json: MCPJSON? { try? MCPJSON.parse(body) }
    var text: String { String(decoding: body, as: UTF8.self) }
  }

  static func connectSocket(port: Int, host: String = "127.0.0.1") -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    // No receive timeout: a read ends when the server closes the connection, which it always
    // does (after every response, or at its own request and connection-lifetime limits). A
    // client clock here raced the server's handler for a thread when the suite was busy.
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    inet_pton(AF_INET, host, &address.sin_addr)
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard result == 0 else {
      close(fd)
      return nil
    }
    return fd
  }

  static func canConnect(port: Int, host: String = "127.0.0.1") -> Bool {
    guard let fd = connectSocket(port: port, host: host) else { return false }
    close(fd)
    return true
  }

  static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let sent = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset),
                               buffer.count - offset, 0)
        if sent <= 0 { return false }
        offset += sent
      }
      return true
    }
  }

  /// Reads until the server closes the connection (every response closes it). Blocks the
  /// calling thread; async callers use `receiveAll`.
  static func readAll(_ fd: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      let count = recv(fd, &buffer, buffer.count, 0)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }

  static func parse(_ data: Data) -> Response? {
    guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
    var lines = head.components(separatedBy: "\r\n")
    let statusLine = lines.removeFirst().split(separator: " ")
    guard statusLine.count >= 2, let status = Int(statusLine[1]) else { return nil }
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
        .trimmingCharacters(in: .whitespaces)
    }
    return Response(status: status, headers: headers, body: Data(data[range.upperBound...]))
  }

  /// `readAll` on a thread of its own, so a test never parks a Swift concurrency thread the
  /// server's handler may need.
  static func receiveAll(_ fd: Int32) async -> Data {
    await withCheckedContinuation { continuation in
      Thread.detachNewThread { continuation.resume(returning: readAll(fd)) }
    }
  }

  /// Sends raw bytes and returns the parsed response, off the calling thread.
  static func exchange(port: Int, raw: Data) async -> Response? {
    await withCheckedContinuation { continuation in
      Thread.detachNewThread {
        guard let fd = connectSocket(port: port) else {
          continuation.resume(returning: nil)
          return
        }
        defer { close(fd) }
        _ = sendAll(fd, raw)
        continuation.resume(returning: parse(readAll(fd)))
      }
    }
  }

  static func request(
    method: String = "POST",
    path: String = "/mcp",
    port: Int,
    host: String? = nil,
    headers: [(String, String)] = [],
    body: String = ""
  ) -> Data {
    var text = "\(method) \(path) HTTP/1.1\r\n"
    text += "Host: \(host ?? "127.0.0.1:\(port)")\r\n"
    for (name, value) in headers {
      text += "\(name): \(value)\r\n"
    }
    if method == "POST" || !body.isEmpty {
      text += "Content-Length: \(Data(body.utf8).count)\r\n"
    }
    text += "\r\n"
    return Data(text.utf8) + Data(body.utf8)
  }

  /// A port nothing is listening on right now.
  static func freePort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    _ = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(fd, $0, &length)
      }
    }
    return Int(UInt16(bigEndian: bound.sin_port))
  }

  /// A listening socket that holds a port, to test "port in use".
  static func occupy(port: Int) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0, listen(fd, 4) == 0 else {
      close(fd)
      return nil
    }
    return fd
  }

  /// Holds a port the system picks, with no gap in which another socket could take it.
  static func occupyFreePort() -> (port: Int, socket: Int32)? {
    guard let fd = occupy(port: 0) else { return nil }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(fd, $0, &length)
      }
    }
    return (Int(UInt16(bigEndian: bound.sin_port)), fd)
  }

  /// This Mac's first IPv4 address that is not loopback, if any.
  static func nonLoopbackIPv4() -> String? {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
    defer { freeifaddrs(pointer) }
    var current: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = current {
      defer { current = entry.pointee.ifa_next }
      guard let address = entry.pointee.ifa_addr,
            address.pointee.sa_family == sa_family_t(AF_INET),
            (entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
            (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                        socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
      return String(cString: host)
    }
    return nil
  }
}

/// A running MCP server on an ephemeral 127.0.0.1 port for one test.
final class MCPTestServer {
  static let token = "wwmcp_test-token-0123456789abcdefghijklmnopqrstuv"

  let server: MCPHTTPServer
  let gate: MCPRequestGate
  let authenticator: MCPBearerTokenAuthenticator
  let port: Int

  init(
    store: MCPTestMeetingStore? = nil,
    limits: MCPServerLimits = .standard,
    tailscaleHostname: String? = nil,
    limiter: MCPFailedAuthLimiter = MCPFailedAuthLimiter(),
    publicLimiter: MCPFailedAuthLimiter = .publicLimiter(),
    publicRateLimiter: MCPRequestRateLimiter = .publicLimiter(),
    accessLog: MCPAccessLog? = nil,
    handler: (any MCPRequestHandling)? = nil
  ) async throws {
    authenticator = MCPBearerTokenAuthenticator(token: Self.token)
    // The host policy needs the port, which is only known once the listener is up.
    gate = MCPRequestGate(policy: MCPHostPolicy(port: 0, tailscaleHostname: tailscaleHostname),
                          authenticator: authenticator, limiter: limiter,
                          publicLimiter: publicLimiter, publicRateLimiter: publicRateLimiter)
    let directory = store?.meetingsDirectory ?? FileManager.default.temporaryDirectory
      .appendingPathComponent("WW-MCP-Empty-\(UUID().uuidString)")
    let resolvedHandler = handler ?? MCPProtocolHandler(
      tools: MCPMeetingTools(reader: MCPMeetingReader(rootDirectory: directory),
                             timeZone: TimeZone(identifier: "UTC")!)
    )
    // Wait for the listener to report it is up (or failed), not for a fixed time.
    let started = MCPTestServerStart()
    server = MCPHTTPServer(port: 0, limits: limits, gate: gate, handler: resolvedHandler,
                           accessLog: accessLog, onStateChange: { started.update($0) })
    server.start()
    let state = await started.settled()
    guard case let .running(value) = state else {
      throw MCPTestServerStart.Failure(state: state)
    }
    let port = Int(value)
    self.port = port
    gate.hostPolicy = MCPHostPolicy(port: port, tailscaleHostname: tailscaleHostname)
  }

  deinit {
    server.stop()
  }

  static let jsonHeaders: [(String, String)] = [
    ("Content-Type", "application/json"),
    ("Accept", "application/json, text/event-stream")
  ]

  func post(
    _ body: String,
    token: String? = MCPTestServer.token,
    headers: [(String, String)] = [],
    host: String? = nil
  ) async -> MCPRawHTTP.Response? {
    var all = Self.jsonHeaders + headers
    if let token { all.append(("Authorization", "Bearer \(token)")) }
    return await MCPRawHTTP.exchange(
      port: port,
      raw: MCPRawHTTP.request(port: port, host: host, headers: all, body: body)
    )
  }

  /// A legacy (initialize-era) tools/call.
  func callTool(
    _ name: String, _ arguments: String = "{}", token: String? = MCPTestServer.token
  ) async -> MCPRawHTTP.Response? {
    await post(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#,
               token: token, headers: [("MCP-Protocol-Version", "2025-11-25")])
  }

  static let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
}

/// Hands the server's first settled state (running or failed) to one waiting test.
final class MCPTestServerStart: @unchecked Sendable {
  struct Failure: Error, CustomStringConvertible {
    let state: MCPHTTPServer.State
    var description: String { "MCP test server did not start: \(state)" }
  }

  private let lock = NSLock()
  private var state: MCPHTTPServer.State?
  private var waiter: CheckedContinuation<MCPHTTPServer.State, Never>?

  func update(_ newState: MCPHTTPServer.State) {
    switch newState {
    case .running, .failed:
      break
    case .stopped, .starting:
      return
    }
    let waiting: CheckedContinuation<MCPHTTPServer.State, Never>? = lock.withLock {
      guard state == nil else { return nil }
      state = newState
      defer { waiter = nil }
      return waiter
    }
    waiting?.resume(returning: newState)
  }

  func settled() async -> MCPHTTPServer.State {
    await withCheckedContinuation { continuation in
      let ready: MCPHTTPServer.State? = lock.withLock {
        if let state { return state }
        waiter = continuation
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}

extension MCPRawHTTP.Response {
  var structured: MCPJSON? { json?["result"]?["structuredContent"] }
  var toolText: String? { json?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue }
  var isToolError: Bool { json?["result"]?["isError"]?.boolValue == true }
}
