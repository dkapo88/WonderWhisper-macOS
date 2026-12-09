import Foundation

/// How long a streamed chat request may stay silent before it has failed. Nothing limits the
/// whole answer: a long one keeps going for as long as it keeps arriving.
struct ChatStreamDeadlines: Sendable, Equatable {
  /// No content token from any request this long after the first one was sent: failed.
  var firstToken: TimeInterval
  /// The longest gap between two stream events once the answer has started.
  var idle: TimeInterval
  /// No content token this long after the first request was sent: a second, identical request
  /// starts (the hedge) and the first of the two to produce content is kept. Nil never hedges.
  var hedgeAfter: TimeInterval?

  /// How long a finished answer's stream is still read, for its usage chunk and `[DONE]`.
  static let drainLimit: TimeInterval = 5
}

/// What a streamed chat request did, in durations and flags only.
struct ChatStreamReport: Sendable, Equatable {
  /// First request sent to the kept answer's first content token. Nil when no token was
  /// streamed, which includes an answer that came as one JSON body.
  var firstToken: TimeInterval?
  /// When the second request started, from the first one; nil when there was none.
  var hedgeStartedAfter: TimeInterval?
  /// Whether the kept answer came from the second request.
  var hedgeWon = false

  var hedged: Bool { hedgeStartedAfter != nil }

  /// The kept request's own time to first token, measured from when that request was sent.
  var requestFirstToken: TimeInterval? {
    guard let firstToken else { return nil }
    return hedgeWon ? firstToken - (hedgeStartedAfter ?? 0) : firstToken
  }
}

/// Why a streamed answer was given up. Its text, if any arrived, is never used.
enum ChatStreamError: Error, LocalizedError, Equatable {
  /// No content token arrived before the first-token deadline.
  case noFirstToken
  /// The answer started and then nothing arrived for the idle timeout.
  case stalled
  /// The model stopped before the answer was complete (`finish_reason` such as `length`).
  case truncated(reason: String)

  var errorDescription: String? {
    switch self {
    case .noFirstToken: return "The AI provider did not start answering in time."
    case .stalled: return "The AI provider stopped sending the answer part-way."
    case .truncated(let reason): return "The AI provider cut the answer short (\(reason))."
    }
  }
}

/// A streamed chat request's whole answer, or why there is none, with what the request did.
struct StreamedChat {
  let result: Result<String, Error>
  let report: ChatStreamReport
}

/// The newest stream data of one request, on the monotonic clock.
private final class ChatStreamActivity: @unchecked Sendable {
  private let lock = NSLock()
  private var lastAt: TimeInterval

  init(at time: TimeInterval) { lastAt = time }

  var last: TimeInterval { lock.withLock { lastAt } }
  func touch(at time: TimeInterval) { lock.withLock { lastAt = time } }
}

private enum ChatStreamEvent {
  /// The request's first content token.
  case token(request: Int, at: TimeInterval)
  /// The answer ended: `reason` is its `finish_reason`, nil when only `[DONE]` said so.
  case finished(request: Int, text: String, reason: String?)
  case failed(request: Int, error: Error)
  case hedgeDue
  case firstTokenDeadline
  case idleDeadline
  case cancelled
}

extension OpenRouterHTTPClient {
  /// Streams `body` and returns the whole answer once the model has finished it.
  ///
  /// - The answer is complete only at a `finish_reason` or `[DONE]`. A stream that closes
  ///   before either, an error event, or a `finish_reason` of `length` is a failure: partial
  ///   text is never returned.
  /// - The text is returned at the `finish_reason`, and the stream is then read to its end
  ///   (the usage chunk and `[DONE]`), so the connection is left reusable and the gateway sees
  ///   a completed request. Nothing stops reading early, at `</OUTPUT>` or anywhere else.
  /// - `deadlines` limit silence, never the whole answer. When no content token has arrived by
  ///   `hedgeAfter`, one more identical request starts. The first of the two to produce
  ///   content is kept and the other is cancelled; there is never a third.
  func completeStreamedChat(
    to url: URL,
    body: ChatRequest,
    deadlines: ChatStreamDeadlines,
    clock: @escaping @Sendable () -> TimeInterval = DictationClock.now
  ) async -> StreamedChat {
    let (events, sink) = AsyncStream<ChatStreamEvent>.makeStream()
    return await withTaskCancellationHandler {
      await raceStreamedChat(
        to: url, body: body, deadlines: deadlines, clock: clock, events: events, sink: sink
      )
    } onCancel: {
      sink.yield(.cancelled)
    }
  }

  private func raceStreamedChat(
    to url: URL,
    body: ChatRequest,
    deadlines: ChatStreamDeadlines,
    clock: @escaping @Sendable () -> TimeInterval,
    events: AsyncStream<ChatStreamEvent>,
    sink: AsyncStream<ChatStreamEvent>.Continuation
  ) async -> StreamedChat {
    let startedAt = clock()
    // The session's own timer counts any byte, keep-alive comments included, so it is only a
    // backstop behind the deadlines here.
    let requestTimeout = max(deadlines.firstToken, deadlines.idle) + 5
    var report = ChatStreamReport()
    var requests: [(task: Task<Void, Never>, activity: ChatStreamActivity)] = []
    var failures = 0
    var kept: Int?
    var idleWatch: Task<Void, Never>?

    func startRequest() {
      let index = requests.count
      let activity = ChatStreamActivity(at: clock())
      let task = Task {
        await self.runStreamedRequest(
          index, to: url, body: body, timeout: requestTimeout, activity: activity,
          clock: clock, sink: sink
        )
      }
      requests.append((task, activity))
      if index > 0 { report.hedgeStartedAfter = clock() - startedAt }
    }

    startRequest()
    let hedgeTimer = deadlines.hedgeAfter.map { delay in
      Self.streamTimer(after: delay) { sink.yield(.hedgeDue) }
    }
    let firstTokenTimer = Self.streamTimer(after: deadlines.firstToken) {
      sink.yield(.firstTokenDeadline)
    }

    var result: Result<String, Error> = .failure(CancellationError())
    loop: for await event in events {
      switch event {
      case .hedgeDue:
        // The first request is still waiting for its first token (a failed one ended the
        // race already): the one hedge starts.
        if kept == nil, requests.count == 1 { startRequest() }

      case .token(let index, let at):
        guard kept == nil else { continue }
        kept = index
        report.firstToken = at - startedAt
        report.hedgeWon = index > 0
        // The slower request ends here: its answer is not needed.
        for (other, request) in requests.enumerated() where other != index { request.task.cancel() }
        let activity = requests[index].activity
        let idle = deadlines.idle
        idleWatch = Task {
          while !Task.isCancelled {
            let remaining = activity.last + idle - clock()
            if remaining <= 0 {
              sink.yield(.idleDeadline)
              return
            }
            do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) } catch { return }
          }
        }

      case .finished(let index, let text, let reason):
        guard kept == nil || kept == index else { continue }
        // An answer with no text at all still ends the race.
        if kept == nil {
          kept = index
          report.hedgeWon = index > 0
        }
        if let reason, OpenRouterStreamParser.isTruncation(reason) {
          result = .failure(ChatStreamError.truncated(reason: reason))
        } else {
          result = .success(text)
        }
        break loop

      case .failed(let index, let error):
        if let kept {
          guard index == kept else { continue }
          result = .failure(error)
          break loop
        }
        // A request that fails before any text is not sent again. With a hedge already in
        // flight, the other request can still answer.
        failures += 1
        result = .failure(error)
        if failures == requests.count { break loop }

      case .firstTokenDeadline:
        guard kept == nil else { continue }
        result = .failure(ChatStreamError.noFirstToken)
        break loop

      case .idleDeadline:
        result = .failure(ChatStreamError.stalled)
        break loop

      case .cancelled:
        result = .failure(CancellationError())
        break loop
      }
    }

    hedgeTimer?.cancel()
    firstTokenTimer.cancel()
    idleWatch?.cancel()
    sink.finish()
    var finishing: Task<Void, Never>?
    if case .success = result, let kept { finishing = requests[kept].task }
    for request in requests where request.task != finishing { request.task.cancel() }
    if let finishing {
      // The finished answer's stream is read to its end, but not forever.
      Task.detached(priority: .utility) {
        try? await Task.sleep(nanoseconds: UInt64(ChatStreamDeadlines.drainLimit * 1_000_000_000))
        finishing.cancel()
      }
    }
    return StreamedChat(result: result, report: report)
  }

  /// One streaming request. It reports its first content token, then its end or its failure,
  /// and keeps reading until the server closes the stream.
  private func runStreamedRequest(
    _ index: Int,
    to url: URL,
    body: ChatRequest,
    timeout: TimeInterval,
    activity: ChatStreamActivity,
    clock: @escaping @Sendable () -> TimeInterval,
    sink: AsyncStream<ChatStreamEvent>.Continuation
  ) async {
    var ended = false
    do {
      let stream = try await openStream(to: url, body: body, timeout: timeout)
      var text = ""
      var sawToken = false
      func add(_ piece: String) {
        guard !piece.isEmpty else { return }
        text += piece
        guard !sawToken else { return }
        sawToken = true
        stream.firstToken.note()
        sink.yield(.token(request: index, at: clock()))
      }
      func end(reason: String?) {
        guard !ended else { return }
        ended = true
        // Remembered only once the answer without the refused field has finished.
        if reason.map(OpenRouterStreamParser.isTruncation) != true { stream.remember() }
        sink.yield(.finished(request: index, text: text, reason: reason))
      }
      // The body of an endpoint that ignored `stream` and answered in one piece.
      var plainBody = ""
      var isEventStream = false
      for try await line in stream.bytes.lines {
        guard OpenRouterStreamParser.isDataLine(line) else {
          if !isEventStream, plainBody.utf8.count < Self.plainAnswerByteLimit {
            plainBody += line + "\n"
          }
          continue
        }
        isEventStream = true
        activity.touch(at: clock())
        // Past the end only the rest of the stream is read: usage, then `[DONE]`.
        guard !ended else { continue }
        switch OpenRouterStreamParser.event(for: line) {
        case .delta(let piece):
          add(piece)
        case .finished(let piece, let reason):
          add(piece)
          end(reason: reason)
        case .done:
          end(reason: nil)
        case .failure(let status, let message):
          throw ProviderError.http(status: status, body: message)
        case .ignore:
          continue
        }
      }
      if !ended, !isEventStream, let answer = try OpenRouterStreamParser.plainAnswer(in: plainBody) {
        // Whole or not at all: this only decodes when the body arrived complete. Nothing was
        // streamed, so there is no first token: the answer's arrival is not noted as one.
        text = answer.text
        end(reason: answer.finishReason)
      }
      if !ended { throw OpenRouterStreamParser.StreamError.endedEarly }
    } catch {
      if !ended { sink.yield(.failed(request: index, error: error)) }
    }
  }

  /// The most of a body that is not an event stream that is kept to decode as one answer.
  private static let plainAnswerByteLimit = 4_000_000

  private static func streamTimer(
    after delay: TimeInterval, fire: @escaping @Sendable () -> Void
  ) -> Task<Void, Never> {
    Task {
      do { try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000)) } catch { return }
      fire()
    }
  }
}

/// How long dictation cleanup waits for a first content token before it sends the second
/// request: measured, per gateway host and model, from the last answers' own first-token
/// times. A model that is normally slow is not hedged on every dictation, and a fast one is
/// hedged as soon as it is clearly late. Kept in memory only.
enum ChatFirstTokenBudget {
  /// Used until `minimumSamples` answers have been timed.
  static let fallback: TimeInterval = 2.5
  static let minimumSamples = 8
  static let capacity = 20
  /// Never hedge sooner than this, however fast the model usually is.
  static let floor: TimeInterval = 1.0
  /// Room above the measured 95th percentile.
  static let margin = 1.25
  private static let lock = NSLock()
  nonisolated(unsafe) private static var samples: [String: [TimeInterval]] = [:]

  static func hedgeDelay(url: URL, model: String) -> TimeInterval {
    hedgeDelay(for: lock.withLock { samples[key(url: url, model: model)] ?? [] })
  }

  /// The 95th percentile (nearest rank) of `samples` with `margin`, never under `floor`.
  static func hedgeDelay(for samples: [TimeInterval]) -> TimeInterval {
    guard samples.count >= minimumSamples else { return fallback }
    let sorted = samples.sorted()
    let rank = Int((Double(sorted.count) * 0.95).rounded(.up))
    return max(floor, sorted[min(sorted.count, max(1, rank)) - 1] * margin)
  }

  static func record(_ firstToken: TimeInterval, url: URL, model: String) {
    guard firstToken >= 0 else { return }
    let key = key(url: url, model: model)
    lock.withLock {
      var recent = samples[key] ?? []
      recent.append(firstToken)
      if recent.count > capacity { recent.removeFirst(recent.count - capacity) }
      samples[key] = recent
    }
  }

  private static func key(url: URL, model: String) -> String {
    "\(url.host ?? "")|\(model.lowercased())"
  }
}
