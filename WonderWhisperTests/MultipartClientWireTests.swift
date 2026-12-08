import Foundation
import Testing
@testable import WonderWhisper

/// Pins what the Groq, Cohere and xAI batch clients put on the wire (URL, method, headers, exact
/// multipart body), how they map errors and which transient URL errors they retry. Never calls a
/// live API: every request ends in a stubbed `URLProtocol`.
@Suite(.serialized)
struct MultipartClientWireTests {
  private static let groqKey = "gsk_" + String(repeating: "k", count: 40)

  enum Kind: String, CaseIterable, CustomTestStringConvertible {
    case groq, cohere, xai
    var testDescription: String { rawValue }

    var url: URL { URL(string: "https://\(rawValue).test/v1/audio/transcriptions")! }
    var key: String { self == .groq ? MultipartClientWireTests.groqKey : "\(rawValue)-test-key" }
    /// Groq and Cohere retry timeouts, lost connections and host failures; xAI only lost connections.
    var retriedCodes: [URLError.Code] {
      self == .xai
        ? [.networkConnectionLost]
        : [.timedOut, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost]
    }
    var notRetriedCodes: [URLError.Code] {
      self == .xai
        ? [.timedOut, .cannotFindHost, .cannotConnectToHost, .notConnectedToInternet]
        : [.notConnectedToInternet]
    }
  }

  private static let audio = Data([0, 1, 2, 3, 250, 251, 252, 253, 13, 10, 45, 45])

  // MARK: - Request on the wire

  @Test(arguments: Kind.allCases)
  func requestCarriesDocumentedUrlMethodAndHeaders(kind: Kind) async throws {
    let stub = WireStub([.http(200, Data(#"{"text":"ok"}"#.utf8))])
    let response = try await Self.post(
      kind, stub: stub, key: " \(kind.key) \n", fields: [("model", "m-1")],
      files: [Self.file("clip.wav", "audio/wav")], timeout: 12.5, context: "dictation"
    )

    #expect(response == Data(#"{"text":"ok"}"#.utf8))
    let request = try #require(stub.requests.first)
    #expect(stub.requestCount == 1)
    #expect(request.url == kind.url)
    #expect(request.httpMethod == "POST")
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    #expect(request.timeoutInterval == 12.5)
    #expect(request.networkServiceType == .voice)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(kind.key)")
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    #expect(request.value(forHTTPHeaderField: "X-WW-Context") == "dictation")
    let reqID = try #require(request.value(forHTTPHeaderField: "X-WW-Request-ID"))
    #expect(UUID(uuidString: reqID) != nil)
    let boundary = try Self.boundary(of: request)
    #expect(boundary.hasPrefix("Boundary-"))
    #expect(UUID(uuidString: String(boundary.dropFirst("Boundary-".count))) != nil)
    #expect(
      request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=\(boundary)"
    )
    #expect(
      request.value(forHTTPHeaderField: "Accept-Encoding")
        == (kind == .groq ? "gzip, deflate, br, lzfse" : nil)
    )
    #expect(request.allHTTPHeaderFields?.count == (kind == .groq ? 7 : 6))
  }

  @Test(arguments: Kind.allCases)
  func missingContextIsSentAsDash(kind: Kind) async throws {
    let stub = WireStub([.http(200, Data("{}".utf8))])
    _ = try await Self.post(
      kind, stub: stub, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
      timeout: 5, context: nil
    )
    #expect(stub.requests.first?.value(forHTTPHeaderField: "X-WW-Context") == "-")
  }

  @Test(arguments: Kind.allCases)
  func bodyIsExactMultipartWithFieldThenFileParts(kind: Kind) async throws {
    let stub = WireStub([.http(200, Data("{}".utf8))])
    _ = try await Self.post(
      kind, stub: stub, key: kind.key, fields: [("model", "m-1")],
      files: [Self.file("my clip.wav", "audio/wav")], timeout: 5, context: "c"
    )
    let request = try #require(stub.requests.first)
    let boundary = try Self.boundary(of: request)
    var expected = Data()
    expected.append(Data("--\(boundary)\r\n".utf8))
    expected.append(Data("Content-Disposition: form-data; name=\"model\"\r\n\r\n".utf8))
    expected.append(Data("m-1\r\n".utf8))
    expected.append(Data("--\(boundary)\r\n".utf8))
    expected.append(
      Data("Content-Disposition: form-data; name=\"file\"; filename=\"my clip.wav\"\r\n".utf8)
    )
    expected.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
    expected.append(Self.audio)
    expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
    #expect(stub.bodies.first == expected)
  }

  @Test(arguments: [Kind.cohere, Kind.xai])
  func orderedFieldsKeepOrderAndRepeatedNames(kind: Kind) async throws {
    let stub = WireStub([.http(200, Data("{}".utf8))])
    _ = try await Self.post(
      kind, stub: stub, key: kind.key,
      fields: [("format", "true"), ("keyterm", "Priya"), ("language", "en"), ("keyterm", "Ravi")],
      files: [Self.file("a.wav", "audio/wav")], timeout: 5, context: nil
    )
    let body = try #require(stub.bodies.first.flatMap { String(data: $0, encoding: .isoLatin1) })
    let names = body.components(separatedBy: "form-data; name=\"").dropFirst().compactMap {
      $0.components(separatedBy: "\"").first
    }
    #expect(names == ["format", "keyterm", "language", "keyterm", "file"])
    #expect(body.contains("name=\"keyterm\"\r\n\r\nPriya\r\n"))
    #expect(body.contains("name=\"keyterm\"\r\n\r\nRavi\r\n"))
  }

  @Test func groqSendsEveryFieldAndEveryFileInOrder() async throws {
    let stub = WireStub([.http(200, Data("{}".utf8))])
    _ = try await Self.post(
      .groq, stub: stub, key: Self.groqKey,
      fields: [("model", "whisper"), ("language", "fr"), ("temperature", "0")],
      files: [Self.file("one.wav", "audio/wav"), Self.file("two.m4a", "audio/mp4")],
      timeout: 5, context: "c"
    )
    let request = try #require(stub.requests.first)
    let boundary = try Self.boundary(of: request)
    let body = try #require(stub.bodies.first.flatMap { String(data: $0, encoding: .isoLatin1) })
    let parts = body.components(separatedBy: "--\(boundary)")
    #expect(parts.first == "")
    #expect(parts.last == "--\r\n")
    let inner = Array(parts.dropFirst().dropLast())
    #expect(inner.count == 5)
    // Field order is not specified for the dictionary the Groq client used to take; the set is.
    let fieldParts = Set(inner.prefix(3))
    #expect(fieldParts == [
      "\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper\r\n",
      "\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nfr\r\n",
      "\r\nContent-Disposition: form-data; name=\"temperature\"\r\n\r\n0\r\n"
    ])
    let audioText = String(data: Self.audio, encoding: .isoLatin1) ?? ""
    #expect(
      inner[3] == "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"one.wav\"\r\n"
        + "Content-Type: audio/wav\r\n\r\n\(audioText)\r\n"
    )
    #expect(
      inner[4] == "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"two.m4a\"\r\n"
        + "Content-Type: audio/mp4\r\n\r\n\(audioText)\r\n"
    )
  }

  @Test func eachRequestGetsItsOwnBoundaryAndRequestID() async throws {
    let stub = WireStub([.http(200, Data("{}".utf8)), .http(200, Data("{}".utf8))])
    for _ in 0..<2 {
      _ = try await Self.post(
        .cohere, stub: stub, key: "k", fields: [], files: [Self.file("a.wav", "audio/wav")],
        timeout: 5, context: nil
      )
    }
    let first = try #require(stub.requests.first)
    let second = try #require(stub.requests.last)
    #expect(try Self.boundary(of: first) != Self.boundary(of: second))
    #expect(
      first.value(forHTTPHeaderField: "X-WW-Request-ID")
        != second.value(forHTTPHeaderField: "X-WW-Request-ID")
    )
  }

  // MARK: - Errors

  @Test(arguments: Kind.allCases)
  func missingOrBlankKeyThrowsBeforeAnyRequest(kind: Kind) async throws {
    for key in [nil, "", " \n\t "] as [String?] {
      let stub = WireStub([.http(200, Data("{}".utf8))])
      do {
        _ = try await Self.post(
          kind, stub: stub, key: key, fields: [], files: [Self.file("a.wav", "audio/wav")],
          timeout: 5, context: nil
        )
        Issue.record("\(kind) accepted key \(String(describing: key))")
      } catch ProviderError.missingAPIKey {
        // expected
      }
      #expect(stub.requestCount == 0)
    }
  }

  @Test(arguments: [Kind.cohere, Kind.xai])
  func nonGroqClientsDoNotValidateKeyShape(kind: Kind) async throws {
    let stub = WireStub([.http(200, Data("{}".utf8))])
    _ = try await Self.post(
      kind, stub: stub, key: "not-a-gsk-key", fields: [], files: [Self.file("a.wav", "audio/wav")],
      timeout: 5, context: nil
    )
    #expect(stub.authorizations == ["Bearer not-a-gsk-key"])
  }

  @Test func groqRejectsKeysThatAreNotGroqKeysBeforeAnyRequest() async throws {
    for key in ["sk-wrong-prefix-0123456789", "gsk_short", "gsk_with space inside_0123456789"] {
      let stub = WireStub([.http(200, Data("{}".utf8))])
      do {
        _ = try await Self.post(
          .groq, stub: stub, key: key, fields: [], files: [Self.file("a.wav", "audio/wav")],
          timeout: 5, context: nil
        )
        Issue.record("Groq accepted key \(key)")
      } catch ProviderError.invalidAPIKey(let message) {
        #expect(message == "Expected a Groq key beginning with gsk_ and no whitespace.")
      }
      #expect(stub.requestCount == 0)
    }
  }

  @Test(arguments: Kind.allCases)
  func clientErrorsThrowHttpWithBodyAndDoNotRetry(kind: Kind) async throws {
    let stub = WireStub([
      .http(400, Data("bad request body".utf8)),
      .http(200, Data(#"{"text":"should not retry"}"#.utf8))
    ])
    do {
      _ = try await Self.post(
        kind, stub: stub, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
        timeout: 5, context: nil
      )
      Issue.record("400 must throw")
    } catch ProviderError.http(let status, let body) {
      #expect(status == 400)
      #expect(body == "bad request body")
    }
    #expect(stub.requestCount == 1)
  }

  @Test(arguments: Kind.allCases)
  func transientStatusRetriesWithTheSameBodyAndReturnsTheRecoveredData(kind: Kind) async throws {
    let stub = WireStub([
      .http(500, Data("boom".utf8)),
      .http(429, Data("slow down".utf8), headers: ["Retry-After": "0.001"]),
      .http(200, Data(#"{"text":"recovered"}"#.utf8))
    ])
    let data = try await Self.post(
      kind, stub: stub, key: kind.key, fields: [("model", "m")],
      files: [Self.file("a.wav", "audio/wav")], timeout: 5, context: nil
    )
    #expect(data == Data(#"{"text":"recovered"}"#.utf8))
    #expect(stub.requestCount == 3)
    #expect(Set(stub.bodies).count == 1, "a retry resends the same body and boundary")

    let exhausted = WireStub([
      .http(503, Data("one".utf8)), .http(503, Data("two".utf8)), .http(503, Data("three".utf8))
    ])
    do {
      _ = try await Self.post(
        kind, stub: exhausted, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
        timeout: 5, context: nil
      )
      Issue.record("exhausted retries must throw")
    } catch ProviderError.http(let status, let body) {
      #expect(status == 503)
      #expect(body == "three")
    }
    #expect(exhausted.requestCount == 3)
  }

  @Test(arguments: Kind.allCases)
  func transientUrlErrorsRetryOnlyForTheCodesEachClientAllows(kind: Kind) async throws {
    for code in kind.retriedCodes {
      let stub = WireStub([.error(code), .error(code), .http(200, Data(#"{"text":"ok"}"#.utf8))])
      let data = try await Self.post(
        kind, stub: stub, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
        timeout: 5, context: nil
      )
      #expect(data == Data(#"{"text":"ok"}"#.utf8), "\(kind) \(code)")
      #expect(stub.requestCount == 3, "\(kind) should retry \(code)")

      let always = WireStub([.error(code), .error(code), .error(code), .error(code)])
      do {
        _ = try await Self.post(
          kind, stub: always, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
          timeout: 5, context: nil
        )
        Issue.record("\(kind) \(code) exhausted retries must throw")
      } catch let error as URLError {
        #expect(error.code == code)
      }
      #expect(always.requestCount == 3)
    }
    for code in kind.notRetriedCodes {
      let stub = WireStub([.error(code), .http(200, Data("{}".utf8))])
      do {
        _ = try await Self.post(
          kind, stub: stub, key: kind.key, fields: [], files: [Self.file("a.wav", "audio/wav")],
          timeout: 5, context: nil
        )
        Issue.record("\(kind) \(code) must throw")
      } catch let error as URLError {
        #expect(error.code == code)
      }
      #expect(stub.requestCount == 1, "\(kind) should not retry \(code)")
    }
  }

  // MARK: - Helpers

  private static func file(_ name: String, _ mime: String) -> RequestFile {
    RequestFile(fieldName: "file", filename: name, mimeType: mime, data: audio)
  }

  private static func boundary(of request: URLRequest) throws -> String {
    let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let prefix = "multipart/form-data; boundary="
    #expect(type.hasPrefix(prefix))
    return String(type.dropFirst(prefix.count))
  }

  @discardableResult
  private static func post(
    _ kind: Kind,
    stub: WireStub,
    key: String?,
    fields: [(String, String)],
    files: [RequestFile],
    timeout: TimeInterval,
    context: String?
  ) async throws -> Data {
    WireStubProtocol.install(stub)
    defer { WireStubProtocol.install(nil) }
    let session = WireStubProtocol.session()
    switch kind {
    case .groq:
      return try await GroqHTTPClient(
        apiKeyProvider: { key }, session: session, retryBaseDelay: 0.001
      ).postMultipart(
        to: kind.url, fields: Dictionary(uniqueKeysWithValues: fields),
        files: files.map { $0.groq }, timeout: timeout, context: context
      )
    case .cohere:
      return try await CohereHTTPClient(
        apiKeyProvider: { key }, session: session, retryBaseDelay: 0.001
      ).postMultipart(
        to: kind.url, fields: fields, file: files[0].cohere, timeout: timeout, context: context
      )
    case .xai:
      return try await XAIHTTPClient(
        apiKeyProvider: { key }, session: session, retryBaseDelay: 0.001
      ).postMultipart(
        to: kind.url, fields: fields, file: files[0].xai, timeout: timeout, context: context
      )
    }
  }
}

/// One upload file, convertible to each client's file type (the only place the test names them).
private struct RequestFile {
  let fieldName: String
  let filename: String
  let mimeType: String
  let data: Data

  var groq: GroqHTTPClient.MultipartFile {
    .init(fieldName: fieldName, filename: filename, mimeType: mimeType, data: data)
  }
  var cohere: CohereHTTPClient.MultipartFile {
    .init(fieldName: fieldName, filename: filename, mimeType: mimeType, data: data)
  }
  var xai: XAIHTTPClient.MultipartFile {
    .init(fieldName: fieldName, filename: filename, mimeType: mimeType, data: data)
  }
}

private final class WireStub: @unchecked Sendable {
  enum Outcome {
    case http(Int, Data, headers: [String: String] = [:])
    case error(URLError.Code)
  }

  private let lock = NSLock()
  private var queue: [Outcome]
  private var captured: [URLRequest] = []
  private var capturedBodies: [Data] = []

  init(_ outcomes: [Outcome]) { queue = outcomes }

  var requestCount: Int { lock.withLock { captured.count } }
  var requests: [URLRequest] { lock.withLock { captured } }
  var bodies: [Data] { lock.withLock { capturedBodies } }
  var authorizations: [String] {
    lock.withLock { captured.compactMap { $0.value(forHTTPHeaderField: "Authorization") } }
  }

  func next(_ request: URLRequest, body: Data?) -> Outcome {
    lock.withLock {
      captured.append(request)
      if let body { capturedBodies.append(body) }
      return queue.isEmpty ? .http(500, Data("no stub response".utf8)) : queue.removeFirst()
    }
  }
}

private final class WireStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub: WireStub?

  static func install(_ stub: WireStub?) { lock.withLock { self.stub = stub } }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [WireStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let stub = Self.lock.withLock({ Self.stub }), let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    switch stub.next(request, body: request.httpBody ?? Self.read(request.httpBodyStream)) {
    case .error(let code):
      client?.urlProtocol(self, didFailWithError: URLError(code))
    case .http(let status, let data, let headers):
      var all = headers
      all["Content-Type"] = "application/json"
      if let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: all
      ) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      }
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  override func stopLoading() {}

  private static func read(_ stream: InputStream?) -> Data? {
    guard let stream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(buffer, count: count)
    }
    return data
  }
}
