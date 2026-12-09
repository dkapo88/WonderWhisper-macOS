import Foundation
import Network

/// Answers one authenticated request. Called off the main thread.
protocol MCPRequestHandling: Sendable {
  func handle(_ request: MCPHTTPRequest) async -> MCPHTTPResponse
}

/// A tiny HTTP/1.1 server for the MCP endpoint. It listens on 127.0.0.1 only, never on another
/// interface, answers one request per connection and closes it. All socket work runs on a
/// private serial queue; request handling runs in a detached task. Nothing here touches the
/// main thread, so it cannot hold up recording, transcription or the UI.
final class MCPHTTPServer: @unchecked Sendable {
  /// The only address the server binds. Remote access goes through Tailscale Serve or Funnel,
  /// which forward to this address; the server never listens on another interface.
  static let bindHost = "127.0.0.1"

  enum State: Equatable, Sendable {
    case stopped
    case starting
    case running(port: UInt16)
    case failed(Failure)
  }

  enum Failure: Equatable, Sendable {
    case portInUse(UInt16)
    case invalidPort(Int)
    case other(String)
  }

  private let queue = DispatchQueue(label: "WonderWhisper.MCPHTTPServer", qos: .utility)
  private let requestedPort: Int
  /// The port this server listens on (or tried to).
  var port: Int { requestedPort }
  private let limits: MCPServerLimits
  private let gate: MCPRequestGate
  private let handler: any MCPRequestHandling
  private let accessLog: MCPAccessLog?
  private let onStateChange: @Sendable (State) -> Void
  private var listener: NWListener?
  private var connections: [ObjectIdentifier: MCPHTTPConnection] = [:]
  private var currentState = State.stopped

  init(
    port: Int,
    limits: MCPServerLimits = .standard,
    gate: MCPRequestGate,
    handler: any MCPRequestHandling,
    accessLog: MCPAccessLog? = nil,
    onStateChange: @escaping @Sendable (State) -> Void = { _ in }
  ) {
    self.requestedPort = port
    self.limits = limits
    self.gate = gate
    self.handler = handler
    self.accessLog = accessLog
    self.onStateChange = onStateChange
  }

  var state: State {
    queue.sync { currentState }
  }

  /// The parameters the listener is created with: loopback only, bound to 127.0.0.1.
  static func listenerParameters(port: NWEndpoint.Port) -> NWParameters {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(bindHost), port: port)
    parameters.requiredInterfaceType = .loopback
    parameters.acceptLocalOnly = true
    parameters.allowLocalEndpointReuse = false
    return parameters
  }

  /// The parameters of the running listener, for tests that check the bind address.
  var activeParameters: NWParameters? {
    queue.sync { listener?.parameters }
  }

  func start() {
    queue.async { self.startOnQueue() }
  }

  func stop() {
    queue.sync { self.stopOnQueue(newState: .stopped) }
  }

  private func startOnQueue() {
    guard listener == nil else { return }
    // Port 0 is only for tests (an ephemeral port); the app always passes a fixed port.
    guard (0...65535).contains(requestedPort),
          let port = NWEndpoint.Port(rawValue: UInt16(requestedPort)) else {
      setState(.failed(.invalidPort(requestedPort)))
      return
    }
    setState(.starting)
    let listener: NWListener
    do {
      listener = try NWListener(using: Self.listenerParameters(port: port))
    } catch {
      setState(.failed(Self.failure(for: error, port: port.rawValue)))
      return
    }
    self.listener = listener
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      guard let self, let listener, self.listener === listener else { return }
      switch state {
      case .ready:
        self.setState(.running(port: listener.port?.rawValue ?? port.rawValue))
      case let .failed(error), let .waiting(error):
        // Never move to another port on our own: report and stop.
        self.stopOnQueue(newState: .failed(Self.failure(for: error, port: port.rawValue)))
      case .cancelled, .setup:
        break
      @unknown default:
        break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      self?.accept(connection)
    }
    listener.start(queue: queue)
  }

  private static func failure(for error: Error, port: UInt16) -> Failure {
    if let error = error as? NWError, case let .posix(code) = error, code == .EADDRINUSE {
      return .portInUse(port)
    }
    return .other(error.localizedDescription)
  }

  private func stopOnQueue(newState: State) {
    listener?.stateUpdateHandler = nil
    listener?.newConnectionHandler = nil
    listener?.cancel()
    listener = nil
    for connection in connections.values {
      connection.close()
    }
    connections.removeAll()
    setState(newState)
  }

  private func setState(_ state: State) {
    guard state != currentState else { return }
    currentState = state
    let callback = onStateChange
    callback(state)
  }

  private func accept(_ nwConnection: NWConnection) {
    guard connections.count < limits.maximumConnections else {
      nwConnection.cancel()
      return
    }
    let connection = MCPHTTPConnection(
      connection: nwConnection, queue: queue, limits: limits, gate: gate, handler: handler,
      accessLog: accessLog
    ) { [weak self] finished in
      self?.connections.removeValue(forKey: ObjectIdentifier(finished))
    }
    connections[ObjectIdentifier(connection)] = connection
    connection.start()
  }

  var openConnectionCount: Int {
    queue.sync { connections.count }
  }
}

/// One client connection: reads a request, checks it, answers once and closes. Confined to
/// the server's queue.
final class MCPHTTPConnection: @unchecked Sendable {
  private let connection: NWConnection
  private let queue: DispatchQueue
  private let limits: MCPServerLimits
  private let gate: MCPRequestGate
  private let handler: any MCPRequestHandling
  private let accessLog: MCPAccessLog?
  private let onFinish: (MCPHTTPConnection) -> Void
  private var reader: MCPHTTPRequestReader
  private var headChecked = false
  private var responding = false
  private var closed = false

  init(
    connection: NWConnection,
    queue: DispatchQueue,
    limits: MCPServerLimits,
    gate: MCPRequestGate,
    handler: any MCPRequestHandling,
    accessLog: MCPAccessLog? = nil,
    onFinish: @escaping (MCPHTTPConnection) -> Void
  ) {
    self.connection = connection
    self.queue = queue
    self.limits = limits
    self.gate = gate
    self.handler = handler
    self.accessLog = accessLog
    self.onFinish = onFinish
    self.reader = MCPHTTPRequestReader(limits: limits)
  }

  func start() {
    connection.stateUpdateHandler = { [weak self] state in
      switch state {
      case .failed, .cancelled:
        self?.close()
      default:
        break
      }
    }
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + limits.headerTimeout) { [weak self] in
      guard let self, !self.closed, self.reader.head == nil else { return }
      self.refuse(.error(408, code: -32600, message: "Request timeout"), .badRequest)
    }
    queue.asyncAfter(deadline: .now() + limits.requestTimeout) { [weak self] in
      guard let self, !self.closed, !self.responding else { return }
      self.refuse(.error(408, code: -32600, message: "Request timeout"), .badRequest)
    }
    queue.asyncAfter(deadline: .now() + limits.connectionLifetime) { [weak self] in
      self?.close()
    }
    receive()
  }

  private func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
      [weak self] data, _, isComplete, error in
      guard let self, !self.closed, !self.responding else { return }
      if let data, !data.isEmpty {
        self.consume(data)
      }
      guard !self.closed, !self.responding else { return }
      if error != nil || isComplete {
        self.close()
        return
      }
      self.receive()
    }
  }

  private func consume(_ data: Data) {
    let request: MCPHTTPRequest?
    do {
      request = try reader.append(data)
    } catch let failure as MCPHTTPRequestReader.Failure {
      refuse(.error(failure.status, code: -32600, message: "Bad request"), .badRequest)
      return
    } catch {
      refuse(.error(400, code: -32600, message: "Bad request"), .badRequest)
      return
    }
    if !headChecked, let head = reader.head {
      headChecked = true
      // Access is checked on the head alone: a refused client never gets its body buffered.
      let verdict = gate.evaluate(head, countsRequest: false)
      if let refusal = verdict.refusal {
        respond(refusal)
        log(head: head, body: nil, status: refusal.status, verdict.outcome, verdict.isPublic)
        return
      }
      if request == nil, head.expectsContinue {
        connection.send(content: MCPHTTPResponse.continueBytes, completion: .idempotent)
      }
    }
    guard let request else { return }
    // Check again now the body is here: the token may have been regenerated meanwhile. This
    // check also counts the request against the rate limit.
    let verdict = gate.evaluate(request.head)
    if let refusal = verdict.refusal {
      respond(refusal)
      log(head: request.head, body: nil, status: refusal.status, verdict.outcome,
          verdict.isPublic)
      return
    }
    responding = true
    let handler = self.handler
    let isPublic = verdict.isPublic
    Task.detached(priority: .utility) { [weak self] in
      let response = await handler.handle(request)
      self?.queue.async {
        self?.send(response)
        self?.log(head: request.head, body: request.body, status: response.status,
                  Self.outcome(forHandlerStatus: response.status), isPublic)
      }
    }
  }

  static func outcome(forHandlerStatus status: Int) -> MCPAccessOutcome {
    switch status {
    case ..<400: return .allowed
    case 400..<500: return .badRequest
    default: return .failed
    }
  }

  private func respond(_ response: MCPHTTPResponse) {
    responding = true
    send(response)
  }

  /// Answers before the gate could decide (a malformed request or a timeout) and logs it.
  private func refuse(_ response: MCPHTTPResponse, _ outcome: MCPAccessOutcome) {
    respond(response)
    let head = reader.head
    log(head: head, body: nil, status: response.status, outcome,
        head.map(MCPRequestGate.isPublic) ?? false)
  }

  private func log(
    head: MCPHTTPRequestHead?, body: Data?, status: Int, _ outcome: MCPAccessOutcome,
    _ isPublic: Bool
  ) {
    accessLog?.record(head: head, body: body, status: status, outcome: outcome,
                      isPublic: isPublic)
  }

  private func send(_ response: MCPHTTPResponse) {
    guard !closed else { return }
    connection.send(content: response.serialized, contentContext: .finalMessage,
                    isComplete: true, completion: .contentProcessed { [weak self] _ in
      self?.queue.async { self?.close() }
    })
  }

  func close() {
    guard !closed else { return }
    closed = true
    connection.stateUpdateHandler = nil
    connection.cancel()
    onFinish(self)
  }
}
