import Foundation
import OSLog

/// Network timings of one chat request, taken from `URLSessionTaskMetrics` and logged as one
/// `[LLMNet]` line. It carries durations, the gateway class, the HTTP status and the protocol
/// only: never the URL, headers, API key, request body or answer.
struct OpenRouterRequestMetrics: Sendable, Equatable {
  enum Kind: String, Sendable {
    case chat
    case stream
  }

  /// The timestamps of one request/response exchange, as `URLSessionTaskTransactionMetrics`
  /// reports them. A reused connection has no lookup, connect or TLS dates.
  struct Transaction: Sendable, Equatable {
    var domainLookupStart: Date?
    var domainLookupEnd: Date?
    var connectStart: Date?
    var connectEnd: Date?
    var secureConnectionStart: Date?
    var secureConnectionEnd: Date?
    var requestStart: Date?
    var requestEnd: Date?
    var responseStart: Date?
    var reusedConnection: Bool
    var networkProtocol: String?
    var status: Int?
  }

  var kind: Kind
  /// `openrouter`, `vercel`, `local` or `custom`: the gateway class, not the host.
  var route: String
  var status: Int?
  var networkProtocol: String?
  var connectionReused: Bool?
  /// Exchanges the task made (more than one after a redirect).
  var transactions: Int
  var dns: TimeInterval?
  /// TCP connect, up to the start of the TLS handshake when there is one.
  var tcp: TimeInterval?
  var tls: TimeInterval?
  /// Sending the request: first to last byte written.
  var request: TimeInterval?
  /// HTTP time to first byte: request start to the first response byte. It is not the first
  /// generated token: an error response has one too, and a streamed answer's first token can
  /// arrive later (`ttft`).
  var ttfb: TimeInterval?
  /// Time to first token: from handing the request to the session until the first piece of
  /// the answer's text arrived, on the monotonic clock. Streamed requests only, and nil when
  /// no text arrived. It includes opening the connection, which `ttfb` does not.
  var ttft: TimeInterval?
  /// The whole task, from creation to completion.
  var total: TimeInterval

  init(kind: Kind, route: String, transaction: Transaction?, transactions: Int, total: TimeInterval) {
    self.kind = kind
    self.route = route
    self.transactions = transactions
    self.total = total
    guard let transaction else { return }
    status = transaction.status
    networkProtocol = transaction.networkProtocol
    connectionReused = transaction.reusedConnection
    dns = Self.span(transaction.domainLookupStart, transaction.domainLookupEnd)
    tcp = Self.span(
      transaction.connectStart, transaction.secureConnectionStart ?? transaction.connectEnd
    )
    tls = Self.span(transaction.secureConnectionStart, transaction.secureConnectionEnd)
    request = Self.span(transaction.requestStart, transaction.requestEnd)
    ttfb = Self.span(transaction.requestStart, transaction.responseStart)
  }

  /// The last exchange describes the connection the answer came over. `taskStatus` is the
  /// task's own response status, used when the exchange does not carry one.
  init(
    kind: Kind, route: String, metrics: URLSessionTaskMetrics, taskStatus: Int? = nil,
    firstToken: TimeInterval? = nil
  ) {
    let last = metrics.transactionMetrics.last
    self.init(
      kind: kind,
      route: route,
      transaction: last.map { exchange in
        Transaction(
          domainLookupStart: exchange.domainLookupStartDate,
          domainLookupEnd: exchange.domainLookupEndDate,
          connectStart: exchange.connectStartDate,
          connectEnd: exchange.connectEndDate,
          secureConnectionStart: exchange.secureConnectionStartDate,
          secureConnectionEnd: exchange.secureConnectionEndDate,
          requestStart: exchange.requestStartDate,
          requestEnd: exchange.requestEndDate,
          responseStart: exchange.responseStartDate,
          reusedConnection: exchange.isReusedConnection,
          networkProtocol: exchange.networkProtocolName,
          status: (exchange.response as? HTTPURLResponse)?.statusCode
        )
      },
      transactions: metrics.transactionMetrics.count,
      total: metrics.taskInterval.duration
    )
    status = status ?? taskStatus
    ttft = firstToken
  }

  /// The gateway class for a chat endpoint. A custom endpoint's host is not logged.
  static func route(for url: URL, local: Bool) -> String {
    if local { return "local" }
    switch url.host?.lowercased() {
    case AppConfig.openrouterChatCompletions.host: return "openrouter"
    case AppConfig.vercelGatewayChatCompletions.host: return "vercel"
    default: return "custom"
    }
  }

  /// `[LLMNet] kind=stream route=openrouter status=200 proto=h2 reused=1 ... ttftMs=412 totalMs=640`
  func logLine() -> String {
    let fields: [(String, String)] = [
      ("kind", kind.rawValue),
      ("route", route),
      ("status", status.map(String.init) ?? "-"),
      ("proto", networkProtocol ?? "-"),
      ("reused", connectionReused.map { $0 ? "1" : "0" } ?? "-"),
      ("transactions", "\(transactions)"),
      ("dnsMs", Self.ms(dns)),
      ("tcpMs", Self.ms(tcp)),
      ("tlsMs", Self.ms(tls)),
      ("requestMs", Self.ms(request)),
      ("ttfbMs", Self.ms(ttfb)),
      ("ttftMs", Self.ms(ttft)),
      ("totalMs", Self.ms(total))
    ]
    return "[LLMNet] " + fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
  }

  private static func span(_ start: Date?, _ end: Date?) -> TimeInterval? {
    guard let start, let end else { return nil }
    return end.timeIntervalSince(start)
  }

  private static func ms(_ seconds: TimeInterval?) -> String {
    guard let seconds else { return "-" }
    return "\(Int((seconds * 1_000).rounded()))"
  }
}

/// When a streamed request was sent and when its first content token arrived, on the monotonic
/// clock. The reader of the stream notes the token; the request's metrics read it afterwards.
final class ChatFirstTokenMark: @unchecked Sendable {
  private let lock = NSLock()
  private let startedAt: TimeInterval
  private var tokenAt: TimeInterval?
  private let clock: @Sendable () -> TimeInterval

  init(clock: @escaping @Sendable () -> TimeInterval = DictationClock.now) {
    self.clock = clock
    startedAt = clock()
  }

  /// Notes the first content token. Later calls change nothing.
  func note() {
    lock.withLock { if tokenAt == nil { tokenAt = clock() } }
  }

  /// Request sent to first content token; nil until one has arrived.
  var elapsed: TimeInterval? {
    lock.withLock { tokenAt.map { $0 - startedAt } }
  }
}

/// Per-task delegates that turn a finished chat request's `URLSessionTaskMetrics` into one
/// `[LLMNet]` log line. They read timings only and never change how the request is made.
enum OpenRouterMetricsCollector {
  typealias Sink = @Sendable (OpenRouterRequestMetrics) -> Void

  static func delegate(
    kind: OpenRouterRequestMetrics.Kind, url: URL, local: Bool, sink: Sink?,
    firstToken: ChatFirstTokenMark? = nil
  ) -> URLSessionTaskDelegate {
    let report = Report(
      kind: kind, route: OpenRouterRequestMetrics.route(for: url, local: local), sink: sink,
      firstToken: firstToken
    )
    return local ? LocalRequest(report: report) : GatewayRequest(report: report)
  }

  private struct Report: Sendable {
    let kind: OpenRouterRequestMetrics.Kind
    let route: String
    let sink: Sink?
    let firstToken: ChatFirstTokenMark?

    func record(_ metrics: URLSessionTaskMetrics, for task: URLSessionTask) {
      let timings = OpenRouterRequestMetrics(
        kind: kind, route: route, metrics: metrics,
        taskStatus: (task.response as? HTTPURLResponse)?.statusCode,
        firstToken: firstToken?.elapsed
      )
      os_log("%{public}@", log: OpenRouterHTTPClient.log, type: .default, timings.logLine())
      sink?(timings)
    }
  }

  private final class GatewayRequest: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: Report
    init(report: Report) { self.report = report }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
      report.record(metrics, for: task)
    }
  }

  /// A local model server also never follows a redirect (see `LocalLLMServer.RedirectRefuser`).
  private final class LocalRequest: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: Report
    init(report: Report) { self.report = report }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
      report.record(metrics, for: task)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}
