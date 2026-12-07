import Foundation

/// Hard limits that keep one client from holding or exhausting the MCP server.
struct MCPServerLimits: Equatable, Sendable {
  /// Request line plus headers.
  var maximumHeaderBytes = 16 * 1024
  var maximumHeaderCount = 64
  /// Decoded request body. MCP requests here are a few hundred bytes.
  var maximumBodyBytes = 64 * 1024
  /// Open connections at once; more are closed straight away.
  var maximumConnections = 16
  /// The request line and headers must arrive within this time.
  var headerTimeout: TimeInterval = 10
  /// The whole request, body included, must arrive within this time.
  var requestTimeout: TimeInterval = 30
  /// A connection is closed after this time whatever it is doing.
  var connectionLifetime: TimeInterval = 60

  static let standard = MCPServerLimits()
}

/// The request line and headers of one HTTP/1.1 request.
struct MCPHTTPRequestHead: Sendable, Equatable {
  let method: String
  /// The path without the query string.
  let path: String
  let version: String
  let headers: [(name: String, value: String)]

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.method == rhs.method && lhs.path == rhs.path && lhs.version == rhs.version
      && lhs.headers.map(\.name) == rhs.headers.map(\.name)
      && lhs.headers.map(\.value) == rhs.headers.map(\.value)
  }

  /// The first value of a header, compared case-insensitively.
  func header(_ name: String) -> String? {
    headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
  }

  func headerValues(_ name: String) -> [String] {
    headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
  }

  var expectsContinue: Bool {
    header("Expect")?.lowercased() == "100-continue"
  }
}

struct MCPHTTPRequest: Sendable {
  let head: MCPHTTPRequestHead
  let body: Data
}

struct MCPHTTPResponse: Sendable, Equatable {
  var status: Int
  var headers: [(name: String, value: String)]
  var body: Data

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.status == rhs.status && lhs.body == rhs.body
      && lhs.headers.map(\.name) == rhs.headers.map(\.name)
      && lhs.headers.map(\.value) == rhs.headers.map(\.value)
  }

  init(status: Int, headers: [(name: String, value: String)] = [], body: Data = Data()) {
    self.status = status
    self.headers = headers
    self.body = body
  }

  static func json(
    _ status: Int, _ value: MCPJSON, headers: [(name: String, value: String)] = []
  ) -> MCPHTTPResponse {
    MCPHTTPResponse(
      status: status,
      headers: [("Content-Type", "application/json")] + headers,
      body: value.data
    )
  }

  /// A JSON-RPC error with no id, for failures before a request could be read.
  static func error(
    _ status: Int, code: Int64, message: String, headers: [(name: String, value: String)] = []
  ) -> MCPHTTPResponse {
    json(status, [
      "jsonrpc": "2.0",
      "id": .null,
      "error": ["code": .int(code), "message": .string(message)]
    ], headers: headers)
  }

  func header(_ name: String) -> String? {
    headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
  }

  /// The bytes on the wire. Every response closes the connection.
  var serialized: Data {
    var head = "HTTP/1.1 \(status) \(Self.reason(for: status))\r\n"
    for (name, value) in headers {
      head += "\(name): \(value)\r\n"
    }
    head += "Content-Length: \(body.count)\r\n"
    head += "Cache-Control: no-store\r\n"
    head += "X-Content-Type-Options: nosniff\r\n"
    head += "Connection: close\r\n\r\n"
    var data = Data(head.utf8)
    data.append(body)
    return data
  }

  static func reason(for status: Int) -> String {
    switch status {
    case 100: return "Continue"
    case 200: return "OK"
    case 202: return "Accepted"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 406: return "Not Acceptable"
    case 408: return "Request Timeout"
    case 411: return "Length Required"
    case 413: return "Content Too Large"
    case 415: return "Unsupported Media Type"
    case 429: return "Too Many Requests"
    case 431: return "Request Header Fields Too Large"
    case 500: return "Internal Server Error"
    case 501: return "Not Implemented"
    case 503: return "Service Unavailable"
    case 505: return "HTTP Version Not Supported"
    default: return "Status"
    }
  }

  static let continueBytes = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
}

/// Reads one HTTP/1.1 request from bytes as they arrive. The head is available before the body
/// is read, so the caller can check access first and never buffer a body for a client it is
/// about to refuse. Anything unusual is refused rather than guessed at.
struct MCPHTTPRequestReader {
  enum Failure: Error, Equatable {
    case headerTooLarge
    case bodyTooLarge
    case malformed(String)
    case unsupportedVersion
    case unsupportedTransferEncoding

    var status: Int {
      switch self {
      case .headerTooLarge: return 431
      case .bodyTooLarge: return 413
      case .malformed: return 400
      case .unsupportedVersion: return 505
      case .unsupportedTransferEncoding: return 501
      }
    }
  }

  private enum BodyFraming {
    case length(Int)
    case chunked
  }

  private enum ChunkState {
    case size
    case data(remaining: Int)
    case dataEnd
    case trailers
    case done
  }

  let limits: MCPServerLimits
  private var buffer = Data()
  private(set) var head: MCPHTTPRequestHead?
  private var framing: BodyFraming?
  private var body = Data()
  private var chunkState = ChunkState.size
  private(set) var isComplete = false

  init(limits: MCPServerLimits) {
    self.limits = limits
  }

  /// Adds bytes. Returns the complete request once the body has arrived.
  mutating func append(_ data: Data) throws -> MCPHTTPRequest? {
    guard !isComplete else { return nil }
    buffer.append(data)
    if head == nil {
      try readHead()
      guard head != nil else { return nil }
    }
    return try readBody()
  }

  private mutating func readHead() throws {
    let terminator = Data("\r\n\r\n".utf8)
    guard let range = buffer.range(of: terminator) else {
      if buffer.count > limits.maximumHeaderBytes { throw Failure.headerTooLarge }
      return
    }
    guard range.lowerBound - buffer.startIndex <= limits.maximumHeaderBytes else {
      throw Failure.headerTooLarge
    }
    let headData = buffer[buffer.startIndex..<range.lowerBound]
    buffer = Data(buffer[range.upperBound...])
    guard let text = String(data: headData, encoding: .utf8) ?? String(
      data: headData, encoding: .isoLatin1
    ) else { throw Failure.malformed("Unreadable request head") }

    var lines = text.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst()
    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw Failure.malformed("Bad request line") }
    let method = String(parts[0])
    let target = String(parts[1])
    let version = String(parts[2])
    guard !method.isEmpty, method.allSatisfy(Self.isTokenCharacter) else {
      throw Failure.malformed("Bad method")
    }
    guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
      throw Failure.unsupportedVersion
    }
    guard target.hasPrefix("/"), target.count <= 2048,
          target.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else {
      throw Failure.malformed("Bad request target")
    }
    let path = String(target.split(separator: "?", maxSplits: 1,
                                   omittingEmptySubsequences: false)[0])

    guard lines.count <= limits.maximumHeaderCount else { throw Failure.headerTooLarge }
    var headers: [(name: String, value: String)] = []
    for line in lines {
      guard let first = line.unicodeScalars.first else {
        throw Failure.malformed("Empty header line")
      }
      // Folded header lines are obsolete and a classic smuggling vector.
      guard first != " ", first != "\t" else { throw Failure.malformed("Folded header") }
      guard let colon = line.firstIndex(of: ":") else {
        throw Failure.malformed("Header without colon")
      }
      let name = String(line[line.startIndex..<colon])
      guard !name.isEmpty, name.allSatisfy(Self.isTokenCharacter) else {
        throw Failure.malformed("Bad header name")
      }
      let value = String(line[line.index(after: colon)...])
        .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      guard value.unicodeScalars.allSatisfy({
        $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F)
      }) else { throw Failure.malformed("Bad header value") }
      headers.append((name, value))
    }

    let parsed = MCPHTTPRequestHead(method: method, path: path, version: version,
                                    headers: headers)
    framing = try Self.framing(for: parsed, limits: limits)
    head = parsed
  }

  private static func framing(
    for head: MCPHTTPRequestHead, limits: MCPServerLimits
  ) throws -> BodyFraming {
    let transferEncodings = head.headerValues("Transfer-Encoding")
    let lengths = head.headerValues("Content-Length")
    if !transferEncodings.isEmpty {
      // Both framings at once is how request smuggling starts.
      guard lengths.isEmpty else { throw Failure.malformed("Content-Length with chunked") }
      guard transferEncodings.count == 1,
            transferEncodings[0].lowercased() == "chunked" else {
        throw Failure.unsupportedTransferEncoding
      }
      return .chunked
    }
    guard !lengths.isEmpty else { return .length(0) }
    guard Set(lengths).count == 1, let text = lengths.first, !text.isEmpty, text.count <= 12,
          text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
          let length = Int(text) else {
      throw Failure.malformed("Bad Content-Length")
    }
    guard length <= limits.maximumBodyBytes else { throw Failure.bodyTooLarge }
    return .length(length)
  }

  private mutating func readBody() throws -> MCPHTTPRequest? {
    guard let head, let framing else { return nil }
    switch framing {
    case let .length(length):
      guard buffer.count >= length else { return nil }
      body = Data(buffer.prefix(length))
      buffer.removeAll()
    case .chunked:
      try readChunks()
      guard case .done = chunkState else { return nil }
    }
    isComplete = true
    return MCPHTTPRequest(head: head, body: body)
  }

  private mutating func readChunks() throws {
    let lineEnd = Data("\r\n".utf8)
    while true {
      switch chunkState {
      case .size:
        guard let range = buffer.range(of: lineEnd) else {
          if buffer.count > 64 { throw Failure.malformed("Bad chunk size") }
          return
        }
        let line = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
        buffer = Data(buffer[range.upperBound...])
        let sizeText = line.split(separator: ";", maxSplits: 1,
                                  omittingEmptySubsequences: false)[0]
          .trimmingCharacters(in: .whitespaces)
        guard !sizeText.isEmpty, sizeText.count <= 8, sizeText.allSatisfy(\.isHexDigit),
              let size = Int(sizeText, radix: 16) else {
          throw Failure.malformed("Bad chunk size")
        }
        guard body.count + size <= limits.maximumBodyBytes else { throw Failure.bodyTooLarge }
        chunkState = size == 0 ? .trailers : .data(remaining: size)
      case let .data(remaining):
        guard !buffer.isEmpty else { return }
        let take = min(remaining, buffer.count)
        body.append(buffer.prefix(take))
        buffer = Data(buffer.dropFirst(take))
        chunkState = take == remaining ? .dataEnd : .data(remaining: remaining - take)
      case .dataEnd:
        guard buffer.count >= 2 else { return }
        guard buffer.prefix(2) == lineEnd else { throw Failure.malformed("Bad chunk end") }
        buffer = Data(buffer.dropFirst(2))
        chunkState = .size
      case .trailers:
        guard let range = buffer.range(of: lineEnd) else {
          if buffer.count > limits.maximumHeaderBytes { throw Failure.headerTooLarge }
          return
        }
        let isEmptyLine = range.lowerBound == buffer.startIndex
        buffer = Data(buffer[range.upperBound...])
        if isEmptyLine { chunkState = .done }
      case .done:
        return
      }
    }
  }

  private static func isTokenCharacter(_ character: Character) -> Bool {
    guard character.isASCII, let scalar = character.unicodeScalars.first else { return false }
    if character.isLetter || character.isNumber { return true }
    return "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar)
  }
}
