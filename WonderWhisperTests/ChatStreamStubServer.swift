import Foundation
import Network
import os

/// A loopback HTTP/1.1 server that answers chat requests with scripted server-sent event
/// streams: what is sent, when, and how the response ends. Request N gets script N (the last
/// one repeats). Connections are kept open between requests, so a test can see whether the
/// client reused one. Nothing leaves the machine.
final class ChatStreamStubServer: @unchecked Sendable {
  enum Step {
    /// One HTTP chunk carrying this text (usually one or more SSE events).
    case send(String)
    case wait(TimeInterval)
    /// Ends the HTTP response properly. The connection stays open for another request.
    case end
    /// Sends nothing more and keeps the connection open.
    case stall
  }

  struct Response {
    var status = 200
    var steps: [Step] = []
    /// The JSON body of an answer that is not a stream (an error status).
    var body = ""

    static func stream(_ steps: [Step]) -> Response { Response(steps: steps) }
    static func error(_ status: Int, _ body: String) -> Response {
      Response(status: status, body: body)
    }
  }

  struct Request {
    let connection: Int
    let head: String
    let body: Data
  }

  private final class Connection {
    let id: Int
    let connection: NWConnection
    var buffer = Data()
    /// The request being answered on this connection.
    var answering: Int?
    var closed = false

    init(id: Int, connection: NWConnection) {
      self.id = id
      self.connection = connection
    }
  }

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "ChatStreamStubServer")
  private let listener: NWListener
  private let responses: [Response]
  private var connections: [Connection] = []
  private var received: [Request] = []
  private var finished: Set<Int> = []
  private var abandoned: Set<Int> = []

  /// Every request received, in order.
  var requests: [Request] { lock.withLock { received } }
  var connectionCount: Int { lock.withLock { connections.count } }
  /// Requests whose response was written to its end.
  var finishedResponses: Set<Int> { lock.withLock { finished } }
  /// Requests whose connection the client closed before the response had ended.
  var abandonedRequests: Set<Int> { lock.withLock { abandoned } }

  init(_ responses: [Response]) throws {
    self.responses = responses
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    listener = try NWListener(using: parameters, on: .any)
  }

  /// Starts listening on 127.0.0.1 and returns the chat completions URL.
  func start() async throws -> URL {
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
      let resumed = OSAllocatedUnfairLock(initialState: false)
      listener.stateUpdateHandler = { [listener] state in
        let finish: (Result<UInt16, Error>) -> Void = { result in
          let first = resumed.withLock { done -> Bool in
            defer { done = true }
            return !done
          }
          if first { continuation.resume(with: result) }
        }
        switch state {
        case .ready: finish(.success(listener.port?.rawValue ?? 0))
        case .failed(let error): finish(.failure(error))
        default: break
        }
      }
      listener.start(queue: queue)
    }
    guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
      throw URLError(.badURL)
    }
    return url
  }

  func stop() {
    listener.cancel()
    lock.withLock { connections }.forEach { $0.connection.cancel() }
  }

  /// Waits until `condition` holds or `timeout` passes.
  func wait(timeout: TimeInterval = 10, until condition: (ChatStreamStubServer) -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition(self) { return true }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition(self)
  }

  // MARK: - Server-sent events

  /// One content delta.
  static func delta(_ text: String) -> String {
    event(["choices": [["index": 0, "delta": ["content": text]]]])
  }

  /// The chunk that ends the answer.
  static func finish(_ reason: String = "stop") -> String {
    event(["choices": [["index": 0, "delta": [String: Any](), "finish_reason": reason]]])
  }

  /// The token counts a gateway sends after the answer has finished.
  static let usage = event([
    "choices": [[String: Any]](),
    "usage": ["prompt_tokens": 12, "completion_tokens": 5, "total_tokens": 17]
  ])
  static let done = "data: [DONE]\n\n"
  /// The keep-alive a gateway sends while it waits for the model.
  static let comment = ": OPENROUTER PROCESSING\n\n"

  private static func event(_ object: [String: Any]) -> String {
    let json = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return "data: " + String(decoding: json, as: UTF8.self) + "\n\n"
  }

  // MARK: - Connections

  private func accept(_ connection: NWConnection) {
    let accepted = lock.withLock { () -> Connection in
      let accepted = Connection(id: connections.count, connection: connection)
      connections.append(accepted)
      return accepted
    }
    connection.start(queue: queue)
    receive(on: accepted)
  }

  /// Always listening, also while a response is being written: that is how a client closing
  /// the connection part-way is noticed.
  private func receive(on connection: Connection) {
    connection.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
      [weak self] data, _, isComplete, error in
      guard let self else { return }
      if let data { connection.buffer.append(data) }
      self.answerNextRequest(on: connection)
      guard error == nil, !isComplete else {
        connection.closed = true
        if let answering = connection.answering {
          self.lock.withLock { _ = self.abandoned.insert(answering) }
        }
        connection.connection.cancel()
        return
      }
      self.receive(on: connection)
    }
  }

  private func answerNextRequest(on connection: Connection) {
    guard connection.answering == nil,
          let request = Self.takeRequest(from: &connection.buffer, connection: connection.id)
    else { return }
    let index = lock.withLock { () -> Int in
      received.append(request)
      return received.count - 1
    }
    connection.answering = index
    let response = responses[min(index, responses.count - 1)]
    guard response.status == 200 else {
      let head = "HTTP/1.1 \(response.status) Status\r\nContent-Type: application/json\r\n"
        + "Content-Length: \(response.body.utf8.count)\r\n\r\n"
      send(Data((head + response.body).utf8), on: connection) { self.ended(index, on: connection) }
      return
    }
    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
      + "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n"
    send(Data(head.utf8), on: connection) {
      self.run(response.steps[...], request: index, on: connection)
    }
  }

  private func run(_ steps: ArraySlice<Step>, request: Int, on connection: Connection) {
    guard !connection.closed, let step = steps.first else { return }
    let rest = steps.dropFirst()
    switch step {
    case .send(let text):
      let payload = Data(text.utf8)
      let chunk = Data("\(String(payload.count, radix: 16))\r\n".utf8) + payload + Data("\r\n".utf8)
      send(chunk, on: connection) { self.run(rest, request: request, on: connection) }
    case .wait(let seconds):
      queue.asyncAfter(deadline: .now() + seconds) {
        self.run(rest, request: request, on: connection)
      }
    case .end:
      send(Data("0\r\n\r\n".utf8), on: connection) { self.ended(request, on: connection) }
    case .stall:
      return
    }
  }

  private func ended(_ request: Int, on connection: Connection) {
    lock.withLock { _ = finished.insert(request) }
    connection.answering = nil
    answerNextRequest(on: connection)
  }

  private func send(_ data: Data, on connection: Connection, then next: @escaping () -> Void) {
    connection.connection.send(content: data, completion: .contentProcessed { [weak self] error in
      guard let self else { return }
      guard error == nil else {
        connection.closed = true
        if let answering = connection.answering {
          self.lock.withLock { _ = self.abandoned.insert(answering) }
        }
        return
      }
      next()
    })
  }

  private static func takeRequest(from buffer: inout Data, connection: Int) -> Request? {
    guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: buffer[..<separator.lowerBound], as: UTF8.self)
    let length = head.components(separatedBy: "\r\n")
      .first { $0.lowercased().hasPrefix("content-length:") }
      .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
    let body = buffer[separator.upperBound...]
    guard body.count >= length else { return nil }
    let request = Request(connection: connection, head: head, body: Data(body.prefix(length)))
    buffer = Data(body.dropFirst(length))
    return request
  }
}
