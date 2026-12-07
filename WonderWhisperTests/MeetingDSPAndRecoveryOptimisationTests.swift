import AVFoundation
import Foundation
import Testing
@testable import WonderWhisper

@Suite(.serialized)
struct MeetingDSPAndRecoveryOptimisationTests {
  @Test func vectorPCM16MatchesExactBoundaryAndNonFiniteSemantics() {
    let inputs: [Float] = [-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity, -.infinity]
    let mono = MeetingTranscriptionService.pcm16Data(samples: inputs)
    #expect(mono.count == inputs.count * 2)

    func int16At(_ data: Data, _ idx: Int) -> Int16 {
      let lo = UInt16(data[idx * 2])
      let hi = UInt16(data[idx * 2 + 1]) << 8
      return Int16(bitPattern: lo | hi)
    }

    #expect(int16At(mono, 0) == Int16.min)
    #expect(int16At(mono, 1) == Int16.min)
    #expect(int16At(mono, 2) == -16_384)
    #expect(int16At(mono, 3) == 0)
    #expect(int16At(mono, 4) == 16_384)
    #expect(int16At(mono, 5) == Int16.max)
    #expect(int16At(mono, 6) == Int16.max)
    #expect(int16At(mono, 7) == 0)
    #expect(int16At(mono, 8) == 0)
    #expect(int16At(mono, 9) == 0)

    let frame = MeetingStereoFrame(startTime: 0, microphone: inputs, system: inputs.reversed())
    let stereo = frame.interleavedPCM16
    #expect(stereo.count == inputs.count * 4)
    #expect(int16At(stereo, 0) == Int16.min)
    #expect(int16At(stereo, 1) == 0)
    #expect(int16At(stereo, 4) == -16_384)
    #expect(int16At(stereo, 10) == Int16.max)
  }

  @Test func statefulMonoResamplerPreservesContinuityAndHandlesRateChanges() throws {
    let resampler = StatefulMonoResampler(targetSampleRate: 16_000)

    // 16 kHz pass-through returns identical samples.
    let passthrough: [Float] = [0.1, -0.2, 0.3, -0.4]
    #expect(try resampler.resample(passthrough, from: 16_000) == passthrough)

    // 10 consecutive 100 ms chunks at 48 kHz (48,000 samples) + flush -> exact 16,000 samples.
    let sr = 48_000.0
    var totalOut = 0
    var outputPeak: Float = 0
    for chunkIdx in 0..<10 {
      var chunk = [Float](repeating: 0, count: 4_800)
      for i in 0..<4_800 {
        let t = Double(chunkIdx * 4_800 + i) / sr
        chunk[i] = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * t))
      }
      let resampled = try resampler.resample(chunk, from: sr)
      totalOut += resampled.count
      for s in resampled { outputPeak = max(outputPeak, abs(s)) }
    }
    totalOut += resampler.flush().count
    #expect(abs(totalOut - 16_000) <= 2, "Expected 16,000 samples after flush, got \(totalOut)")
    #expect(outputPeak > 0.45 && outputPeak < 0.55, "Unexpected peak amplitude \(outputPeak)")

    // Switching sample rate to 44.1 kHz seamlessly reconfigures the converter and conserves frames.
    let chunk44k = (0..<4_410).map { i in
      0.4 * Float(sin(2.0 * Double.pi * 440.0 * Double(i) / 44_100.0))
    }
    let out44k = try resampler.resample(chunk44k, from: 44_100) + resampler.flush()
    #expect(abs(out44k.count - 1_600) <= 4, "Expected ~1,600 samples at 44.1 kHz, got \(out44k.count)")
  }

  @Test func autoGainInPlaceMatchesCopyingProcess() {
    var samplesA = (0..<3_200).map { i -> Float in
      let env: Float = (i / 160) % 2 == 0 ? 0.02 : 0.001
      return env * sin(Float(i) * 0.15)
    }
    var samplesB = samplesA

    var gainA = MeetingMicrophoneAutoGain()
    var gainB = MeetingMicrophoneAutoGain()

    samplesA = gainA.process(samplesA, startTime: 0, learns: true)
    gainB.processInPlace(&samplesB, range: 0..<samplesB.count, startTime: 0, learns: true)

    #expect(samplesA == samplesB)
    #expect(gainA.gain == gainB.gain)
  }

  @Test func vocabularyAndTextReplacementOptimisationsPreserveOutput() {
    let vocab = "WonderWhisper, Parakeet, Soniox, Kubernetes, FluidAudio"
    let input = "WondrWhisper runs Paraket and Sonox over Kubernets with FluidAudo."
    let corrected = VocabularyTextCorrector.apply(to: input, vocabulary: vocab)
    #expect(corrected == "WonderWhisper runs Parakeet and Soniox over Kubernetes with FluidAudio.")

    let rules = "kube cuddle -> kubectl\nparakeets = Parakeet\n"
    let replaced1 = TextReplacement.apply(to: "Run kube cuddle on parakeets now", withRules: rules)
    let replaced2 = TextReplacement.apply(to: "Run kube cuddle on parakeets now", withRules: rules)
    #expect(replaced1 == "Run kubectl on Parakeet now")
    #expect(replaced2 == replaced1)
  }

  @Test func sonioxAsyncRecoveryUploadsLosslessFLACAndUsesAdaptivePolling() async throws {
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 0) == 500_000_000)
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 1) == 500_000_000)
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 2) == 1_000_000_000)
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 3) == 1_000_000_000)
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 4) == 1_500_000_000)
    #expect(MeetingSonioxAsyncRecoveryService.pollDelayNanoseconds(forAttempt: 5) == 2_000_000_000)

    let stub = AsyncFLACUploadStub()
    AsyncFLACUploadStubProtocol.install(stub)
    defer { AsyncFLACUploadStubProtocol.install(nil) }

    let dir = try Self.makeRetainedAudioDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let service = MeetingSonioxAsyncRecoveryService(
      apiKeyProvider: { "test-soniox-flac-key" },
      vocabularyProvider: { .init(customVocabulary: "", spellingCorrections: "") },
      languageProvider: { "en" },
      session: AsyncFLACUploadStubProtocol.session()
    )

    let tokens = try await service.recover(
      sessionDirectory: dir,
      audioFilenames: ["microphone-0001.caf", "system-0001.caf"]
    )
    #expect(tokens.count == 2)
    #expect(stub.uploadedBodies.count == 2)
    for body in stub.uploadedBodies {
      let headerPrefix = String(decoding: body.prefix(300), as: UTF8.self)
      #expect(headerPrefix.contains("Content-Type: audio/flac"))
      #expect(headerPrefix.contains(".flac\""))
      // Verify the multipart payload actually carries a valid FLAC stream ("fLaC" magic).
      #expect(body.range(of: Data("fLaC".utf8)) != nil)
    }
  }

  private static func makeRetainedAudioDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("MeetingDSPOpt-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let format = try #require(AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
    ))
    for name in ["microphone-0001.caf", "system-0001.caf"] {
      let file = try AVAudioFile(
        forWriting: dir.appendingPathComponent(name),
        settings: format.settings,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
      )
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
      buffer.frameLength = 16_000
      if let ch = buffer.floatChannelData?.pointee {
        for i in 0..<16_000 { ch[i] = 0.2 * sin(Float(i) * 0.08) }
      }
      try file.write(from: buffer)
    }
    return dir
  }
}

private final class AsyncFLACUploadStub: @unchecked Sendable {
  private let lock = NSLock()
  private var nextID = 0
  private var bodies: [Data] = []
  var uploadedBodies: [Data] { lock.withLock { bodies } }

  func respond(to request: URLRequest, body: Data?) -> (Int, Data) {
    let path = request.url?.path.replacingOccurrences(of: "/v1/", with: "") ?? ""
    let method = request.httpMethod ?? "GET"
    return lock.withLock {
      switch (method, path) {
      case ("POST", "files"):
        nextID += 1
        if let body { bodies.append(body) }
        return (200, Data(#"{"id":"file-\#(nextID)"}"#.utf8))
      case ("POST", "transcriptions"):
        return (200, Data(#"{"id":"tr-\#(nextID)"}"#.utf8))
      case ("DELETE", _):
        return (200, Data("{}".utf8))
      default:
        if path.hasSuffix("/transcript") {
          return (200, Data(#"{"tokens":[{"text":"hello","start_ms":0,"end_ms":100,"speaker":"1"}]}"#.utf8))
        }
        if path.hasPrefix("transcriptions/") {
          return (200, Data(#"{"status":"completed"}"#.utf8))
        }
        return (404, Data("{}".utf8))
      }
    }
  }
}

private final class AsyncFLACUploadStubProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var stub: AsyncFLACUploadStub?

  static func install(_ stub: AsyncFLACUploadStub?) { lock.withLock { self.stub = stub } }

  static func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [AsyncFLACUploadStubProtocol.self]
    return URLSession(configuration: cfg)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let stub = Self.lock.withLock({ Self.stub }), let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let body = Self.body(of: request)
    let (status, data) = stub.respond(to: request, body: body)
    if let resp = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    ) {
      client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    }
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func body(of request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 16_384)
    while stream.hasBytesAvailable {
      let n = stream.read(&buf, maxLength: buf.count)
      guard n > 0 else { break }
      data.append(buf, count: n)
    }
    return data
  }
}
