import Foundation
import Testing
@testable import WonderWhisper

/// The `[LLMNet]` line: network timings of a chat request from `URLSessionTaskMetrics`, with
/// nothing that identifies the request. The live requests go to a loopback server only.
struct OpenRouterRequestMetricsTests {
  private static let key = "metrics-test-placeholder-key"
  private static let model = "vendor/metrics-model"
  private static let prompt = "tidy this sentence please"
  private static let answer =
    #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."}}]}"#
  private static let sse = """
  data: {"choices":[{"delta":{"content":"Clean text."},"finish_reason":"stop"}]}

  data: [DONE]

  """

  private final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OpenRouterRequestMetrics] = []
    var all: [OpenRouterRequestMetrics] { lock.withLock { stored } }
    func add(_ metrics: OpenRouterRequestMetrics) { lock.withLock { stored.append(metrics) } }

    /// The metrics arrive on the session's delegate queue, around the time the request returns.
    func first(timeout: TimeInterval = 20) async -> OpenRouterRequestMetrics? {
      let deadline = Date().addingTimeInterval(timeout)
      while all.isEmpty, Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
      }
      return all.first
    }
  }

  private static func request() -> OpenRouterHTTPClient.ChatRequest {
    .init(
      model: model,
      messages: [.init(role: "user", text: prompt, attachment: nil)],
      temperature: nil,
      provider: nil
    )
  }

  private static func client(_ sink: Sink) -> OpenRouterHTTPClient {
    OpenRouterHTTPClient(
      apiKeyProvider: { key },
      session: URLSession(configuration: .ephemeral),
      metricsSink: { sink.add($0) }
    )
  }

  private static func transaction(
    at start: Date, reused: Bool
  ) -> OpenRouterRequestMetrics.Transaction {
    func after(_ milliseconds: Double) -> Date { start.addingTimeInterval(milliseconds / 1_000) }
    return .init(
      domainLookupStart: reused ? nil : after(0),
      domainLookupEnd: reused ? nil : after(12),
      connectStart: reused ? nil : after(12),
      connectEnd: reused ? nil : after(87),
      secureConnectionStart: reused ? nil : after(42),
      secureConnectionEnd: reused ? nil : after(87),
      requestStart: after(88),
      requestEnd: after(90),
      responseStart: after(468),
      reusedConnection: reused,
      networkProtocol: "h2",
      status: 200
    )
  }

  @Test func newConnectionReportsEachPhase() {
    let metrics = OpenRouterRequestMetrics(
      kind: .chat,
      route: "openrouter",
      transaction: Self.transaction(at: Date(timeIntervalSince1970: 1_000), reused: false),
      transactions: 1,
      total: 0.640
    )
    #expect(metrics.connectionReused == false)
    #expect(metrics.logLine() == "[LLMNet] kind=chat route=openrouter status=200 proto=h2 "
      + "reused=0 transactions=1 dnsMs=12 tcpMs=30 tlsMs=45 requestMs=2 ttfbMs=380 ttftMs=- totalMs=640")
  }

  @Test func reusedConnectionHasNoSetupPhases() {
    let metrics = OpenRouterRequestMetrics(
      kind: .stream,
      route: "vercel",
      transaction: Self.transaction(at: Date(timeIntervalSince1970: 1_000), reused: true),
      transactions: 1,
      total: 0.410
    )
    #expect(metrics.dns == nil && metrics.tcp == nil && metrics.tls == nil)
    #expect(metrics.logLine() == "[LLMNet] kind=stream route=vercel status=200 proto=h2 "
      + "reused=1 transactions=1 dnsMs=- tcpMs=- tlsMs=- requestMs=2 ttfbMs=380 ttftMs=- totalMs=410")
  }

  @Test func requestThatNeverConnectedStillReportsItsTotal() {
    let metrics = OpenRouterRequestMetrics(
      kind: .chat, route: "custom", transaction: nil, transactions: 0, total: 1.5
    )
    #expect(metrics.logLine() == "[LLMNet] kind=chat route=custom status=- proto=- reused=- "
      + "transactions=0 dnsMs=- tcpMs=- tlsMs=- requestMs=- ttfbMs=- ttftMs=- totalMs=1500")
  }

  /// The first response byte is HTTP time to first byte. The first generated token, which a
  /// streamed answer can deliver later, is `ttftMs`, a field of its own.
  @Test func firstResponseByteIsReportedAsTimeToFirstByte() throws {
    var metrics = OpenRouterRequestMetrics(
      kind: .stream,
      route: "openrouter",
      transaction: Self.transaction(at: Date(timeIntervalSince1970: 1_000), reused: true),
      transactions: 1,
      total: 0.410
    )
    #expect(abs(try #require(metrics.ttfb) - 0.380) < 0.000_001)
    #expect(metrics.logLine().contains(" ttfbMs=380 ttftMs=- "))
    metrics.ttft = 0.612
    #expect(metrics.logLine().contains(" ttfbMs=380 ttftMs=612 "))
  }

  @Test func routeNamesTheGatewayClassNeverTheHost() throws {
    let custom = try #require(URL(string: "https://llm.internal.example.test/v1/chat/completions"))
    #expect(OpenRouterRequestMetrics.route(for: AppConfig.openrouterChatCompletions, local: false)
      == "openrouter")
    #expect(OpenRouterRequestMetrics.route(for: AppConfig.vercelGatewayChatCompletions, local: false)
      == "vercel")
    #expect(OpenRouterRequestMetrics.route(for: custom, local: false) == "custom")
    #expect(OpenRouterRequestMetrics.route(for: custom, local: true) == "local")
  }

  private static func expectNoRequestDetails(in line: String, port: UInt16) {
    for secret in [key, "Bearer", "Authorization", prompt, model, "Clean text", "127.0.0.1", "\(port)",
                   "chat/completions"] {
      #expect(!line.contains(secret), "\(secret) leaked into \(line)")
    }
  }

  @Test func chatRequestReportsItsNetworkTimingsWithoutRequestDetails() async throws {
    let server = try LocalWireServer(mode: .http(responseBody: Data(Self.answer.utf8)))
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    let data = try await Self.client(sink).postChat(to: url, body: Self.request(), timeout: 5)

    #expect(try OpenRouterLLMProvider.decodeContent(from: data) == "Clean text.")
    // The request itself is unchanged: the key still reaches the server.
    let head = try #require(server.httpRequests.first?.head.lowercased())
    #expect(head.contains("authorization: bearer \(Self.key)"))

    let metrics = try #require(await sink.first())
    #expect(metrics.kind == .chat)
    #expect(metrics.route == "custom")
    #expect(metrics.status == 200)
    #expect(metrics.connectionReused == false)
    #expect(metrics.transactions == 1)
    #expect(metrics.total > 0)
    #expect(try #require(metrics.tcp) >= 0)
    #expect(metrics.tls == nil)
    #expect(try #require(metrics.request) >= 0)
    let firstByte = try #require(metrics.ttfb)
    #expect(firstByte >= 0 && firstByte <= metrics.total)
    Self.expectNoRequestDetails(in: metrics.logLine(), port: port)
    #expect(sink.all.count == 1)
  }

  @Test func localRequestIsReportedAsLocalAndCarriesNoKey() async throws {
    let server = try LocalWireServer(mode: .http(responseBody: Data(Self.answer.utf8)))
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    _ = try await Self.client(sink).postChat(to: url, body: Self.request(), timeout: 5, local: true)

    let head = try #require(server.httpRequests.first?.head.lowercased())
    #expect(!head.contains("authorization"))
    let metrics = try #require(await sink.first())
    #expect(metrics.route == "local")
    #expect(metrics.status == 200)
    Self.expectNoRequestDetails(in: metrics.logLine(), port: port)
  }

  @Test func streamedRequestReportsItsNetworkTimings() async throws {
    let server = try LocalWireServer(mode: .http(responseBody: Data(Self.sse.utf8)))
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    var text = ""
    for try await piece in Self.client(sink).streamChat(to: url, body: Self.request(), timeout: 5) {
      text += piece
    }

    #expect(text == "Clean text.")
    let metrics = try #require(await sink.first())
    #expect(metrics.kind == .stream)
    #expect(metrics.status == 200)
    #expect(try #require(metrics.ttfb) >= 0)
    Self.expectNoRequestDetails(in: metrics.logLine(), port: port)
  }

  /// A failed request is timed too: its status is on the line and the error is still thrown.
  @Test func failedRequestIsStillReported() async throws {
    let body = Data(#"{"error":{"message":"upstream overloaded"}}"#.utf8)
    let server = try LocalWireServer(mode: .scripted([(status: 503, body: body)]))
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    await #expect(throws: ProviderError.self) {
      _ = try await Self.client(sink).postChat(to: url, body: Self.request(), timeout: 5)
    }

    let metrics = try #require(await sink.first())
    #expect(metrics.status == 503)
    // An error response has a first byte too, which is why the field is not called first token.
    #expect(try #require(metrics.ttfb) >= 0)
    #expect(metrics.logLine().contains(" ttfbMs="))
    #expect(!metrics.logLine().contains("overloaded"))
  }
}
