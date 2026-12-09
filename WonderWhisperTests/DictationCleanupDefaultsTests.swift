import Foundation
import Testing
@testable import WonderWhisper

/// Dictation cleanup's own request defaults: reasoning off unless a level was picked (with a
/// remembered fallback for models that refuse it), speed-sorted routing that follows the
/// transcript's length unless a routing was picked, and never a `max_tokens`. Requests go to a
/// loopback server or to the replay harness's stub.
struct DictationCleanupDefaultsTests {
  private typealias Server = ChatStreamStubServer
  private typealias Harness = DictationReplayHarness

  private static let answer: [Server.Step] = [
    .send(Server.delta("<OUTPUT>Clean text.</OUTPUT>")),
    .send(Server.finish() + Server.usage + Server.done),
    .end
  ]
  private static let refusal =
    #"{"error":{"message":"Reasoning is mandatory for this endpoint and cannot be disabled.","code":400}}"#

  /// A scratch defaults suite, removed when the test ends. Never the app's own defaults.
  private final class Scratch {
    let name = "com.danekapoor.hermeswhisper.tests.reasoning-\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: name) ?? .standard }
    deinit { UserDefaults().removePersistentDomain(forName: name) }
  }

  private static func provider(defaults: UserDefaults, routing: String = "auto") -> OpenRouterLLMProvider {
    OpenRouterLLMProvider(
      client: OpenRouterHTTPClient(
        apiKeyProvider: { "cleanup-defaults-placeholder-key" },
        session: URLSession(configuration: .ephemeral),
        reasoningDefaults: defaults
      ),
      routingPrefProvider: { routing }
    )
  }

  private static func settings(
    _ url: URL, model: String, reasoning: OpenRouterReasoningMode = .off
  ) -> LLMSettings {
    LLMSettings(endpoint: url, model: model, systemPrompt: "Clean it.", openRouterReasoning: reasoning)
  }

  private static func json(_ body: Data) -> [String: Any] {
    ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
  }

  private static func effort(_ request: Server.Request) -> String? {
    (json(request.body)["reasoning"] as? [String: Any])?["effort"] as? String
  }

  private static func sort(_ body: Data) -> String? {
    (json(body)["provider"] as? [String: Any])?["sort"] as? String
  }

  private static func dictationPrompt() -> PromptConfiguration {
    PromptConfiguration(
      id: SimplePromptKind.dictation.promptID, name: "Dictation", systemPrompt: "", userPrompt: ""
    )
  }

  // MARK: - Reasoning off by default

  /// The setting nobody changed (`omit`) means reasoning off for the dictation prompt. A level
  /// the user picked, globally or on the prompt, is kept, and other prompts are untouched.
  @Test func dictationCleanupDefaultsToReasoningOffUnlessALevelWasPicked() {
    let dictation = Self.dictationPrompt()
    let command = PromptConfiguration(
      id: SimplePromptKind.command.promptID, name: "Command", systemPrompt: "", userPrompt: ""
    )
    func resolved(_ global: OpenRouterReasoningMode, _ prompt: PromptConfiguration?) -> OpenRouterReasoningMode {
      DictationViewModel.resolvedOpenRouterReasoning(global: global, prompt: prompt)
    }

    #expect(resolved(.omit, dictation) == .off)
    for picked in [OpenRouterReasoningMode.off, .minimal, .low, .medium] {
      #expect(resolved(picked, dictation) == picked)
    }
    #expect(resolved(.omit, command) == .omit)
    #expect(resolved(.omit, nil) == .omit)
    // A level set on the prompt itself wins as it is, `omit` included.
    var pinned = dictation
    pinned.openrouterReasoningOverride = .omit
    #expect(resolved(.low, pinned) == .omit)
    pinned.openrouterReasoningOverride = .medium
    #expect(resolved(.omit, pinned) == .medium)

    #expect(OpenRouterReasoningMode.omit.forDictationCleanup == .off)
    #expect(OpenRouterReasoningMode.low.forDictationCleanup == .low)
  }

  /// Reasoning off is `effort: none` on OpenRouter and nothing at all on the other gateways.
  @Test func reasoningOffIsSentAsEffortNone() throws {
    let options = OpenRouterLLMProvider.gatewayRequestOptions(
      endpoint: AppConfig.openrouterChatCompletions, routingPref: "auto", reasoningMode: .off
    )
    #expect(options.reasoning?.effort == "none")
    #expect(options.reasoning?.exclude == true)
    let omitted = OpenRouterLLMProvider.gatewayRequestOptions(
      endpoint: AppConfig.openrouterChatCompletions, routingPref: "auto", reasoningMode: .omit
    )
    #expect(omitted.reasoning == nil)
  }

  /// A model that refuses reasoning off is sent the request once more without the field, the
  /// dictation still gets its cleanup, and the refusal is remembered in UserDefaults: later
  /// requests, from any client, skip the refused one.
  @Test func refusedReasoningOffRetriesOnceAndIsRememberedAcrossClients() async throws {
    let server = try Server([.error(400, Self.refusal), .stream(Self.answer)])
    let url = try await server.start()
    defer { server.stop() }
    let scratch = Scratch()
    let model = "vendor/always-thinks-\(UUID().uuidString)"
    let dictation = DictationCleanupRequest(transcriptWords: 4)

    let first = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "tidy this up", userPrompt: "", settings: Self.settings(url, model: model),
      dictation: dictation
    )

    #expect(try first.result.get() == "Clean text.")
    #expect(server.requests.count == 2)
    #expect(server.requests.map(Self.effort) == ["none", nil])
    #expect(Self.json(server.requests[1].body)["reasoning"] == nil)
    // Everything else in the retried request is as it was sent.
    var refused = Self.json(server.requests[0].body)
    refused["reasoning"] = nil
    #expect(NSDictionary(dictionary: refused) == NSDictionary(dictionary: Self.json(server.requests[1].body)))

    // Remembered in the defaults store itself, not in the client that saw the refusal.
    #expect(ChatReasoningSupport.rejectsOff(url: url, model: model, defaults: scratch.defaults))
    #expect(scratch.defaults.stringArray(forKey: ChatReasoningSupport.defaultsKey)?.count == 1)
    let later = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "tidy this too", userPrompt: "", settings: Self.settings(url, model: model),
      dictation: dictation
    )
    #expect(try later.result.get() == "Clean text.")
    #expect(server.requests.count == 3)
    #expect(Self.effort(server.requests[2]) == nil)

    // Only reasoning off is dropped, and only for that model.
    _ = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "think a little", userPrompt: "",
      settings: Self.settings(url, model: model, reasoning: .low), dictation: dictation
    )
    _ = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "another model", userPrompt: "",
      settings: Self.settings(url, model: model + "-other"), dictation: dictation
    )
    #expect(server.requests.suffix(2).map(Self.effort) == ["low", "none"])
  }

  /// The request that is not streamed has the same fallback.
  @Test func refusedReasoningOffRetriesOnceWhenNotStreamed() async throws {
    let reply = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."}}]}"#
    let wire = try LocalWireServer(mode: .scripted([
      (status: 400, body: Data(Self.refusal.utf8)), (status: 200, body: Data(reply.utf8))
    ]))
    let port = try await wire.start()
    defer { wire.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions"))
    let scratch = Scratch()
    let model = "vendor/always-thinks-\(UUID().uuidString)"

    let text = try await Self.provider(defaults: scratch.defaults).process(
      text: "tidy this up", userPrompt: "", settings: Self.settings(url, model: model)
    )

    #expect(text == "Clean text.")
    let sent = wire.httpRequests.map { (Self.json($0.body)["reasoning"] as? [String: Any])?["effort"] as? String }
    #expect(sent == ["none", nil])
    #expect(ChatReasoningSupport.rejectsOff(url: url, model: model, defaults: scratch.defaults))
  }

  /// Nothing is remembered unless the request without the field worked, and a 400 about
  /// something else is not retried at all.
  @Test func refusalIsRememberedOnlyAfterTheRetryWorked() async throws {
    let scratch = Scratch()
    let dictation = DictationCleanupRequest(transcriptWords: 4)

    let failing = try Server([.error(400, Self.refusal), .error(500, #"{"error":{"message":"down"}}"#)])
    let failingURL = try await failing.start()
    defer { failing.stop() }
    let unlucky = "vendor/unlucky-\(UUID().uuidString)"
    let failed = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "tidy", userPrompt: "", settings: Self.settings(failingURL, model: unlucky),
      dictation: dictation
    )
    #expect(throws: ProviderError.self) { try failed.result.get() }
    #expect(failing.requests.count == 2)
    #expect(!ChatReasoningSupport.rejectsOff(url: failingURL, model: unlucky, defaults: scratch.defaults))

    let unrelated = try Server([
      .error(400, #"{"error":{"message":"maximum context length exceeded"}}"#), .stream(Self.answer)
    ])
    let unrelatedURL = try await unrelated.start()
    defer { unrelated.stop() }
    let plain = "vendor/plain-\(UUID().uuidString)"
    let refused = await Self.provider(defaults: scratch.defaults).processStreamed(
      text: "tidy", userPrompt: "", settings: Self.settings(unrelatedURL, model: plain),
      dictation: dictation
    )
    #expect(throws: ProviderError.self) { try refused.result.get() }
    #expect(unrelated.requests.count == 1)
    #expect(scratch.defaults.stringArray(forKey: ChatReasoningSupport.defaultsKey) == nil)
  }

  @Test func rememberedRefusalsAreCappedAndKeptPerGatewayAndModel() throws {
    let scratch = Scratch()
    let defaults = scratch.defaults
    let url = try #require(URL(string: "https://gateway.example.test/v1/chat/completions"))
    let other = try #require(URL(string: "https://other.example.test/v1/chat/completions"))

    ChatReasoningSupport.markRejected(url: url, model: "Vendor/Thinker", defaults: defaults)
    #expect(ChatReasoningSupport.rejectsOff(url: url, model: "vendor/thinker", defaults: defaults))
    #expect(!ChatReasoningSupport.rejectsOff(url: other, model: "vendor/thinker", defaults: defaults))
    #expect(!ChatReasoningSupport.rejectsOff(url: url, model: "vendor/plain", defaults: defaults))

    for index in 0..<ChatReasoningSupport.capacity {
      ChatReasoningSupport.markRejected(url: url, model: "vendor/m\(index)", defaults: defaults)
    }
    #expect(defaults.stringArray(forKey: ChatReasoningSupport.defaultsKey)?.count == ChatReasoningSupport.capacity)
    // The oldest was dropped to make room.
    #expect(!ChatReasoningSupport.rejectsOff(url: url, model: "vendor/thinker", defaults: defaults))
    #expect(ChatReasoningSupport.rejectsOff(url: url, model: "vendor/m0", defaults: defaults))
  }

  // MARK: - Routing follows the transcript's length

  /// "auto" (nothing chosen) sorts by speed: latency up to 150 words, throughput above. A
  /// routing the user chose is never changed.
  @Test func automaticRoutingSwitchesOnTranscriptLength() {
    func routing(_ preference: String, _ words: Int) -> String {
      OpenRouterLLMProvider.dictationRouting(preference: preference, transcriptWords: words)
    }
    #expect(OpenRouterLLMProvider.throughputRoutingWordThreshold == 150)
    #expect(routing("auto", 1) == "latency")
    #expect(routing("auto", 150) == "latency")
    #expect(routing("auto", 151) == "throughput")
    #expect(routing("Auto", 400) == "throughput")
    #expect(routing("", 12) == "latency")
    // Explicit choices, short or long.
    #expect(routing("latency", 900) == "latency")
    #expect(routing("throughput", 3) == "throughput")
    #expect(routing("price", 900) == "price")
  }

  @Test func transcriptWordsAreCountedOnWhitespace() {
    #expect(DictationCleanupRequest(transcript: "").transcriptWords == 0)
    #expect(DictationCleanupRequest(transcript: "  one two\nthree\t four  ").transcriptWords == 4)
    let long = Array(repeating: "word", count: 151).joined(separator: " ")
    #expect(DictationCleanupRequest(transcript: long).transcriptWords == 151)
  }

  /// What reaches the gateway: the sort for a dictation, the user's own routing when there is
  /// one, no provider preference for a request that is not dictation cleanup, and never a
  /// `max_tokens`.
  @Test func requestCarriesTheResolvedRoutingAndNoMaxTokens() async throws {
    let server = try Server([.stream(Self.answer)])
    let url = try await server.start()
    defer { server.stop() }
    let scratch = Scratch()
    let settings = Self.settings(url, model: "vendor/router-\(UUID().uuidString)", reasoning: .omit)
    func send(routing: String, words: Int?) async {
      _ = await Self.provider(defaults: scratch.defaults, routing: routing).processStreamed(
        text: "tidy this up", userPrompt: "", settings: settings,
        dictation: words.map(DictationCleanupRequest.init(transcriptWords:))
      )
    }

    await send(routing: "auto", words: 150)
    await send(routing: "auto", words: 151)
    await send(routing: "latency", words: 600)
    await send(routing: "throughput", words: 5)
    await send(routing: "auto", words: nil)

    let bodies = server.requests.map(\.body)
    #expect(bodies.map(Self.sort) == ["latency", "throughput", "latency", "throughput", nil])
    #expect(Self.json(bodies[4])["provider"] == nil)
    for body in bodies {
      let sent = Self.json(body)
      #expect(sent["max_tokens"] == nil)
      #expect(sent["max_completion_tokens"] == nil)
      #expect(sent["stream"] as? Bool == true)
    }
  }

  // MARK: - Through the controller

  /// Dictates through the controller with the built-in dictation prompt, as the app does.
  private static func dictate(_ harness: Harness, prompt: PromptConfiguration?) async {
    await harness.controller.toggle(userPrompt: "", activePrompt: prompt)
    await harness.controller.finish(userPrompt: "", activePrompt: prompt)
  }

  /// A live dictation's cleanup is one streamed request whose routing follows the transcript.
  @Test(arguments: [(150, "latency"), (151, "throughput")])
  func liveDictationRoutesByTranscriptLength(_ words: Int, _ expected: String) async throws {
    var script = Harness.Script()
    script.transcript = Array(repeating: "word", count: words).joined(separator: " ")
    script.llmAnswer = "Cleaned."
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    await Self.dictate(harness, prompt: Self.dictationPrompt())

    #expect(harness.inserter.inserted == ["Cleaned. "])
    let bodies = harness.chat.requestBodies
    #expect(bodies.count == 1)
    #expect(Self.sort(bodies[0]) == expected)
    #expect(Self.json(bodies[0])["stream"] as? Bool == true)
    #expect(Self.json(bodies[0])["max_tokens"] == nil)
  }

  /// A prompt that is not dictation cleanup keeps automatic routing as it was: no preference.
  @Test func otherPromptsKeepAutomaticRouting() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Answer."
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    await Self.dictate(harness, prompt: nil)

    let body = try #require(harness.chat.requestBodies.first)
    #expect(Self.json(body)["provider"] == nil)
    #expect(Self.json(body)["stream"] as? Bool == true)
  }

  /// A complete streamed answer is pasted, and the timing line says how the request went.
  @Test func completeStreamedAnswerIsPastedAndReported() async throws {
    var script = Harness.Script()
    script.transcript = "um send the notes"
    script.llmAnswer = "Send the notes."
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.inserted == ["Send the notes. "])
    let timings = try #require(run.timings)
    #expect(timings.llmOutcome == .ok)
    #expect(timings.llmHedged == false)
    let firstToken = try #require(timings.llmFirstToken)
    let wholeRequest = try #require(timings.llm)
    #expect(firstToken >= 0 && firstToken <= wholeRequest + 0.001)
    let line = timings.logLine()
    #expect(line.contains(" llmOutcome=ok "))
    #expect(line.contains(" llmHedged=0 "))
    #expect(line.contains(" llmTtftMs="))
    #expect(!line.contains("llmTtftMs=-"))
    let network = try #require(await harness.networkMetrics(count: 1).first)
    #expect(network.kind == .stream)
    #expect(network.ttft != nil)
  }

  /// Partial text is never pasted. A stream that closed early, or a model that ran out of
  /// tokens, pastes the raw transcript, exactly as a failed request does.
  @Test(arguments: [
    (DictationReplayHarness.StreamEnding.endedEarly, DictationCleanupOutcome.endedEarly),
    (DictationReplayHarness.StreamEnding.length, DictationCleanupOutcome.truncated)
  ])
  func partialAnswerFallsBackToTheRawTranscript(
    _ ending: DictationReplayHarness.StreamEnding, _ outcome: DictationCleanupOutcome
  ) async throws {
    var script = Harness.Script()
    script.transcript = "ship the build on friday"
    script.llmAnswer = "Ship the build on"
    script.llmStreamEnding = ending
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.inserted == ["ship the build on friday "])
    #expect(run.state == .idle)
    let timings = try #require(run.timings)
    #expect(timings.outcome == "pasteIssued")
    #expect(timings.llmOutcome == outcome)
    #expect(timings.logLine().contains(" llmOutcome=\(outcome.rawValue) "))
    // One request: text had arrived, so nothing was sent again.
    #expect(harness.chat.requestBodies.count == 1)
  }

  /// A request that fails outright still pastes the raw transcript, after one request.
  @Test func failedRequestFallsBackToTheRawTranscript() async throws {
    var script = Harness.Script()
    script.transcript = "ship the build on friday"
    script.llmAnswer = "unused"
    script.llmStatus = 503
    let harness = try await Harness.make(script)
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    #expect(run.inserted == ["ship the build on friday "])
    #expect(run.timings?.llmOutcome == .error)
    #expect(run.timings?.llmHedged == false)
    #expect(harness.chat.requestBodies.count == 1)
  }

  /// With cleanup off there is no request and nothing to report about one.
  @Test func cleanupOffReportsNoRequest() async throws {
    let harness = try await Harness.make(Harness.Script())
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    let line = try #require(run.timings).logLine()
    #expect(line.contains(" llmMs=- llmTtftMs=- llmHedged=- llmOutcome=- "))
    #expect(harness.chat.requestBodies.isEmpty)
  }
}
