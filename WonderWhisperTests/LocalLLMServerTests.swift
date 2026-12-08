import Foundation
import Testing
@testable import WonderWhisper

/// Local model server cleanup against a fake OpenAI-compatible server on an ephemeral loopback
/// port. Serialized because the configured base URL is a shared test default.
@Suite(.serialized)
struct LocalLLMServerTests {
  private static let answer = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"Clean text."}}]}"#

  private func reply(_ text: String) -> Data { Data(text.utf8) }

  /// Starts a fake server, points the local base URL at it, and restores the default after.
  private func withServer(
    _ responses: [(status: Int, body: Data)],
    _ body: (LocalWireServer, URL) async throws -> Void
  ) async throws {
    let server = try LocalWireServer(mode: .scripted(responses))
    let port = try await server.start()
    let base = try #require(URL(string: "http://127.0.0.1:\(port)/v1"))
    AppConfig.defaults.set(base.absoluteString, forKey: LocalLLMServer.baseURLKey)
    defer {
      server.stop()
      AppConfig.defaults.removeObject(forKey: LocalLLMServer.baseURLKey)
    }
    try await body(server, base)
  }

  private func cleanup(
    model: String,
    endpoint: URL = AppConfig.openrouterChatCompletions,
    key: String? = nil
  ) async throws -> String {
    let provider = OpenRouterLLMProvider(
      client: OpenRouterHTTPClient(apiKeyProvider: { key }), routingPrefProvider: { "latency" }
    )
    let settings = LLMSettings(
      endpoint: endpoint,
      model: model,
      systemPrompt: "Clean the transcript.",
      timeout: 5,
      temperature: 0.2,
      openRouterReasoning: .off
    )
    return try await provider.process(
      text: "um hello there", userPrompt: "", settings: settings, isDictationCleanup: true
    )
  }

  private func json(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
  }

  @Test func baseURLAllowsPlainHTTPOnlyToThisMac() {
    #expect(LocalLLMServer.validatedBase("http://127.0.0.1:11434/v1/")?.absoluteString
      == "http://127.0.0.1:11434/v1")
    #expect(LocalLLMServer.validatedBase("http://localhost:1234/v1") != nil)
    #expect(LocalLLMServer.validatedBase("http://[::1]:1234/v1") != nil)
    #expect(LocalLLMServer.validatedBase("https://models.example.test/v1") != nil)
    #expect(LocalLLMServer.validatedBase("http://192.168.1.20:11434/v1") == nil)
    #expect(LocalLLMServer.validatedBase("http://models.example.test/v1") == nil)
    #expect(LocalLLMServer.validatedBase("ftp://127.0.0.1/v1") == nil)
    #expect(LocalLLMServer.validatedBase("not a url") == nil)
    #expect(LocalLLMServer.validatedBase("http://127.0.0.1:11434/v1#tag") == nil)
    #expect(LocalLLMServer.validatedBase("http://127.0.0.1:65536/v1") == nil)
  }

  @Test func routeUsesTheConfiguredServerAndStripsThePrefix() {
    AppConfig.defaults.set("http://localhost:1234/v1", forKey: LocalLLMServer.baseURLKey)
    defer { AppConfig.defaults.removeObject(forKey: LocalLLMServer.baseURLKey) }
    let route = AppConfig.llmRoute(for: "local:qwen2.5:1.5b")
    #expect(route.endpoint.absoluteString == "http://localhost:1234/v1/chat/completions")
    #expect(route.requestModel == "qwen2.5:1.5b")
    #expect(route.keyAlias == LocalLLMServer.keyAlias)
  }

  @Test func storedNonLoopbackHTTPFallsBackToTheDefault() {
    AppConfig.defaults.set("http://192.168.1.20:11434/v1", forKey: LocalLLMServer.baseURLKey)
    defer { AppConfig.defaults.removeObject(forKey: LocalLLMServer.baseURLKey) }
    #expect(LocalLLMServer.baseURL().absoluteString == LocalLLMServer.defaultBaseURL)
  }

  @Test func cleanupNeedsNoKeyAndSendsNoGatewayFields() async throws {
    try await withServer([(200, reply(Self.answer))]) { server, _ in
      let output = try await cleanup(model: "local:llama3.2:1b")
      #expect(output == "Clean text.")
      let request = try #require(server.httpRequests.first)
      let head = request.head.lowercased()
      #expect(head.hasPrefix("post /v1/chat/completions "))
      #expect(!head.contains("authorization:"))
      #expect(!head.contains("x-title:"))
      #expect(!head.contains("referer:"))
      let body = json(request.body)
      #expect(body["model"] as? String == "llama3.2:1b")
      #expect(body["provider"] == nil)
      #expect(body["reasoning"] == nil)
    }
  }

  @Test func leakedThinkBlockIsDroppedAsForCloudModels() async throws {
    let thinking = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"<think>plan</think>Clean text."}}]}"#
    try await withServer([(200, reply(thinking))]) { _, _ in
      let output = try await cleanup(model: "local:qwen3:1.7b")
      #expect(output == "Clean text.")
    }
  }

  @Test func temperatureRejectionRetriesOnceWithoutIt() async throws {
    let rejection = #"{"error":{"message":"temperature is not supported"}}"#
    let model = "local:reasoner-\(UUID().uuidString)"
    try await withServer([(400, reply(rejection)), (200, reply(Self.answer))]) { server, _ in
      let output = try await cleanup(model: model)
      #expect(output == "Clean text.")
      let bodies = server.httpRequests.map(\.body)
      #expect(bodies.count == 2)
      #expect(bodies.map { json($0)["temperature"] != nil } == [true, false])
    }
  }

  @Test func serverNotRunningFailsAtOnceWithAClearError() async throws {
    let stopped = try LocalWireServer(mode: .http(responseBody: Data()))
    let port = try await stopped.start()
    stopped.stop()
    try await Task.sleep(nanoseconds: 100_000_000)
    AppConfig.defaults.set("http://127.0.0.1:\(port)/v1", forKey: LocalLLMServer.baseURLKey)
    defer { AppConfig.defaults.removeObject(forKey: LocalLLMServer.baseURLKey) }

    let start = Date()
    do {
      _ = try await cleanup(model: "local:llama3.2:1b")
      Issue.record("expected a connection error")
    } catch {
      #expect(error.localizedDescription.contains("No local model server is running"))
    }
    #expect(Date().timeIntervalSince(start) < 3)
  }

  @Test func findModelsListsTheServersModelsSorted() async throws {
    let list = #"{"object":"list","data":[{"id":"qwen3:1.7b"},{"id":"gemma3:1b"}]}"#
    try await withServer([(200, reply(list))]) { server, base in
      let models = try await LocalLLMServer.fetchModels(base: base)
      #expect(models == ["gemma3:1b", "qwen3:1.7b"])
      #expect(server.httpRequests.first?.head.hasPrefix("GET /v1/models ") == true)
    }
  }

  @Test func localRequestsRefuseRedirectsToAnotherOrigin() async throws {
    let elsewhere = try LocalWireServer(mode: .http(responseBody: reply(Self.answer)))
    let elsewherePort = try await elsewhere.start()
    defer { elsewhere.stop() }
    let target = reply("http://127.0.0.1:\(elsewherePort)/v1/chat/completions")
    try await withServer([(307, target)]) { _, base in
      await #expect(throws: (any Error).self) { _ = try await cleanup(model: "local:llama3.2:1b") }
      await #expect(throws: (any Error).self) { _ = try await LocalLLMServer.fetchModels(base: base) }
    }
    #expect(elsewhere.httpRequests.isEmpty)
  }

  /// A local base equal to a cloud endpoint must not strip the cloud model's key or fields.
  @Test func cloudModelKeepsKeyAndFieldsWhenTheLocalBaseMatchesItsEndpoint() async throws {
    try await withServer([(200, reply(Self.answer))]) { server, base in
      let endpoint = base.appendingPathComponent("chat/completions")
      let output = try await cleanup(model: "vendor/cloud-model", endpoint: endpoint, key: "test-key")
      #expect(output == "Clean text.")
      let request = try #require(server.httpRequests.first)
      #expect(request.head.lowercased().contains("authorization: bearer test-key"))
      #expect(request.head.lowercased().contains("x-title:"))
      #expect(json(request.body)["provider"] != nil)
    }
  }

  @Test func baseURLStaysOnEachMac() {
    #expect(SettingsSyncRegistry.excluded[LocalLLMServer.baseURLKey] != nil)
    #expect(!SettingsSyncRegistry.syncedKeys.contains(LocalLLMServer.baseURLKey))
  }
}
