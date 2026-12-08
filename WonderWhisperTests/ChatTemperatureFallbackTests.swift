import Foundation
import Testing
@testable import WonderWhisper

@Suite(.serialized)
struct ChatTemperatureFallbackTests {
  private static let url = URL(string: "https://ai-gateway.example.test/v1/chat/completions")!
  private static let rejection = #"{"error":{"message":"`temperature` is deprecated for this model."}}"#
  private static let answer = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."}}]}"#

  private func client() -> OpenRouterHTTPClient {
    OpenRouterHTTPClient(apiKeyProvider: { "test-key" }, session: TemperatureStubProtocol.session())
  }

  private func request(model: String, temperature: Double? = 0.2) -> OpenRouterHTTPClient.ChatRequest {
    .init(
      model: model,
      messages: [.init(role: "user", text: "hello", attachment: nil)],
      temperature: temperature,
      provider: nil
    )
  }

  private func sentTemperature(_ body: Data) -> Bool {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    return json?["temperature"] != nil
  }

  @Test func encodingOmitsTemperatureOnlyWhenNil() throws {
    let with = String(decoding: try JSONEncoder().encode(request(model: "m")), as: UTF8.self)
    let without = String(
      decoding: try JSONEncoder().encode(request(model: "m", temperature: nil)), as: UTF8.self
    )
    #expect(with.contains("\"temperature\":0.2"))
    #expect(!without.contains("temperature"))
  }

  @Test func rejectionRetriesOnceWithoutTemperatureAndIsRemembered() async throws {
    let model = "vendor/reasoning-\(UUID().uuidString)"
    let stub = TemperatureStubProtocol.install([(400, Self.rejection), (200, Self.answer), (200, Self.answer)])
    defer { TemperatureStubProtocol.install([]) }

    let first = try await client().postChat(to: Self.url, body: request(model: model), timeout: 5)
    #expect(try OpenRouterLLMProvider.decodeContent(from: first) == "Clean text.")
    _ = try await client().postChat(to: Self.url, body: request(model: model), timeout: 5)

    let bodies = stub.bodies
    #expect(bodies.count == 3)
    #expect(bodies.map(sentTemperature) == [true, false, false])
  }

  @Test func otherBadRequestsAreNotRetried() async throws {
    let model = "vendor/plain-\(UUID().uuidString)"
    let stub = TemperatureStubProtocol.install([
      (400, #"{"error":{"message":"maximum context length exceeded"}}"#), (200, Self.answer)
    ])
    defer { TemperatureStubProtocol.install([]) }

    await #expect(throws: ProviderError.self) {
      _ = try await client().postChat(to: Self.url, body: request(model: model), timeout: 5)
    }
    #expect(stub.bodies.count == 1)
    #expect(!ChatTemperatureSupport.rejects(url: Self.url, model: model))
  }

  @Test func requestWithoutTemperatureIsNeverRetried() async throws {
    let model = "vendor/none-\(UUID().uuidString)"
    let stub = TemperatureStubProtocol.install([(400, Self.rejection), (200, Self.answer)])
    defer { TemperatureStubProtocol.install([]) }

    await #expect(throws: ProviderError.self) {
      _ = try await client().postChat(
        to: Self.url, body: request(model: model, temperature: nil), timeout: 5
      )
    }
    #expect(stub.bodies.count == 1)
  }

  @Test func otherModelsOnTheSameGatewayStillSendTemperature() async throws {
    let rejecting = "vendor/reasoning-\(UUID().uuidString)"
    ChatTemperatureSupport.markRejected(url: Self.url, model: rejecting)
    let stub = TemperatureStubProtocol.install([(200, Self.answer)])
    defer { TemperatureStubProtocol.install([]) }

    _ = try await client().postChat(
      to: Self.url, body: request(model: "vendor/other-\(UUID().uuidString)"), timeout: 5
    )
    #expect(stub.bodies.map(sentTemperature) == [true])
  }

  private func json(_ body: Data) -> NSDictionary {
    ((try? JSONSerialization.jsonObject(with: body)) as? NSDictionary) ?? [:]
  }

  @Test func unrelatedBadRequestMentioningTemperatureIsNotRetried() async throws {
    let bodies = [
      // The word only in metadata.
      #"{"error":{"message":"Maximum context length exceeded","metadata":{"input":"temperature"}}}"#,
      // The message echoes the user's own word.
      #"{"error":{"message":"Maximum context length exceeded for input: what is the temperature today"}}"#,
    ]
    for errorBody in bodies {
      let model = "vendor/plain-\(UUID().uuidString)"
      let stub = TemperatureStubProtocol.install([(400, errorBody), (200, Self.answer)])
      await #expect(throws: ProviderError.self) {
        _ = try await client().postChat(to: Self.url, body: request(model: model), timeout: 5)
      }
      #expect(stub.bodies.count == 1)
      #expect(!ChatTemperatureSupport.rejects(url: Self.url, model: model))

      let streamStub = TemperatureStubProtocol.install([(400, errorBody), (200, Self.answer)])
      await #expect(throws: ProviderError.self) {
        for try await _ in client().streamChat(to: Self.url, body: request(model: model), timeout: 5) {}
      }
      #expect(streamStub.bodies.count == 1)
      #expect(!ChatTemperatureSupport.rejects(url: Self.url, model: model))
    }
    TemperatureStubProtocol.install([])
  }

  @Test func knownRejectionWordingsAreRecognised() {
    let rejections = [
      "Unsupported parameter: 'temperature' is not supported with this model.",
      "Unsupported value: 'temperature' does not support 0.2 with this model. Only the default (1) value is supported.",
      "`temperature` is deprecated for this model.",
      "temperature: not allowed for this model",
    ]
    for message in rejections {
      #expect(ChatTemperatureSupport.isTemperatureRejection(ProviderError.http(status: 400, body: message)))
    }
    #expect(!ChatTemperatureSupport.isTemperatureRejection(
      ProviderError.http(status: 500, body: rejections[0])
    ))
    #expect(!ChatTemperatureSupport.isTemperatureRejection(
      ProviderError.http(status: 400, body: "Prompt mentions temperature twice; invalid API key")
    ))
  }

  @Test func retryChangesOnlyTemperature() async throws {
    let model = "vendor/fields-\(UUID().uuidString)"
    let stub = TemperatureStubProtocol.install([(400, Self.rejection), (200, Self.answer)])
    defer { TemperatureStubProtocol.install([]) }
    let body = OpenRouterHTTPClient.ChatRequest(
      model: model,
      messages: [.init(role: "user", text: "hello", attachment: nil)],
      temperature: 0.2,
      provider: .init(sort: "latency"),
      reasoning: .disabled,
      stream: false
    )

    _ = try await client().postChat(to: Self.url, body: body, timeout: 5)

    let sent = stub.bodies.map(json)
    #expect(sent.count == 2)
    let first = try #require(sent.first?.mutableCopy() as? NSMutableDictionary)
    #expect(first["stream"] as? Bool == false)
    first.removeObject(forKey: "temperature")
    #expect(sent[1] == first)
  }

  @Test func failedRetryIsNotRemembered() async throws {
    let model = "vendor/flaky-\(UUID().uuidString)"
    let stub = TemperatureStubProtocol.install([(400, Self.rejection), (429, #"{"error":{"message":"Rate limited"}}"#)])
    defer { TemperatureStubProtocol.install([]) }

    do {
      _ = try await client().postChat(to: Self.url, body: request(model: model), timeout: 5)
      Issue.record("expected the retry's error")
    } catch let ProviderError.http(status, _) {
      #expect(status == 429)
    }
    #expect(stub.bodies.count == 2)
    #expect(!ChatTemperatureSupport.rejects(url: Self.url, model: model))
  }

  @Test func rememberedModelsAreCapped() {
    let prefix = "vendor/cap-\(UUID().uuidString)-"
    for index in 0...ChatTemperatureSupport.capacity {
      ChatTemperatureSupport.markRejected(url: Self.url, model: prefix + String(index))
    }
    #expect(!ChatTemperatureSupport.rejects(url: Self.url, model: prefix + "0"))
    #expect(ChatTemperatureSupport.rejects(url: Self.url, model: prefix + String(ChatTemperatureSupport.capacity)))
  }

  @Test func streamingRejectionRetriesWithoutDuplicatingText() async throws {
    let model = "vendor/stream-\(UUID().uuidString)"
    let sse = """
    data: {"choices":[{"delta":{"content":"Hel"}}]}

    data: {"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}

    data: [DONE]

    """
    let stub = TemperatureStubProtocol.install([(400, Self.rejection), (200, sse)])
    defer { TemperatureStubProtocol.install([]) }

    var text = ""
    for try await piece in client().streamChat(to: Self.url, body: request(model: model), timeout: 5) {
      text += piece
    }
    #expect(text == "Hello")
    #expect(stub.bodies.map(sentTemperature) == [true, false])
    #expect(ChatTemperatureSupport.rejects(url: Self.url, model: model))
  }
}

private final class TemperatureStub: @unchecked Sendable {
  private let lock = NSLock()
  private var queue: [(Int, String)]
  private var captured: [Data] = []

  init(_ responses: [(Int, String)]) { queue = responses }

  var bodies: [Data] { lock.withLock { captured } }

  func next(body: Data) -> (Int, String) {
    lock.withLock {
      captured.append(body)
      return queue.isEmpty ? (500, "no stub response") : queue.removeFirst()
    }
  }
}

private final class TemperatureStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub = TemperatureStub([])

  @discardableResult
  static func install(_ responses: [(Int, String)]) -> TemperatureStub {
    let stub = TemperatureStub(responses)
    lock.withLock { self.stub = stub }
    return stub
  }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [TemperatureStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let stub = Self.lock.withLock { Self.stub }
    let (status, body) = stub.next(body: Self.body(of: request))
    if let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    ) {
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      guard read > 0 else { break }
      data.append(buffer, count: read)
    }
    return data
  }
}
