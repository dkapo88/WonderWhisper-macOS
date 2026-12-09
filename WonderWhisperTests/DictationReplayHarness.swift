import Foundation
@testable import WonderWhisper

/// Replays one dictation through the real `DictationController` with every edge scripted: a WAV
/// fixture instead of the microphone, a fixed transcript instead of an ASR engine, a stubbed
/// chat endpoint instead of the cleanup model, and recorders instead of the screen and the
/// target app. Everything lives in a scratch folder under the temporary directory and no
/// request leaves the process, so a run is repeatable anywhere.
///
/// Stages spend time either on a hand-moved clock (`Pace.scripted`, exact stage times) or by
/// really waiting on the app's monotonic clock (`Pace.real`).
struct DictationReplayHarness {
  /// A clock that only moves when a scripted stage moves it.
  final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval
    private var readCount = 0

    init(start: TimeInterval = 5_000) { value = start }

    var now: TimeInterval {
      lock.withLock {
        readCount += 1
        return value
      }
    }
    /// How many times the clock has been read: a rise shows the controller has begun a step.
    var reads: Int { lock.withLock { readCount } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
  }

  enum Pace: Sendable {
    case scripted(ScriptedClock)
    case real

    var clock: @Sendable () -> TimeInterval {
      switch self {
      case .scripted(let clock): return { clock.now }
      case .real: return DictationClock.now
      }
    }

    /// Spends `seconds` on a synchronous stage.
    func spend(_ seconds: TimeInterval) {
      guard seconds > 0 else { return }
      switch self {
      case .scripted(let clock): clock.advance(seconds)
      case .real: Thread.sleep(forTimeInterval: seconds)
      }
    }

    /// Spends `seconds` on an asynchronous stage.
    func wait(_ seconds: TimeInterval) async {
      guard seconds > 0 else { return }
      switch self {
      case .scripted(let clock): clock.advance(seconds)
      case .real: try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      }
    }
  }

  /// How long each scripted stage takes, in seconds.
  struct StageDelays: Sendable {
    /// Stop key event to the hotkey callback (the toggle chord guard).
    var chordGuard: TimeInterval = 0
    /// Hotkey callback to the controller's stop entry.
    var stopHop: TimeInterval = 0
    var captureStop: TimeInterval = 0
    var onCaptureStopped: TimeInterval = 0
    var asr: TimeInterval = 0
    var selectedText: TimeInterval = 0
    var activeTextField: TimeInterval = 0
    var llm: TimeInterval = 0
    var paste: TimeInterval = 0
  }

  /// Opens once; everything waiting on it then continues.
  final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let alreadyOpen = lock.withLock { () -> Bool in
          if !isOpen { waiters.append(continuation) }
          return isOpen
        }
        if alreadyOpen { continuation.resume() }
      }
    }

    func open() {
      let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        isOpen = true
        defer { waiters = [] }
        return waiters
      }
      waiting.forEach { $0.resume() }
    }
  }

  /// A flag a test sets from one task and reads from another.
  final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  /// A gate for a stand-in that answers synchronously: `wait` holds its thread until `open`.
  final class BlockingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func wait() {
      condition.lock()
      while !isOpen { condition.wait() }
      condition.unlock()
    }

    func open() {
      condition.lock()
      isOpen = true
      condition.broadcast()
      condition.unlock()
    }
  }

  /// What the frontmost app and the screen answer.
  struct Screen: Sendable {
    var enabled = false
    var selectedText: String?
    /// When set, the read of the selection does not return until the gate opens.
    var selectedTextGate: BlockingGate?
    var activeTextField: String?
    /// Where the insertion point is in `activeTextField` (UTF-16 offset).
    var activeTextFieldCursor: Int?
    /// Quick terms the capture publishes as soon as it has read the screen, before the gate.
    var localTerms: [String]?
    /// Terms the screen capture returns; nil means it finds none.
    var terms: [String]?
    var method = ScreenContextPreprocessingMethod.localKeywords
    /// When set, the screen capture does not return until the gate opens.
    var captureGate: Gate?
    /// When set, the gate opens this long after the transcript comes back: a capture that
    /// finishes a moment after the controller starts waiting for it.
    var openGateAfterTranscription: TimeInterval?
  }

  /// How a streamed cleanup answer ends.
  enum StreamEnding: Sendable {
    /// `finish_reason: stop`, then `[DONE]`.
    case complete
    /// The stream closes after the text, before any `finish_reason` or `[DONE]`.
    case endedEarly
    /// The model ran out of tokens: `finish_reason: length`, then `[DONE]`.
    case length
  }

  struct Script: Sendable {
    var transcript = "hello world"
    /// The cleanup model's answer; nil turns cleanup off.
    var llmAnswer: String?
    /// The stubbed chat endpoint's HTTP status.
    var llmStatus = 200
    /// How the stubbed endpoint's streamed answer ends.
    var llmStreamEnding = StreamEnding.complete
    var delays = StageDelays()
    var screen = Screen()
    var audioSeconds = 1.2
    var releaseTail: TimeInterval = 0
    var pasteMethod = DictationPasteMethod.axMenu
  }

  struct Run {
    var timings: DictationStageTimings?
    var inserted: [String]
    var state: DictationController.State
  }

  // MARK: - Stand-ins

  /// "Records" by copying the WAV fixture to a fresh file when capture stops.
  final class Recorder: DictationAudioCapturing, @unchecked Sendable {
    var captureProfile: AudioRecorder.CaptureProfile = .standard16k
    private let lock = NSLock()
    private let fixture: URL
    private let directory: URL
    private let pace: Pace
    private let stopDelay: TimeInterval
    private var current: URL?
    private var recordings: [URL] = []

    init(fixture: URL, directory: URL, pace: Pace, stopDelay: TimeInterval) {
      self.fixture = fixture
      self.directory = directory
      self.pace = pace
      self.stopDelay = stopDelay
    }

    var recordedFiles: [URL] { lock.withLock { recordings } }

    func startRecording() throws -> URL {
      let url = directory.appendingPathComponent("recording-\(UUID().uuidString).wav")
      lock.withLock { current = url }
      return url
    }

    func stopRecording() -> URL? {
      lock.withLock {
        defer { current = nil }
        return current
      }
    }

    func stopRecordingAndWaitForFinish() async -> DictationCaptureStop {
      let target = lock.withLock { () -> URL? in
        defer { current = nil }
        return current
      }
      guard let target else { return DictationCaptureStop(url: nil, finishedSuccessfully: false) }
      await pace.wait(stopDelay)
      do {
        try FileManager.default.copyItem(at: fixture, to: target)
      } catch {
        return DictationCaptureStop(url: nil, finishedSuccessfully: false)
      }
      lock.withLock { recordings.append(target) }
      return DictationCaptureStop(url: target, finishedSuccessfully: true)
    }

    func startStreamingPCM16(onFrame: @escaping (Data) -> Void) throws {}
    func stopStreamingPCM16() {}
  }

  final class Transcriber: TranscriptionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let pace: Pace
    private let delay: TimeInterval
    private var reply: String
    private var files: [URL] = []
    /// Runs as each transcript is handed back.
    private let onReturn: (@Sendable () -> Void)?

    init(reply: String, pace: Pace, delay: TimeInterval, onReturn: (@Sendable () -> Void)? = nil) {
      self.reply = reply
      self.pace = pace
      self.delay = delay
      self.onReturn = onReturn
    }

    var transcribedFiles: [URL] { lock.withLock { files } }
    func setReply(_ text: String) { lock.withLock { reply = text } }

    func transcribe(fileURL: URL, settings: TranscriptionSettings) async throws -> String {
      let text = lock.withLock { () -> String in
        files.append(fileURL)
        return reply
      }
      await pace.wait(delay)
      onReturn?()
      return text
    }
  }

  final class Inserter: DictationTextInserting, @unchecked Sendable {
    var useAXInsertion = false
    private let lock = NSLock()
    private let pace: Pace
    private let delay: TimeInterval
    private let method: DictationPasteMethod
    private var texts: [String] = []
    private var log: [String] = []

    init(pace: Pace, delay: TimeInterval, method: DictationPasteMethod) {
      self.pace = pace
      self.delay = delay
      self.method = method
    }

    var inserted: [String] { lock.withLock { texts } }
    /// "prepare", "insert" and "discard", in the order the controller made them.
    var calls: [String] { lock.withLock { log } }

    func insert(_ text: String, targetProcessIdentifier: pid_t?) -> DictationPasteMethod {
      pace.spend(delay)
      lock.withLock {
        texts.append(text)
        log.append("insert")
      }
      return method
    }

    func prepareInsertion(targetBundleIdentifier: String?) {
      lock.withLock { log.append("prepare") }
    }

    func discardPreparedInsertion() {
      lock.withLock { log.append("discard") }
    }
  }

  final class ScreenContext: DictationScreenContextProviding, @unchecked Sendable {
    private let screen: Screen
    private let pace: Pace
    private let delays: StageDelays
    private let lock = NSLock()
    private var selectedReads = 0
    private var selectedReadsBegun = 0
    private var selectedReadsCancelled = 0
    private var fieldReads = 0
    private var captures = 0
    private var cancelledCaptures = 0

    init(screen: Screen, pace: Pace, delays: StageDelays) {
      self.screen = screen
      self.pace = pace
      self.delays = delays
    }

    /// How many times the selection and the focused field have been read so far.
    var textReads: (selected: Int, field: Int) { lock.withLock { (selectedReads, fieldReads) } }
    /// Reads of the selection that have been asked for, including one still held at its gate.
    var selectionReadsBegun: Int { lock.withLock { selectedReadsBegun } }
    /// Reads of the selection that found their task cancelled once past the gate: the point
    /// where the real read stops before it borrows the clipboard or sends Command-C.
    var cancelledSelectionReads: Int { lock.withLock { selectedReadsCancelled } }
    var captureCount: Int { lock.withLock { captures } }
    /// Captures whose task was cancelled while they were still running.
    var cancelledCaptureCount: Int { lock.withLock { cancelledCaptures } }

    private var hasSelection: Bool {
      screen.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Waits until the read that starts with a recording has finished since `before` was taken:
    /// the selection, then the focused field unless there is a selection.
    func waitForStartRead(since before: (selected: Int, field: Int), timeout: TimeInterval = 20) async {
      let deadline = Date().addingTimeInterval(timeout)
      while Date() < deadline {
        let reads = textReads
        if reads.selected > before.selected, hasSelection || reads.field > before.field { return }
        try? await Task.sleep(nanoseconds: 1_000_000)
      }
    }

    func frontmostAppNameAndBundle() -> (name: String?, bundleId: String?) {
      ("Replay Notes", "test.wonderwhisper.replay-notes")
    }

    func selectedText() -> String? {
      lock.withLock { selectedReadsBegun += 1 }
      pace.spend(delays.selectedText)
      screen.selectedTextGate?.wait()
      let cancelled = Task.isCancelled
      lock.withLock {
        selectedReads += 1
        if cancelled { selectedReadsCancelled += 1 }
      }
      return screen.selectedText
    }

    func activeTextField() -> ActiveTextFieldContext? {
      pace.spend(delays.activeTextField)
      lock.withLock { fieldReads += 1 }
      return screen.activeTextField.map {
        ActiveTextFieldContext(text: $0, cursorLocation: screen.activeTextFieldCursor)
      }
    }

    func captureFullScreenContextTerms(
      preferAccurate: Bool,
      onLocalTerms: @escaping @Sendable (ScreenContextPreprocessingResult) -> Void
    ) async -> ScreenContextPreprocessingResult? {
      lock.withLock { captures += 1 }
      if let local = screen.localTerms {
        onLocalTerms(ScreenContextPreprocessingResult(terms: local, method: .localKeywords))
      }
      if let gate = screen.captureGate {
        await withTaskCancellationHandler {
          await gate.wait()
        } onCancel: {
          lock.withLock { cancelledCaptures += 1 }
        }
      }
      return screen.terms.map { ScreenContextPreprocessingResult(terms: $0, method: screen.method) }
    }
  }

  /// One harness's chat endpoint: what it answers and what it was sent.
  final class ChatEndpoint: @unchecked Sendable {
    /// `.invalid` never resolves, so a request that escaped the stub could not reach a server.
    let host = "replay-\(UUID().uuidString.lowercased()).invalid"
    private let lock = NSLock()
    private let pace: Pace
    private let delay: TimeInterval
    private var status: Int
    private var answer: String
    private let ending: StreamEnding
    private var bodies: [Data] = []
    private var hosts: [String] = []

    init(
      answer: String, status: Int, pace: Pace, delay: TimeInterval, ending: StreamEnding = .complete
    ) {
      self.answer = answer
      self.status = status
      self.pace = pace
      self.delay = delay
      self.ending = ending
    }

    var url: URL { URL(string: "https://\(host)/api/v1/chat/completions") ?? URL(fileURLWithPath: "/") }
    var requestBodies: [Data] { lock.withLock { bodies } }
    var requestHosts: [String] { lock.withLock { hosts } }
    func setAnswer(_ text: String) { lock.withLock { answer = text } }

    /// The user messages of every request, in order.
    var userMessages: [[String]] {
      requestBodies.map { body in
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let messages = json?["messages"] as? [[String: Any]] ?? []
        return messages.filter { $0["role"] as? String == "user" }.compactMap { $0["content"] as? String }
      }
    }

    fileprivate func respond(to request: URLRequest, body: Data) -> (status: Int, body: Data) {
      let (status, answer) = lock.withLock { () -> (Int, String) in
        bodies.append(body)
        hosts.append(request.url?.host ?? "")
        return (self.status, self.answer)
      }
      pace.spend(delay)
      guard status == 200 else {
        return (status, Data(#"{"error":{"message":"replay stub failure"}}"#.utf8))
      }
      let content = "<OUTPUT>\(answer)</OUTPUT>"
      let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
      guard sent?["stream"] as? Bool == true else {
        let reply: [String: Any] = [
          "choices": [["index": 0, "message": ["role": "assistant", "content": content]]]
        ]
        return (200, (try? JSONSerialization.data(withJSONObject: reply)) ?? Data())
      }
      // A live dictation's cleanup is streamed: the same answer as server-sent events.
      var chunks: [[String: Any]] = [
        ["choices": [["index": 0, "delta": ["role": "assistant", "content": content]]]]
      ]
      if ending != .endedEarly {
        let reason = ending == .length ? "length" : "stop"
        chunks.append(["choices": [["index": 0, "delta": [String: Any](), "finish_reason": reason]]])
      }
      let events = chunks.map { chunk -> String in
        let json = (try? JSONSerialization.data(withJSONObject: chunk)) ?? Data()
        return "data: " + String(decoding: json, as: UTF8.self) + "\n\n"
      }
      let done = ending == .endedEarly ? "" : "data: [DONE]\n\n"
      return (200, Data((events.joined() + done).utf8))
    }
  }

  /// Answers every request of a replay session from its `ChatEndpoint`; nothing is sent on.
  final class ChatStubProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var endpoints: [String: ChatEndpoint] = [:]

    static func session(for endpoint: ChatEndpoint) -> URLSession {
      lock.withLock { endpoints[endpoint.host] = endpoint }
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [ChatStubProtocol.self]
      return URLSession(configuration: configuration)
    }

    static func remove(_ endpoint: ChatEndpoint) {
      lock.withLock { endpoints[endpoint.host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      guard let url = request.url,
            let endpoint = Self.lock.withLock({ Self.endpoints[url.host ?? ""] }) else {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        return
      }
      let (status, body) = endpoint.respond(to: request, body: Self.body(of: request))
      if let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      ) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      }
      client?.urlProtocol(self, didLoad: body)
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

  /// Collects what the controller and the chat client report.
  final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var timings: [DictationStageTimings] = []
    private var network: [OpenRouterRequestMetrics] = []

    var stageTimings: [DictationStageTimings] { lock.withLock { timings } }
    var networkMetrics: [OpenRouterRequestMetrics] { lock.withLock { network } }
    func add(_ value: DictationStageTimings) { lock.withLock { timings.append(value) } }
    func add(_ value: OpenRouterRequestMetrics) { lock.withLock { network.append(value) } }
  }

  // MARK: - Harness

  let controller: DictationController
  let recorder: Recorder
  let transcriber: Transcriber
  let inserter: Inserter
  let screen: ScreenContext
  let chat: ChatEndpoint
  let reports: Reports
  let directory: URL
  let pace: Pace
  let delays: StageDelays
  /// The API key the stubbed chat client is given; it must never appear in a log line.
  static let apiKey = "replay-harness-placeholder-key"

  static func make(_ script: Script = Script(), pace: Pace = .real) async throws -> DictationReplayHarness {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("ww-dictation-replay-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // The fixture is synthetic: a steady tone loud enough to pass the silence gate.
    let fixture = try DictationAudioFixtures.writeWAV(
      DictationAudioFixtures.sine(seconds: script.audioSeconds, rmsDBFS: -25),
      to: directory.appendingPathComponent("fixture.wav")
    )

    let recorder = Recorder(
      fixture: fixture, directory: directory, pace: pace, stopDelay: script.delays.captureStop
    )
    var openGate: (@Sendable () -> Void)?
    if let delay = script.screen.openGateAfterTranscription, let gate = script.screen.captureGate {
      openGate = {
        Task {
          try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
          gate.open()
        }
      }
    }
    let transcriber = Transcriber(
      reply: script.transcript, pace: pace, delay: script.delays.asr, onReturn: openGate
    )
    let screen = ScreenContext(screen: script.screen, pace: pace, delays: script.delays)
    let inserter = Inserter(pace: pace, delay: script.delays.paste, method: script.pasteMethod)
    let chat = ChatEndpoint(
      answer: script.llmAnswer ?? "", status: script.llmStatus, pace: pace, delay: script.delays.llm,
      ending: script.llmStreamEnding
    )
    let reports = Reports()
    let client = OpenRouterHTTPClient(
      apiKeyProvider: { apiKey },
      session: ChatStubProtocol.session(for: chat),
      metricsSink: { reports.add($0) }
    )
    let controller = DictationController(
      recorder: recorder,
      transcriber: transcriber,
      transcriberSettings: TranscriptionSettings(endpoint: chat.url, model: "replay-file-engine"),
      llm: OpenRouterLLMProvider(client: client, routingPrefProvider: { "auto" }),
      llmSettings: LLMSettings(
        endpoint: chat.url, model: "replay/cleanup-model", systemPrompt: "Clean the transcript."
      ),
      inserter: inserter,
      screenContext: screen,
      releaseTail: script.releaseTail,
      clock: pace.clock
    )
    await controller.updateLLMEnabled(script.llmAnswer != nil)
    await controller.updateScreenContextEnabled(script.screen.enabled)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(true)
    await controller.updateActiveTextFieldEnabled(true)
    await controller.setOnStageTimings { reports.add($0) }
    return DictationReplayHarness(
      controller: controller, recorder: recorder, transcriber: transcriber, inserter: inserter,
      screen: screen, chat: chat, reports: reports, directory: directory, pace: pace, delays: script.delays
    )
  }

  /// Starts a recording and, unless told not to, waits for the read of the selection and the
  /// focused field that starts with it, as a user who talks for longer than that read takes.
  /// On a scripted clock that read's time is then spent before the stop is timed.
  func startRecording(waitForStartRead: Bool = true) async {
    let reads = screen.textReads
    await controller.toggle(userPrompt: "")
    if waitForStartRead { await screen.waitForStartRead(since: reads) }
  }

  /// Starts a dictation, then stops it the way a hotkey would: the key event, the chord guard,
  /// the hop to the controller, then `finish`.
  @discardableResult
  func dictate(waitForStartRead: Bool = true) async -> Run {
    let before = reports.stageTimings.count
    await startRecording(waitForStartRead: waitForStartRead)
    let keyEvent = pace.clock()
    await pace.wait(delays.chordGuard)
    let callback = pace.clock()
    await pace.wait(delays.stopHop)
    let stagePace = pace
    let hop = delays.onCaptureStopped
    await controller.finish(
      userPrompt: "",
      trigger: DictationTriggerTimes(keyEvent: keyEvent, callback: callback),
      onCaptureStopped: { await stagePace.wait(hop) }
    )
    let timings = reports.stageTimings
    return Run(
      timings: timings.count > before ? timings.last : nil,
      inserted: inserter.inserted,
      state: await controller.currentState()
    )
  }

  /// The chat requests' network timings, once `count` have been reported (they arrive on the
  /// session's delegate queue, around the time a request returns).
  func networkMetrics(count: Int, timeout: TimeInterval = 20) async -> [OpenRouterRequestMetrics] {
    let deadline = Date().addingTimeInterval(timeout)
    while reports.networkMetrics.count < count, Date() < deadline {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return reports.networkMetrics
  }

  /// Removes the scratch folder and the chat stub's registration.
  func cleanUp() {
    ChatStubProtocol.remove(chat)
    try? FileManager.default.removeItem(at: directory)
  }
}
