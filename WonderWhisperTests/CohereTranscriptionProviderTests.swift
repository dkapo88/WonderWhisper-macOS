import Foundation
import Testing
@testable import WonderWhisper

/// Cohere Transcribe 2 batch client against stubbed responses shaped like Cohere's API reference
/// (`{"text": ...}` on 200, `{"message": ...}` on errors). Never calls the live API.
@Suite(.serialized)
struct CohereTranscriptionProviderTests {
  private static let endpoint = URL(string: "https://cohere.test/v2/audio/transcriptions")!

  @Test func enginesMapToCohereModelIDsWithoutLivePreview() {
    #expect(SimpleVoiceEngine.cohereTranscribe2.transcriptionModel == "cohere-transcribe-2.0")
    #expect(SimpleVoiceEngine.cohereTranscribe2Nano.transcriptionModel == "cohere-transcribe-2.0-nano")
    #expect(!SimpleVoiceEngine.cohereTranscribe2.showsLiveTranscript)
    #expect(!SimpleVoiceEngine.cohereTranscribe2Nano.showsLiveTranscript)
    #expect(CohereTranscriptionProvider.isCohereModel("cohere-transcribe-2.0-nano"))
    #expect(!CohereTranscriptionProvider.isCohereModel(AppConfig.defaultTranscriptionModel))
    let file = DictationController.fileRecoverySettings(from: Self.settings(model: "cohere-transcribe-2.0"))
    #expect(file.endpoint == Self.endpoint, "a batch engine recovers from the backup WAV itself")
  }

  @Test func sendsDocumentedFieldsAndBearerKeyAndNoVocabulary() async throws {
    let wav = try Self.makeWAV()
    defer { try? FileManager.default.removeItem(at: wav) }
    let stub = CohereStub([(200, Data(#"{"text":"  Send the roadmap to Priya.  "}"#.utf8))])
    let provider = Self.provider(stub: stub, key: " co-test-key \n")

    let text = try await provider.transcribe(
      fileURL: wav,
      settings: Self.settings(model: "cohere-transcribe-2.0-nano", language: "en", vocabulary: ["Priya"])
    )

    #expect(text == "Send the roadmap to Priya.")
    #expect(stub.requestCount == 1)
    #expect(stub.authorizations == ["Bearer co-test-key"])
    let body = try #require(stub.bodies.first.flatMap { String(data: $0, encoding: .isoLatin1) })
    #expect(body.contains("name=\"model\"\r\n\r\ncohere-transcribe-2.0-nano\r\n"))
    #expect(body.contains("name=\"language\"\r\n\r\nen\r\n"))
    // The WAV is uploaded as lossless FLAC under the same base name.
    let flacName = wav.deletingPathExtension().lastPathComponent + ".flac"
    #expect(body.contains("name=\"file\"; filename=\"\(flacName)\""))
    #expect(body.contains("Content-Type: audio/flac"))
    #expect(!body.contains("Priya"), "Cohere has no vocabulary field")
    #expect(!body.contains("response_format"))
    #expect(!body.contains("transcript_mode"))
  }

  @Test func languageFollowsAppSettingAndFallsBackToAuto() {
    let lang = CohereTranscriptionProvider.language(for:)
    #expect(lang(Self.settings(language: "auto")) == "auto")
    #expect(lang(Self.settings(language: " DE ")) == "de")
    #expect(lang(Self.settings(language: "ja")) == "ja")
    #expect(lang(Self.settings(language: "ms")) == "auto", "Malay is not one of Cohere's 14")
    #expect(lang(Self.settings(language: "")) == "auto")
  }

  @Test func retriesTransientFailuresAndFailsFastOnClientErrors() async throws {
    let wav = try Self.makeWAV()
    defer { try? FileManager.default.removeItem(at: wav) }

    let retry = CohereStub([
      (503, Data(#"{"message":"unavailable"}"#.utf8)),
      (200, Data(#"{"text":"Recovered"}"#.utf8))
    ])
    let recovered = try await Self.provider(stub: retry).transcribe(
      fileURL: wav, settings: Self.settings(model: "cohere-transcribe-2.0")
    )
    #expect(recovered == "Recovered")
    #expect(retry.requestCount == 2)

    let unauthorized = CohereStub([
      (401, Data(#"{"id":"x","message":"invalid api token"}"#.utf8)),
      (200, Data(#"{"text":"should not retry"}"#.utf8))
    ])
    let other = try Self.makeWAV()
    defer { try? FileManager.default.removeItem(at: other) }
    do {
      _ = try await Self.provider(stub: unauthorized).transcribe(
        fileURL: other, settings: Self.settings(model: "cohere-transcribe-2.0")
      )
      Issue.record("401 must throw")
    } catch ProviderError.http(let status, let body) {
      #expect(status == 401)
      #expect(body.contains("invalid api token"))
    }
    #expect(unauthorized.requestCount == 1)
  }

  @Test func missingKeyUnsupportedAudioAndBadJSONThrowWithoutRetrying() async throws {
    let wav = try Self.makeWAV()
    defer { try? FileManager.default.removeItem(at: wav) }

    let noKey = CohereStub([(200, Data(#"{"text":"x"}"#.utf8))])
    await #expect(throws: ProviderError.self) {
      _ = try await Self.provider(stub: noKey, key: nil).transcribe(fileURL: wav, settings: Self.settings())
    }
    #expect(noKey.requestCount == 0)

    let m4a = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-\(UUID().uuidString).m4a")
    try Data([0, 1, 2]).write(to: m4a)
    defer { try? FileManager.default.removeItem(at: m4a) }
    let unsupported = CohereStub([(200, Data(#"{"text":"x"}"#.utf8))])
    await #expect(throws: ProviderError.self) {
      _ = try await Self.provider(stub: unsupported).transcribe(fileURL: m4a, settings: Self.settings())
    }
    #expect(unsupported.requestCount == 0)

    let badJSON = CohereStub([(200, Data(#"{"transcript":"wrong shape"}"#.utf8))])
    await #expect(throws: ProviderError.self) {
      _ = try await Self.provider(stub: badJSON).transcribe(fileURL: wav, settings: Self.settings())
    }
    #expect(badJSON.requestCount == 1)
  }

  @Test func recordingOverTheUploadLimitFailsBeforeAnyRequest() async throws {
    // 27 MB, as in QA: about 14 minutes at 16 kHz mono 16-bit. A sparse file, so it is cheap.
    let big = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-\(UUID().uuidString).wav")
    #expect(FileManager.default.createFile(atPath: big.path, contents: Data()))
    defer { try? FileManager.default.removeItem(at: big) }
    let handle = try FileHandle(forWritingTo: big)
    try handle.truncate(atOffset: 27_000_044)
    try handle.close()

    let stub = CohereStub([(200, Data(#"{"text":"x"}"#.utf8))])
    await #expect(throws: CohereTranscriptionError.recordingTooLong(bytes: 27_000_044)) {
      _ = try await Self.provider(stub: stub).transcribe(fileURL: big, settings: Self.settings())
    }
    #expect(stub.requestCount == 0)
    let message = CohereTranscriptionError.recordingTooLong(bytes: 0).localizedDescription
    #expect(message.contains("25 MB") && message.contains("13 minutes"))
  }

  // MARK: - Helpers

  private static func provider(stub: CohereStub, key: String? = "co-test-key") -> CohereTranscriptionProvider {
    CohereStubProtocol.install(stub)
    return CohereTranscriptionProvider(
      client: MultipartHTTPClient(
        .cohere,
        apiKeyProvider: { key },
        session: CohereStubProtocol.session(),
        retryBaseDelay: 0.001
      )
    )
  }

  private static func settings(
    model: String = "cohere-transcribe-2.0-nano",
    language: String? = "en",
    vocabulary: [String] = []
  ) -> TranscriptionSettings {
    TranscriptionSettings(
      endpoint: endpoint, model: model, timeout: 10, language: language, vocabularyTerms: vocabulary
    )
  }

  /// A unique 16 kHz mono 16-bit WAV so the shared transcription cache never matches across tests.
  private static func makeWAV() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-\(UUID().uuidString).wav")
    var samples = Data()
    for _ in 0..<8_000 {
      var value = Int16.random(in: -4_000...4_000).littleEndian
      samples.append(Data(bytes: &value, count: 2))
    }
    var header = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 2)) }
    header.append(Data("RIFF".utf8)); u32(UInt32(36 + samples.count)); header.append(Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
    header.append(Data("data".utf8)); u32(UInt32(samples.count))
    try (header + samples).write(to: url)
    return url
  }
}

private final class CohereStub: @unchecked Sendable {
  private let lock = NSLock()
  private var queue: [(Int, Data)]
  private var count = 0
  private var capturedBodies: [Data] = []
  private var capturedAuth: [String] = []

  init(_ responses: [(Int, Data)]) { queue = responses }

  var requestCount: Int { lock.withLock { count } }
  var bodies: [Data] { lock.withLock { capturedBodies } }
  var authorizations: [String] { lock.withLock { capturedAuth } }

  func next(_ request: URLRequest, body: Data?) -> (Int, Data) {
    lock.withLock {
      count += 1
      if let body { capturedBodies.append(body) }
      if let auth = request.value(forHTTPHeaderField: "Authorization") { capturedAuth.append(auth) }
      return queue.isEmpty ? (500, Data("no stub response".utf8)) : queue.removeFirst()
    }
  }
}

private final class CohereStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub: CohereStub?

  static func install(_ stub: CohereStub?) { lock.withLock { self.stub = stub } }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [CohereStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let stub = Self.lock.withLock({ Self.stub }), let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let (status, data) = stub.next(request, body: request.httpBody ?? Self.read(request.httpBodyStream))
    if let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    ) {
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func read(_ stream: InputStream?) -> Data? {
    guard let stream else { return nil }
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
