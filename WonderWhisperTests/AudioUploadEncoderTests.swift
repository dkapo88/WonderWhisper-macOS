import Foundation
import AVFoundation
import Testing
@testable import WonderWhisper

/// Lossless FLAC upload encoding for the cloud batch providers, and the request bodies each
/// provider sends with it. All requests go to a URLProtocol stub; nothing reaches the network.
@Suite(.serialized)
struct AudioUploadEncoderTests {
  // MARK: - Encoder

  @Test func sixteenKilohertzMonoWAVEncodesToSmallerLosslessFLACQuickly() throws {
    let wav = try Self.makeSpeechLikeWAV(seconds: 2)
    defer { try? FileManager.default.removeItem(at: wav) }
    let data = try Data(contentsOf: wav)
    // The first use loads the system FLAC codec; the timing is for an encode after that.
    _ = AudioUploadEncoder.upload(forWAV: wav, data: data)

    let start = DispatchTime.now().uptimeNanoseconds
    let upload = AudioUploadEncoder.upload(forWAV: wav, data: data)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000

    #expect(upload.format == "flac")
    #expect(upload.mimeType == "audio/flac")
    #expect(upload.filename == wav.deletingPathExtension().lastPathComponent + ".flac")
    #expect(upload.data.prefix(4) == Data("fLaC".utf8))
    #expect(upload.data.count < data.count * 3 / 4, "FLAC \(upload.data.count) vs WAV \(data.count)")
    #expect(elapsedMs < 100, "encoding took \(elapsedMs) ms")

    // Decodes back to exactly the same samples.
    let flacURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("decoded-\(UUID().uuidString).flac")
    try upload.data.write(to: flacURL)
    defer { try? FileManager.default.removeItem(at: flacURL) }
    let original = try Self.int16Samples(wav)
    let decoded = try Self.int16Samples(flacURL)
    #expect(original.count == 32_000)
    #expect(decoded.count == original.count)
    #expect(decoded == original)
  }

  @Test func sourceWAVIsLeftUntouchedAndNoTemporaryFLACRemains() throws {
    let wav = try Self.makeSpeechLikeWAV(seconds: 1)
    defer { try? FileManager.default.removeItem(at: wav) }
    let before = try Data(contentsOf: wav)
    // A private staging folder, so the check never lists the shared temporary directory.
    let staging = FileManager.default.temporaryDirectory
      .appendingPathComponent("upload-staging-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }

    let upload = AudioUploadEncoder.upload(forWAV: wav, data: before, temporaryDirectory: staging)

    #expect(upload.format == "flac")
    #expect(try Data(contentsOf: wav) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
  }

  @Test func invalidOrCompressedInputFallsBackToOriginalWAVBytes() throws {
    let garbage = FileManager.default.temporaryDirectory
      .appendingPathComponent("garbage-\(UUID().uuidString).wav")
    let junk = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try junk.write(to: garbage)
    defer { try? FileManager.default.removeItem(at: garbage) }

    let fallback = AudioUploadEncoder.upload(forWAV: garbage, data: junk)
    #expect(fallback.data == junk)
    #expect(fallback.filename == garbage.lastPathComponent)
    #expect(fallback.mimeType == "audio/wav")
    #expect(fallback.format == "wav")

    // Already-compressed audio in a WAV container (format tag 0x55, MP3) is sent as it is.
    let compressed = FileManager.default.temporaryDirectory
      .appendingPathComponent("mp3-\(UUID().uuidString).wav")
    let mp3 = Self.riffHeader(formatTag: 0x55) + Data(repeating: 0xAB, count: 2_048)
    try mp3.write(to: compressed)
    defer { try? FileManager.default.removeItem(at: compressed) }
    let passthrough = AudioUploadEncoder.upload(forWAV: compressed, data: mp3)
    #expect(passthrough.data == mp3)
    #expect(passthrough.format == "wav")

    // A missing file cannot be encoded; the bytes the caller already holds are sent.
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent("missing-\(UUID().uuidString).wav")
    let held = try Data(contentsOf: try Self.makeSpeechLikeWAV(seconds: 0.2, at: missing))
    try FileManager.default.removeItem(at: missing)
    let unreadable = AudioUploadEncoder.upload(forWAV: missing, data: held)
    #expect(unreadable.data == held)
    #expect(unreadable.mimeType == "audio/wav")
  }

  @Test func floatWAVIsNotEncodedBecauseSixteenBitFLACWouldBeLossy() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("float-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
    buffer.frameLength = 1_600
    for i in 0..<1_600 { buffer.floatChannelData?[0][i] = Float(sin(Double(i) / 9)) * 0.3 }
    do {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }
    let data = try Data(contentsOf: url)

    let upload = AudioUploadEncoder.upload(forWAV: url, data: data)
    #expect(upload.format == "wav")
    #expect(upload.data == data)
  }

  // MARK: - Provider request bodies

  @Test func groqCohereAndXAIUploadFLACMultipartFiles() async throws {
    let groqKey = "gsk_" + String(repeating: "a", count: 40)
    let cases: [(MultipartHTTPClient.Profile, String, String, String)] = [
      (.groq, groqKey, "https://groq.test/openai/v1/audio/transcriptions", "whisper-large-v3-turbo"),
      (.cohere, "co-key", "https://cohere.test/v2/audio/transcriptions", "cohere-transcribe-2.0"),
      (.xai, "xai-key", "https://xai.test/v1/stt", AppConfig.defaultXAITranscriptionModel)
    ]
    for (index, (profile, key, endpoint, model)) in cases.enumerated() {
      let wav = try Self.makeSpeechLikeWAV(seconds: 1)
      defer { try? FileManager.default.removeItem(at: wav) }
      let stub = UploadStub(response: Data(#"{"text":"ok"}"#.utf8))
      UploadStubProtocol.install(stub)
      defer { UploadStubProtocol.install(nil) }
      let client = MultipartHTTPClient(
        profile, apiKeyProvider: { key }, session: UploadStubProtocol.session(), retryBaseDelay: 0.001
      )
      let settings = TranscriptionSettings(
        endpoint: try #require(URL(string: endpoint)), model: model, timeout: 10, language: "en"
      )
      let provider: any TranscriptionProvider = switch index {
      case 0: GroqTranscriptionProvider(client: client)
      case 1: CohereTranscriptionProvider(client: client)
      default: XAITranscriptionProvider(client: client)
      }

      let text = try await provider.transcribe(fileURL: wav, settings: settings)

      #expect(text == "ok")
      let body = try #require(stub.bodies.first)
      let latin = try #require(String(data: body, encoding: .isoLatin1))
      let flacName = wav.deletingPathExtension().lastPathComponent + ".flac"
      #expect(latin.contains("name=\"file\"; filename=\"\(flacName)\""), "\(endpoint)")
      #expect(latin.contains("Content-Type: audio/flac\r\n\r\nfLaC"), "\(endpoint)")
      #expect(!latin.contains("RIFF"), "\(endpoint) still sent the WAV")
      let wavSize = try Data(contentsOf: wav).count
      #expect(body.count < wavSize, "\(endpoint) body \(body.count) vs WAV \(wavSize)")
    }
  }

  @Test func openRouterSendsFLACInputAudioFormat() async throws {
    let wav = try Self.makeSpeechLikeWAV(seconds: 1)
    defer { try? FileManager.default.removeItem(at: wav) }
    let stub = UploadStub(response: Data(#"{"text":"ok"}"#.utf8))
    UploadStubProtocol.install(stub)
    defer { UploadStubProtocol.install(nil) }
    let provider = OpenRouterTranscriptionProvider(
      client: OpenRouterHTTPClient(
        apiKeyProvider: { "sk-or-key" }, session: UploadStubProtocol.session(), retryBaseDelay: 0.001
      )
    )

    let text = try await provider.transcribe(
      fileURL: wav,
      settings: TranscriptionSettings(
        endpoint: try #require(URL(string: "https://openrouter.test/api/v1/audio/transcriptions")),
        model: "google/gemini-2.5-flash", timeout: 10, language: "en"
      )
    )

    #expect(text == "ok")
    let body = try #require(stub.bodies.first)
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    let audio = try #require(json["input_audio"] as? [String: Any])
    #expect(audio["format"] as? String == "flac")
    let encoded = try #require((audio["data"] as? String).flatMap { Data(base64Encoded: $0) })
    #expect(encoded.prefix(4) == Data("fLaC".utf8))
  }

  // MARK: - Helpers

  /// A unique 16 kHz mono 16-bit WAV: voiced harmonics with a slow envelope and light noise,
  /// so it compresses like speech rather than like silence or white noise.
  private static func makeSpeechLikeWAV(seconds: Double, at url: URL? = nil) throws -> URL {
    let url = url ?? FileManager.default.temporaryDirectory
      .appendingPathComponent("upload-\(UUID().uuidString).wav")
    let frames = Int(16_000 * seconds)
    let format = try #require(AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
    ))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    let samples = try #require(buffer.int16ChannelData?.pointee)
    let pitch = Double.random(in: 110...220)
    for i in 0..<frames {
      let t = Double(i) / 16_000
      let envelope = 0.5 + 0.5 * sin(2 * .pi * 3 * t)
      var value = 0.0
      for harmonic in 1...4 { value += sin(2 * .pi * pitch * Double(harmonic) * t) / Double(harmonic) }
      value = value * 4_000 * envelope + Double.random(in: -60...60)
      samples[i] = Int16(max(-32_768, min(32_767, value)))
    }
    let file = try AVAudioFile(
      forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true
    )
    try file.write(from: buffer)
    return url
  }

  /// A RIFF/WAVE header with a `JUNK` chunk before `fmt `, as CoreAudio writes it, naming
  /// `formatTag` as the audio format.
  private static func riffHeader(formatTag: UInt16) -> Data {
    var data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    data.append(Data("RIFF".utf8)); u32(4_096); data.append(Data("WAVE".utf8))
    data.append(Data("JUNK".utf8)); u32(28); data.append(Data(count: 28))
    data.append(Data("fmt ".utf8)); u32(16)
    u16(formatTag); u16(1); u32(16_000); u32(4_000); u16(1); u16(0)
    data.append(Data("data".utf8)); u32(2_048)
    return data
  }

  /// Every frame of the file; a single read can return fewer frames than asked for.
  private static func int16Samples(_ url: URL) throws -> [Int16] {
    let file = try AVAudioFile(
      forReading: url, commonFormat: .pcmFormatInt16, interleaved: true
    )
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096))
    var samples: [Int16] = []
    while file.framePosition < file.length {
      try file.read(into: buffer)
      guard buffer.frameLength > 0 else { break }
      let pointer = try #require(buffer.int16ChannelData?.pointee)
      samples.append(contentsOf: UnsafeBufferPointer(start: pointer, count: Int(buffer.frameLength)))
    }
    return samples
  }
}

private final class UploadStub: @unchecked Sendable {
  private let lock = NSLock()
  private let response: Data
  private var captured: [Data] = []

  init(response: Data) { self.response = response }

  var bodies: [Data] { lock.withLock { captured } }

  func record(_ body: Data?) -> Data {
    lock.withLock {
      if let body { captured.append(body) }
      return response
    }
  }
}

private final class UploadStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub: UploadStub?

  static func install(_ stub: UploadStub?) { lock.withLock { self.stub = stub } }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [UploadStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let stub = Self.lock.withLock({ Self.stub }), let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let data = stub.record(request.httpBody ?? Self.read(request.httpBodyStream))
    if let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: "HTTP/1.1",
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
