import Foundation
import Testing
@testable import WonderWhisper

/// Connections are opened while the user is still talking: one small request per host, with no
/// credentials, never more often than the rate limit, and never from the test host's shared
/// prewarmer. Requests are answered by a stub; nothing leaves the process.
@Suite(.serialized)
struct ConnectionPrewarmTests {
  final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
  }

  /// Records every request it is asked to load and answers 204.
  final class RecordingProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []

    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset() { lock.withLock { recorded = [] } }

    static func session() -> URLSession {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [RecordingProtocol.self]
      return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      Self.lock.withLock { Self.recorded.append(request) }
      if let url = request.url,
         let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      }
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
  }

  private static func url(_ string: String) throws -> URL { try #require(URL(string: string)) }

  @Test func theWarmingRequestIsAHeadWithNoCredentialsOrBody() throws {
    let endpoint = try Self.url("https://prewarm-test.invalid/api/v1/chat/completions")
    let request = try #require(ConnectionPrewarmer.request(for: endpoint))
    #expect(request.httpMethod == "HEAD")
    #expect(request.url == endpoint)
    #expect(request.httpBody == nil)
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    #expect((request.allHTTPHeaderFields ?? [:]).isEmpty)
    #expect(request.timeoutInterval <= 5)

    // Nothing to warm for a local server, a socket or a file.
    #expect(ConnectionPrewarmer.request(for: try Self.url("http://127.0.0.1:8080/v1/chat")) == nil)
    #expect(ConnectionPrewarmer.request(for: try Self.url("wss://prewarm-test.invalid/stream")) == nil)
    #expect(ConnectionPrewarmer.request(for: URL(fileURLWithPath: "/tmp/x")) == nil)
  }

  @Test func aHostIsWarmedOnceWithinTheInterval() async throws {
    RecordingProtocol.reset()
    let clock = Clock()
    let prewarmer = ConnectionPrewarmer(minimumInterval: 20, clock: { clock.now })
    let session = RecordingProtocol.session()
    let chat = try Self.url("https://prewarm-test.invalid/api/v1/chat/completions")
    let models = try Self.url("https://prewarm-test.invalid/api/v1/models")
    let other = try Self.url("https://prewarm-other.invalid/v1/audio/transcriptions")

    let first = try #require(prewarmer.warm(chat) { session })
    await first.value
    // The same host again (any path) inside the interval: nothing is sent.
    let sameEndpoint = prewarmer.warm(chat) { session }
    let sameHost = prewarmer.warm(models) { session }
    #expect(sameEndpoint == nil)
    #expect(sameHost == nil)
    // Another host is warmed on its own schedule.
    let second = try #require(prewarmer.warm(other) { session })
    await second.value

    clock.advance(19)
    let tooSoon = prewarmer.warm(chat) { session }
    #expect(tooSoon == nil)
    clock.advance(1)
    let third = try #require(prewarmer.warm(chat) { session })
    await third.value

    let sent = RecordingProtocol.requests
    let hosts = sent.map { $0.url?.host ?? "" }
    #expect(hosts == ["prewarm-test.invalid", "prewarm-other.invalid", "prewarm-test.invalid"])
    #expect(sent.allSatisfy { $0.httpMethod == "HEAD" })
    #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
  }

  /// Warming returns before its request has been answered: recording never waits on it.
  @Test func warmingDoesNotWaitForTheAnswer() async throws {
    let prewarmer = ConnectionPrewarmer(minimumInterval: 20)
    let endpoint = try Self.url("https://prewarm-slow.invalid/api")
    // The warming task is held here until `warm` has returned. Had `warm` waited for its task,
    // the hold would run out instead and `returnedFirst` would stay false.
    let warmReturned = DispatchSemaphore(value: 0)
    let returnedFirst = DictationReplayHarness.Flag()
    let task = prewarmer.warm(endpoint) {
      if warmReturned.wait(timeout: .now() + 10) == .success { returnedFirst.set() }
      return RecordingProtocol.session()
    }
    warmReturned.signal()
    #expect(task != nil)
    await task?.value
    #expect(returnedFirst.isSet)
  }

  @Test func aDisabledPrewarmerSendsNothing() throws {
    let prewarmer = ConnectionPrewarmer(isEnabled: false)
    let endpoint = try Self.url("https://prewarm-test.invalid/api")
    let task = prewarmer.warm(endpoint) { RecordingProtocol.session() }
    #expect(task == nil)
  }

  /// Under the test host the app's own prewarmer is off, so no test can reach a provider
  /// through a client's `prewarm`.
  @Test func theSharedPrewarmerIsOffUnderTheTestHost() throws {
    #expect(AppConfig.isTestRun)
    let endpoint = try Self.url("https://prewarm-test.invalid/api")
    let task = ConnectionPrewarmer.shared.warm(endpoint) { RecordingProtocol.session() }
    #expect(task == nil)
  }

  // MARK: - Related micro-waits

  /// A recording that was only just made cannot be in the cache, so its lookup reads nothing;
  /// the key made from the upload's bytes equals the one a later lookup computes.
  @Test func aFreshRecordingSkipsTheCacheLookupButKeepsTheSameKey() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-cache-key-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("clip.wav")
    let bytes = Data((0..<4_096).map { UInt8($0 % 251) })
    try bytes.write(to: file)
    let cache = TranscriptionCache.shared

    #expect(TranscriptionCache.freshRecordingContext == "hotkey")
    #expect(cache.lookupKey(
      for: file, provider: "test-provider", model: "test-model", language: "en", context: "hotkey"
    ) == nil)

    let later = try #require(cache.lookupKey(
      for: file, provider: "test-provider", model: "test-model", language: "en", context: "reprocess"
    ))
    let fromUpload = try #require(cache.key(
      for: file, data: bytes, provider: "test-provider", model: "test-model", language: "en"
    ))
    #expect(later == fromUpload)
    #expect(cache.lookupKey(
      for: file, provider: "test-provider", model: "test-model", language: "en", context: nil
    ) == later)
    // A missing file has no key either way.
    let missing = directory.appendingPathComponent("missing.wav")
    #expect(cache.lookupKey(
      for: missing, provider: "test-provider", model: "test-model", language: "en", context: "reprocess"
    ) == nil)
  }

  /// Every xAI stream runs on one shared ephemeral session instead of building its own.
  @Test func xaiStreamsShareOneEphemeralSession() {
    let sessions = XAIStreamingTranscriptionProvider.SharedSessions()
    let first = sessions.session(timeout: 60)
    #expect(sessions.session(timeout: 60) === first)
    #expect(first.configuration.timeoutIntervalForRequest == 60)
    #expect(first.configuration.timeoutIntervalForResource == 90)

    // Only a changed timeout setting builds another; short timeouts keep the 30 s floor.
    let short = sessions.session(timeout: 5)
    #expect(short !== first)
    #expect(short.configuration.timeoutIntervalForRequest == 30)
    #expect(short.configuration.timeoutIntervalForResource == 35)
    #expect(sessions.session(timeout: 5) === short)
  }
}
