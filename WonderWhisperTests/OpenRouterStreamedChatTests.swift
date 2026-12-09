import Foundation
import Testing
@testable import WonderWhisper

/// The streamed chat request dictation cleanup uses: complete answers only, deadlines on
/// silence instead of on the whole answer, and one hedge. Every request goes to a loopback
/// server that scripts the stream; nothing leaves the machine.
struct OpenRouterStreamedChatTests {
  private typealias Server = ChatStreamStubServer

  private final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OpenRouterRequestMetrics] = []
    var all: [OpenRouterRequestMetrics] { lock.withLock { stored } }
    func add(_ metrics: OpenRouterRequestMetrics) { lock.withLock { stored.append(metrics) } }

    /// The metrics arrive on the session's delegate queue once a request's stream has closed.
    func wait(count: Int, timeout: TimeInterval = 20) async -> [OpenRouterRequestMetrics] {
      let deadline = Date().addingTimeInterval(timeout)
      while all.count < count, Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
      }
      return all
    }
  }

  private static func client(_ sink: Sink? = nil) -> OpenRouterHTTPClient {
    OpenRouterHTTPClient(
      apiKeyProvider: { "streamed-chat-placeholder-key" },
      session: URLSession(configuration: .ephemeral),
      metricsSink: sink.map { sink in { sink.add($0) } }
    )
  }

  private static func request() -> OpenRouterHTTPClient.ChatRequest {
    .init(
      model: "vendor/streamed-model",
      messages: [.init(role: "user", text: "tidy this sentence please", attachment: nil)],
      temperature: nil,
      provider: nil
    )
  }

  /// Generous limits: a test that is not about a deadline never meets one.
  private static func deadlines(
    firstToken: TimeInterval = 10, idle: TimeInterval = 10, hedgeAfter: TimeInterval? = nil
  ) -> ChatStreamDeadlines {
    ChatStreamDeadlines(firstToken: firstToken, idle: idle, hedgeAfter: hedgeAfter)
  }

  private static func server(_ responses: Server.Response...) async throws -> (Server, URL) {
    let server = try Server(responses)
    return (server, try await server.start())
  }

  private static let answer: [Server.Step] = [
    .send(Server.delta("Clean") + Server.delta(" text.")),
    .send(Server.finish() + Server.usage + Server.done),
    .end
  ]

  // MARK: - Completion, first token, reading through [DONE]

  /// The answer comes back at `finish_reason`, while the usage chunk and `[DONE]` are still
  /// on their way; the stream is then read to its end, so the connection is reused by the next
  /// request. `</OUTPUT>` in the text ends nothing.
  @Test func answerReturnsAtFinishReasonAndTheStreamIsReadThroughDone() async throws {
    let (server, url) = try await Self.server(
      .stream([
        .send(Server.comment),
        .wait(0.3),
        .send(Server.delta("<OUTPUT>Clean") + Server.delta(" text.</OUTPUT>")),
        .send(Server.delta(" Trailing words.")),
        .send(Server.finish()),
        .wait(1.0),
        .send(Server.usage + Server.done),
        .end
      ]),
      .stream(Self.answer)
    )
    defer { server.stop() }
    let sink = Sink()
    let client = Self.client(sink)

    let streamed = await client.completeStreamedChat(to: url, body: Self.request(), deadlines: Self.deadlines())

    #expect(try streamed.result.get() == "<OUTPUT>Clean text.</OUTPUT> Trailing words.")
    // Returned at `finish_reason`: the server has not sent `[DONE]` yet.
    #expect(server.finishedResponses.isEmpty)
    #expect(!streamed.report.hedged)
    #expect(try #require(streamed.report.firstToken) >= 0.25)

    // The client keeps reading: the response is written to its end and never abandoned.
    #expect(await server.wait { $0.finishedResponses.contains(0) })
    let first = try #require(await sink.wait(count: 1).first)
    #expect(server.abandonedRequests.isEmpty)
    #expect(first.kind == .stream)
    #expect(first.status == 200)
    // Headers and the keep-alive came at once; the first token 300 ms later.
    let firstByte = try #require(first.ttfb)
    let firstToken = try #require(first.ttft)
    #expect(firstToken >= 0.25)
    #expect(firstByte < 0.25)
    #expect(firstToken - firstByte >= 0.05)
    #expect(first.total >= 1.2)
    #expect(first.logLine().contains(" ttfbMs="))
    #expect(first.logLine().contains(" ttftMs="))
    #expect(!first.logLine().contains("ttftMs=-"))

    // A stream read to its end leaves its connection for the next request.
    let second = await client.completeStreamedChat(to: url, body: Self.request(), deadlines: Self.deadlines())
    #expect(try second.result.get() == "Clean text.")
    let metrics = await sink.wait(count: 2)
    #expect(metrics.count == 2)
    #expect(metrics.last?.connectionReused == true)
    #expect(server.connectionCount == 1)
  }

  /// A provider that only says `[DONE]` (no `finish_reason`) has finished too.
  @Test func doneWithoutAFinishReasonCompletesTheAnswer() async throws {
    let (server, url) = try await Self.server(
      .stream([.send(Server.delta("All of it.")), .send(Server.done), .end])
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    #expect(try streamed.result.get() == "All of it.")
  }

  /// An endpoint that ignores `stream` and answers with one JSON body still gives its answer:
  /// that body is whole or it does not decode. One cut off by `max_tokens` is refused.
  @Test func endpointThatAnswersInOnePieceIsStillUnderstood() async throws {
    func answer(_ reply: String) async throws -> StreamedChat {
      let wire = try LocalWireServer(mode: .http(responseBody: Data(reply.utf8)))
      let port = try await wire.start()
      defer { wire.stop() }
      let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
      return await Self.client().completeStreamedChat(
        to: url, body: Self.request(), deadlines: Self.deadlines()
      )
    }

    let whole = try await answer(
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."},"finish_reason":"stop"}]}"#
    )
    #expect(try whole.result.get() == "Clean text.")

    let cut = try await answer(
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean te"},"finish_reason":"length"}]}"#
    )
    #expect(throws: ChatStreamError.truncated(reason: "length")) { try cut.result.get() }

    let broken = try await answer(#"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean te"#)
    #expect(throws: OpenRouterStreamParser.StreamError.endedEarly) { try broken.result.get() }

    let failed = try await answer(#"{"error":{"code":429,"message":"Rate limited"}}"#)
    guard case .failure(ProviderError.http(let status, _)) = failed.result else {
      Issue.record("expected the body's own error")
      return
    }
    #expect(status == 429)
  }

  /// A one-piece body whose `finish_reason` is `error` is a failure, as it is in a stream:
  /// the text that came with it is never the answer, with or without content.
  @Test(arguments: [
    #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean te"},"finish_reason":"error"}]}"#,
    #"{"choices":[{"index":0,"message":{"role":"assistant","content":null},"finish_reason":"error"}]}"#
  ])
  func onePieceAnswerThatFinishedWithAnErrorIsAFailure(_ reply: String) async throws {
    let wire = try LocalWireServer(mode: .http(responseBody: Data(reply.utf8)))
    let port = try await wire.start()
    defer { wire.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    guard case .failure(ProviderError.http(let status, let message)) = streamed.result else {
      Issue.record("expected the provider error, not \(streamed.result)")
      return
    }
    #expect(status == 502)
    #expect(!message.contains("Clean te"))
    #expect(DictationCleanupOutcome(streamed.result) == .error)

    // The same answer as a stream fails the same way.
    let (server, streamURL) = try await Self.server(
      .stream([.send(Server.delta("Clean te")), .send(Server.finish("error")), .send(Server.done), .end])
    )
    defer { server.stop() }
    let asStream = await Self.client().completeStreamedChat(
      to: streamURL, body: Self.request(), deadlines: Self.deadlines()
    )
    guard case .failure(ProviderError.http(let streamStatus, let streamMessage)) = asStream.result else {
      Issue.record("expected the provider error from the stream")
      return
    }
    #expect(streamStatus == status)
    #expect(streamMessage == message)
  }

  /// A model that refused reasoning off is remembered only once the request without the field
  /// has produced an answer. A one-piece body that finished with `error` is not one: nothing
  /// is persisted, and the cleanup fails instead of returning the text that came with it.
  @Test func onePieceErrorFinishAfterARefusalRemembersNothing() async throws {
    let refusal =
      #"{"error":{"message":"Reasoning is mandatory for this endpoint and cannot be disabled.","code":400}}"#
    let failed =
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean te"},"finish_reason":"error"}]}"#
    let whole =
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."},"finish_reason":"stop"}]}"#
    let suite = "com.danekapoor.hermeswhisper.tests.streamed-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    func provider() -> OpenRouterLLMProvider {
      OpenRouterLLMProvider(
        client: OpenRouterHTTPClient(
          apiKeyProvider: { "streamed-chat-placeholder-key" },
          session: URLSession(configuration: .ephemeral),
          reasoningDefaults: defaults
        ),
        routingPrefProvider: { "auto" }
      )
    }
    func cleanup(_ url: URL, model: String) async -> StreamedCleanup {
      await provider().processStreamed(
        text: "tidy this up", userPrompt: "",
        settings: LLMSettings(endpoint: url, model: model, openRouterReasoning: .off),
        dictation: DictationCleanupRequest(transcriptWords: 3)
      )
    }

    let (server, url) = try await Self.server(.error(400, refusal), .stream([.send(failed), .end]))
    defer { server.stop() }
    let model = "vendor/one-piece-error-\(UUID().uuidString)"

    let answer = await cleanup(url, model: model)

    guard case .failure(ProviderError.http(let status, _)) = answer.result else {
      Issue.record("expected the provider error, not \(answer.result)")
      return
    }
    #expect(status == 502)
    #expect(server.requests.count == 2)
    #expect(!ChatReasoningSupport.rejectsOff(url: url, model: model, defaults: defaults))
    #expect(defaults.stringArray(forKey: ChatReasoningSupport.defaultsKey) == nil)

    // The control: the same refusal followed by a whole one-piece answer is remembered.
    let (good, goodURL) = try await Self.server(.error(400, refusal), .stream([.send(whole), .end]))
    defer { good.stop() }
    let goodModel = "vendor/one-piece-whole-\(UUID().uuidString)"
    let cleaned = await cleanup(goodURL, model: goodModel)
    #expect(try cleaned.result.get() == "Clean text.")
    #expect(ChatReasoningSupport.rejectsOff(url: goodURL, model: goodModel, defaults: defaults))
  }

  /// An answer that came as one JSON body was not streamed, so it has no first token: the
  /// moment the whole body arrived is not reported as one, in the report or in `[LLMNet]`.
  @Test func onePieceAnswerHasNoFirstTokenTime() async throws {
    let reply =
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."},"finish_reason":"stop"}]}"#
    let wire = try LocalWireServer(mode: .http(responseBody: Data(reply.utf8)))
    let port = try await wire.start()
    defer { wire.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    let streamed = await Self.client(sink).completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    #expect(try streamed.result.get() == "Clean text.")
    #expect(streamed.report.firstToken == nil)
    #expect(streamed.report.requestFirstToken == nil)
    #expect(!streamed.report.hedged)
    let metrics = try #require(await sink.wait(count: 1).first)
    #expect(metrics.kind == .stream)
    #expect(metrics.ttfb != nil)
    #expect(metrics.ttft == nil)
    #expect(metrics.logLine().contains(" ttftMs=- "))
  }

  /// The hedge delay is learned from streamed first tokens only. Eight one-piece answers
  /// leave it at the fallback; eight streamed ones from the same kind of server move it.
  @Test func onePieceAnswersDoNotTrainTheHedgeDelay() async throws {
    let reply =
      #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."},"finish_reason":"stop"}]}"#
    let provider = OpenRouterLLMProvider(
      client: Self.client(), routingPrefProvider: { "auto" }
    )
    func cleanups(_ url: URL, model: String) async throws -> [StreamedCleanup] {
      var answers: [StreamedCleanup] = []
      for _ in 0..<ChatFirstTokenBudget.minimumSamples {
        let answer = await provider.processStreamed(
          text: "tidy this up", userPrompt: "",
          settings: LLMSettings(endpoint: url, model: model),
          dictation: DictationCleanupRequest(transcriptWords: 3)
        )
        #expect(try answer.result.get() == "Clean text.")
        answers.append(answer)
      }
      return answers
    }

    let (plain, plainURL) = try await Self.server(.stream([.send(reply), .end]))
    defer { plain.stop() }
    let plainModel = "vendor/one-piece-\(UUID().uuidString)"
    let onePiece = try await cleanups(plainURL, model: plainModel)
    #expect(onePiece.allSatisfy { $0.report?.firstToken == nil })
    #expect(ChatFirstTokenBudget.hedgeDelay(url: plainURL, model: plainModel)
      == ChatFirstTokenBudget.fallback)

    let (stream, streamURL) = try await Self.server(.stream(Self.answer))
    defer { stream.stop() }
    let streamModel = "vendor/streamed-\(UUID().uuidString)"
    let streamed = try await cleanups(streamURL, model: streamModel)
    #expect(streamed.allSatisfy { $0.report?.firstToken != nil })
    #expect(ChatFirstTokenBudget.hedgeDelay(url: streamURL, model: streamModel)
      < ChatFirstTokenBudget.fallback)
  }

  /// A request that is not streamed has no first token to report.
  @Test func nonStreamedRequestHasNoFirstTokenTime() async throws {
    let reply = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."}}]}"#
    let wire = try LocalWireServer(mode: .http(responseBody: Data(reply.utf8)))
    let port = try await wire.start()
    defer { wire.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let sink = Sink()

    _ = try await Self.client(sink).postChat(to: url, body: Self.request(), timeout: 5)

    let metrics = try #require(await sink.wait(count: 1).first)
    #expect(metrics.ttfb != nil)
    #expect(metrics.ttft == nil)
    #expect(metrics.logLine().contains(" ttftMs=- "))
  }

  // MARK: - Idle timeout

  /// The limit is on silence, not on the answer: a stream four times longer than the idle
  /// timeout completes as long as chunks keep arriving.
  @Test func steadyStreamOutlastsTheIdleTimeout() async throws {
    var steps: [Server.Step] = []
    for index in 0..<12 {
      steps += [.send(Server.delta("w\(index) ")), .wait(0.2)]
    }
    steps += [.send(Server.finish() + Server.done), .end]
    let (server, url) = try await Self.server(.stream(steps))
    defer { server.stop() }
    let start = DictationClock.now()

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(firstToken: 0.6, idle: 0.6)
    )

    let text = try streamed.result.get()
    #expect(text == (0..<12).map { "w\($0) " }.joined())
    #expect(DictationClock.now() - start >= 2.2)
  }

  /// URLSession's resource limit applies to the whole response, however steadily it is
  /// arriving: under a one-second limit a healthy stream fails (and gives no partial text).
  /// The shared session's own limit is therefore kept far above any answer's length.
  @Test func sessionResourceLimitIsTheOnlyCapOnAHealthyStream() async throws {
    var steps: [Server.Step] = []
    for index in 0..<12 {
      steps += [.send(Server.delta("w\(index) ")), .wait(0.2)]
    }
    steps += [.send(Server.finish() + Server.done), .end]
    let (server, url) = try await Self.server(.stream(steps))
    defer { server.stop() }
    let capped = URLSessionConfiguration.ephemeral
    capped.timeoutIntervalForResource = 1
    let client = OpenRouterHTTPClient(
      apiKeyProvider: { "streamed-chat-placeholder-key" },
      session: URLSession(configuration: capped)
    )

    let streamed = await client.completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    #expect(throws: (any Error).self) { try streamed.result.get() }
    #expect(DictationCleanupOutcome(streamed.result) == .error)
    #expect(OpenRouterHTTPClient.sessionResourceLimit >= 3_600)
    #expect(OpenRouterHTTPClient.session.configuration.timeoutIntervalForResource
      == OpenRouterHTTPClient.sessionResourceLimit)
  }

  /// The 10-second cap on the whole answer is gone: with the deadlines a 10-second timeout
  /// gives, an answer that takes longer than 10 seconds to arrive is still complete.
  @Test(.timeLimit(.minutes(1)))
  func answerLongerThanTenSecondsCompletesUnderTheDefaultTimeout() async throws {
    var steps: [Server.Step] = []
    for index in 0..<21 {
      steps += [.send(Server.delta("s\(index) ")), .wait(0.5)]
    }
    steps += [.send(Server.finish() + Server.usage + Server.done), .end]
    let (server, url) = try await Self.server(.stream(steps))
    defer { server.stop() }
    let deadlines = OpenRouterLLMProvider.streamDeadlines(
      timeout: 10, hedgeDelay: ChatFirstTokenBudget.fallback
    )
    #expect(deadlines == ChatStreamDeadlines(firstToken: 10, idle: 10, hedgeAfter: 2.5))
    let start = DictationClock.now()

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: deadlines
    )

    #expect(try streamed.result.get() == (0..<21).map { "s\($0) " }.joined())
    #expect(DictationClock.now() - start > 10)
    #expect(!streamed.report.hedged)
    #expect(server.requests.count == 1)
  }

  /// An answer that stops arriving is given up after the idle timeout, and its text is not
  /// returned. Keep-alive comments are not the answer arriving.
  @Test func stalledStreamTimesOutEvenWhileKeepAlivesArrive() async throws {
    var steps: [Server.Step] = [.send(Server.delta("Half an ans"))]
    for _ in 0..<20 {
      steps += [.wait(0.1), .send(Server.comment)]
    }
    steps.append(.stall)
    let (server, url) = try await Self.server(.stream(steps))
    defer { server.stop() }
    let start = DictationClock.now()

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(firstToken: 5, idle: 0.4)
    )

    #expect(throws: ChatStreamError.stalled) { try streamed.result.get() }
    let elapsed = DictationClock.now() - start
    #expect(elapsed >= 0.35 && elapsed < 1.8)
    #expect(streamed.report.firstToken != nil)
    // The request is cancelled, not left open.
    #expect(await server.wait { $0.abandonedRequests.contains(0) })
  }

  /// No content token at all: the first-token deadline ends the request.
  @Test func missingFirstTokenTimesOut() async throws {
    let (server, url) = try await Self.server(.stream([.send(Server.comment), .stall]))
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(firstToken: 0.4, idle: 5)
    )

    #expect(throws: ChatStreamError.noFirstToken) { try streamed.result.get() }
    #expect(streamed.report.firstToken == nil)
    #expect(server.requests.count == 1)
  }

  // MARK: - First-token hedge

  /// The first request sends nothing: after the hedge delay one identical request starts,
  /// its answer is kept, and the stalled request is cancelled. There is never a third.
  @Test func stalledFirstRequestIsHedgedOnceAndTheFasterAnswerWins() async throws {
    let (server, url) = try await Self.server(
      .stream([.send(Server.comment), .stall]),
      .stream(Self.answer)
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(hedgeAfter: 0.3)
    )

    #expect(try streamed.result.get() == "Clean text.")
    #expect(streamed.report.hedged)
    #expect(streamed.report.hedgeWon)
    let hedgeStart = try #require(streamed.report.hedgeStartedAfter)
    #expect(hedgeStart >= 0.28)
    let firstToken = try #require(streamed.report.firstToken)
    #expect(firstToken >= hedgeStart)
    #expect(try #require(streamed.report.requestFirstToken) < firstToken)

    // The slower request is closed by the client; the kept one is read to its end.
    #expect(await server.wait { $0.abandonedRequests == [0] && $0.finishedResponses == [1] })
    try? await Task.sleep(nanoseconds: 500_000_000)
    let requests = server.requests
    #expect(requests.count == 2)
    // The hedge is the same request, field for field.
    let bodies = requests.map { (try? JSONSerialization.jsonObject(with: $0.body)) as? NSDictionary }
    #expect(bodies.first == bodies.last)
    #expect(bodies.first??["stream"] as? Bool == true)
  }

  /// The hedge starts, but the first request answers before it: the first answer is kept and
  /// the hedge is the one cancelled.
  @Test func slowFirstRequestStillWinsWhenItAnswersFirst() async throws {
    let (server, url) = try await Self.server(
      .stream([.wait(0.7)] + Self.answer),
      .stream([.send(Server.comment), .stall])
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(hedgeAfter: 0.3)
    )

    #expect(try streamed.result.get() == "Clean text.")
    #expect(streamed.report.hedged)
    #expect(!streamed.report.hedgeWon)
    #expect(streamed.report.requestFirstToken == streamed.report.firstToken)
    #expect(await server.wait { $0.abandonedRequests == [1] && $0.finishedResponses == [0] })
    #expect(server.requests.count == 2)
  }

  /// A first token inside the hedge delay means one request, however long the answer takes.
  @Test func answerThatStartsInTimeIsNeverHedged() async throws {
    let (server, url) = try await Self.server(
      .stream([
        .send(Server.delta("Slow")), .wait(0.6), .send(Server.delta(" answer.")),
        .send(Server.finish() + Server.done), .end
      ])
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(hedgeAfter: 0.3)
    )

    #expect(try streamed.result.get() == "Slow answer.")
    #expect(!streamed.report.hedged)
    try? await Task.sleep(nanoseconds: 400_000_000)
    #expect(server.requests.count == 1)
  }

  /// A request that fails outright is not sent again: the failure comes back at once.
  @Test func failedRequestIsNotRetried() async throws {
    let (server, url) = try await Self.server(
      .error(503, #"{"error":{"message":"upstream overloaded"}}"#), .stream(Self.answer)
    )
    defer { server.stop() }
    let start = DictationClock.now()

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(hedgeAfter: 2)
    )

    guard case .failure(ProviderError.http(let status, _)) = streamed.result else {
      Issue.record("expected the 503")
      return
    }
    #expect(status == 503)
    #expect(DictationClock.now() - start < 1.5)
    #expect(!streamed.report.hedged)
    #expect(server.requests.count == 1)
  }

  // MARK: - Partial answers are failures

  /// The stream closes after some text, before `finish_reason` or `[DONE]`.
  @Test func streamThatEndsEarlyIsAFailure() async throws {
    let (server, url) = try await Self.server(.stream([.send(Server.delta("Half an ans")), .end]))
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines(hedgeAfter: 2)
    )

    #expect(throws: OpenRouterStreamParser.StreamError.endedEarly) { try streamed.result.get() }
    #expect(DictationCleanupOutcome(streamed.result) == .endedEarly)
    // Text had arrived, so this is not a late first token: nothing is sent again.
    #expect(server.requests.count == 1)
  }

  /// The model ran out of tokens: what arrived is not the answer, `[DONE]` or not.
  @Test(arguments: ["length", "content_filter"])
  func truncatedAnswerIsAFailure(_ reason: String) async throws {
    let (server, url) = try await Self.server(
      .stream([
        .send(Server.delta("Half an ans")), .send(Server.finish(reason) + Server.usage + Server.done),
        .end
      ])
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    #expect(throws: ChatStreamError.truncated(reason: reason)) { try streamed.result.get() }
    #expect(DictationCleanupOutcome(streamed.result) == .truncated)
  }

  /// An error event after text has arrived fails the answer too.
  @Test func errorEventPartWayIsAFailure() async throws {
    let failure = "data: {\"error\":{\"code\":502,\"message\":\"provider disconnected\"}}\n\n"
    let (server, url) = try await Self.server(
      .stream([.send(Server.delta("Half")), .send(failure), .send(Server.done), .end])
    )
    defer { server.stop() }

    let streamed = await Self.client().completeStreamedChat(
      to: url, body: Self.request(), deadlines: Self.deadlines()
    )

    guard case .failure(ProviderError.http(let status, _)) = streamed.result else {
      Issue.record("expected the provider error")
      return
    }
    #expect(status == 502)
    #expect(DictationCleanupOutcome(streamed.result) == .error)
  }

  /// Cancelling the caller ends the request instead of leaving it open.
  @Test func cancellingTheCallerCancelsTheRequest() async throws {
    let (server, url) = try await Self.server(.stream([.send(Server.delta("Half")), .stall]))
    defer { server.stop() }
    let client = Self.client()
    let call = Task {
      await client.completeStreamedChat(to: url, body: Self.request(), deadlines: Self.deadlines())
    }
    #expect(await server.wait { $0.requests.count == 1 })

    call.cancel()
    let streamed = await call.value

    #expect(throws: CancellationError.self) { try streamed.result.get() }
    #expect(await server.wait { $0.abandonedRequests.contains(0) })
  }

  // MARK: - Parser and the measured hedge delay

  @Test func parserReportsTheFinishReasonAndWhichLinesAreData() {
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"choices":[{"delta":{"content":"end."},"finish_reason":"stop"}]}"#
    ) == .finished("end.", reason: "stop"))
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#
    ) == .finished("", reason: "length"))
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"choices":[],"usage":{"total_tokens":17}}"#
    ) == .ignore)
    #expect(OpenRouterStreamParser.isDataLine(#"data: {"choices":[]}"#))
    #expect(OpenRouterStreamParser.isDataLine("data: [DONE]"))
    #expect(!OpenRouterStreamParser.isDataLine(": OPENROUTER PROCESSING"))
    #expect(!OpenRouterStreamParser.isDataLine(""))
    #expect(OpenRouterStreamParser.isTruncation("length"))
    #expect(OpenRouterStreamParser.isTruncation("content_filter"))
    #expect(!OpenRouterStreamParser.isTruncation("stop"))
  }

  /// The hedge delay follows what the model usually does: a fixed guess until there are
  /// enough answers, then the 95th percentile with room, never under the floor.
  @Test func hedgeDelayIsMeasuredFromRecentFirstTokenTimes() {
    #expect(ChatFirstTokenBudget.hedgeDelay(for: []) == ChatFirstTokenBudget.fallback)
    #expect(ChatFirstTokenBudget.hedgeDelay(for: Array(repeating: 0.4, count: 7))
      == ChatFirstTokenBudget.fallback)
    // A fast model: hedged as soon as it is clearly late, but not sooner than the floor.
    #expect(ChatFirstTokenBudget.hedgeDelay(for: Array(repeating: 0.4, count: 8))
      == ChatFirstTokenBudget.floor)
    // A model that is normally slow is not hedged on every dictation.
    let slow = Array(repeating: 4.0, count: 20)
    #expect(ChatFirstTokenBudget.hedgeDelay(for: slow) == 5.0)
    // One outlier in twenty does not set the delay; the 95th percentile does.
    let mostlyFast = Array(repeating: 1.0, count: 18) + [2.0, 30.0]
    #expect(ChatFirstTokenBudget.hedgeDelay(for: mostlyFast) == 2.5)
  }

  @Test func hedgeDelayIsKeptPerGatewayAndModel() throws {
    let url = try #require(URL(string: "https://budget.example.test/v1/chat/completions"))
    let model = "vendor/budget-\(UUID().uuidString)"
    #expect(ChatFirstTokenBudget.hedgeDelay(url: url, model: model) == ChatFirstTokenBudget.fallback)
    for _ in 0..<30 { ChatFirstTokenBudget.record(4.0, url: url, model: model) }
    #expect(ChatFirstTokenBudget.hedgeDelay(url: url, model: model) == 5.0)
    #expect(ChatFirstTokenBudget.hedgeDelay(url: url, model: model + "-other")
      == ChatFirstTokenBudget.fallback)
  }

  /// A hedge that could not start before the first-token deadline is not scheduled.
  @Test func streamDeadlinesUseTheTimeoutForSilenceOnly() {
    #expect(OpenRouterLLMProvider.streamDeadlines(timeout: 10, hedgeDelay: 2.5)
      == ChatStreamDeadlines(firstToken: 10, idle: 10, hedgeAfter: 2.5))
    #expect(OpenRouterLLMProvider.streamDeadlines(timeout: 5, hedgeDelay: 6).hedgeAfter == nil)
  }
}
