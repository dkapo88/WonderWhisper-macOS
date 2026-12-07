import Foundation
import OSLog
import os.signpost

/// Shared retry and per-attempt wall-clock timeout helper for cloud transcription HTTP uploads.
/// Retries transient HTTP status codes (408, 429, 500, 502, 503, 504) and transient URL errors
/// with bounded exponential backoff and jitter while failing fast on 4xx client errors.
enum CloudHTTPRetry {
  static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]
  static let retryableURLErrorCodes: Set<Int> = [
    NSURLErrorTimedOut,
    NSURLErrorNetworkConnectionLost,
    NSURLErrorCannotFindHost,
    NSURLErrorCannotConnectToHost,
    NSURLErrorNotConnectedToInternet,
    NSURLErrorDNSLookupFailed
  ]

  static func perform(
    request: URLRequest,
    session: URLSession,
    spLog: OSLog,
    context: String?,
    maxAttempts: Int = 3,
    baseDelay: TimeInterval = 0.5
  ) async throws -> Data {
    let attempts = max(1, maxAttempts)
    let start = Date()
    var attempt = 0
    var lastError: Error?

    while attempt < attempts {
      try Task.checkCancellation()
      attempt += 1
      let spId = OSSignpostID(log: spLog)
      os_signpost(
        .begin,
        log: spLog,
        name: "HW.net.request",
        signpostID: spId,
        "attempt=%ld ctx=%{public}@ path=%{public}@",
        attempt,
        context ?? "-",
        request.url?.lastPathComponent ?? "<url>"
      )

      do {
        let (data, response) = try await dataWithAttemptTimeout(for: request, session: session)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
          let status = http.statusCode
          let body = String(data: data, encoding: .utf8) ?? "<no body>"
          let httpError = ProviderError.http(status: status, body: body)
          lastError = httpError

          if retryableStatusCodes.contains(status), attempt < attempts {
            let delay = retryDelay(for: http, attempt: attempt, baseDelay: baseDelay)
            AppLog.network.error(
              "HTTP \(status, privacy: .public) for \(request.url?.absoluteString ?? "<url>", privacy: .public) attempt=\(attempt, privacy: .public)/\(attempts, privacy: .public) retrying in \(delay, format: .fixed(precision: 2), privacy: .public)s"
            )
            os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)
            try await sleep(seconds: delay)
            continue
          }

          AppLog.network.error(
            "HTTP \(status, privacy: .public) for \(request.url?.absoluteString ?? "<url>", privacy: .public) attempt=\(attempt, privacy: .public) in \(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s body=\(body.prefix(1000), privacy: .public)"
          )
          os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)
          throw httpError
        }

        AppLog.network.log(
          "OK \(((response as? HTTPURLResponse)?.statusCode ?? -1), privacy: .public) for \(request.url?.lastPathComponent ?? "<url>", privacy: .public) attempt=\(attempt, privacy: .public) in \(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s"
        )
        os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)
        return data
      } catch {
        os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)
        if error is CancellationError {
          throw error
        }
        lastError = error
        let nsErr = error as NSError
        let diagnostic = (error as? ProviderError)?.diagnosticDescription
          ?? "\(nsErr.domain) code=\(nsErr.code) \(nsErr.localizedDescription)"
        AppLog.network.error(
          "Attempt \(attempt, privacy: .public) failed req=\(request.value(forHTTPHeaderField: "X-WW-Request-ID") ?? "?", privacy: .public) ctx=\(context ?? "-", privacy: .public) error=\(diagnostic, privacy: .public)"
        )

        let shouldRetry = (nsErr.domain == NSURLErrorDomain)
          && retryableURLErrorCodes.contains(nsErr.code)
        if attempt >= attempts || !shouldRetry {
          break
        }
        let delay = backoffDelay(attempt: attempt, baseDelay: baseDelay)
        AppLog.network.log(
          "Retrying in \(String(format: "%.2f", delay), privacy: .public)s (attempt \(attempt + 1, privacy: .public)/\(attempts, privacy: .public))"
        )
        try await sleep(seconds: delay)
      }
    }

    throw lastError ?? ProviderError.networkError("Request failed without an error")
  }

  static func retryDelay(
    for response: HTTPURLResponse,
    attempt: Int,
    baseDelay: TimeInterval
  ) -> TimeInterval {
    if (response.statusCode == 429 || response.statusCode == 503),
       let header = response.value(forHTTPHeaderField: "Retry-After"),
       let seconds = Double(header.trimmingCharacters(in: .whitespacesAndNewlines)),
       seconds.isFinite {
      return max(0, min(10.0, seconds))
    }
    return backoffDelay(attempt: attempt, baseDelay: baseDelay)
  }

  private static func backoffDelay(attempt: Int, baseDelay: TimeInterval) -> TimeInterval {
    let clampedBase = max(0, baseDelay)
    guard clampedBase > 0 else { return 0 }
    let backoff = pow(2.0, Double(max(0, attempt - 1))) * clampedBase
    let jitter = Double.random(in: 0...(clampedBase * 0.5))
    return min(10.0, backoff + jitter)
  }

  private static func sleep(seconds: TimeInterval) async throws {
    guard seconds > 0 else { return }
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
  }

  /// Enforces per-attempt wall-clock timeout regardless of CFNetwork internals.
  private static func dataWithAttemptTimeout(
    for request: URLRequest,
    session: URLSession
  ) async throws -> (Data, URLResponse) {
    let timeout = max(1.0, request.timeoutInterval)
    return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
      group.addTask {
        try await session.data(for: request)
      }
      group.addTask {
        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        throw NSError(
          domain: NSURLErrorDomain,
          code: NSURLErrorTimedOut,
          userInfo: [NSLocalizedDescriptionKey: "Attempt timed out after \(Int(timeout))s"]
        )
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else {
        throw NSError(
          domain: NSURLErrorDomain,
          code: NSURLErrorUnknown,
          userInfo: [NSLocalizedDescriptionKey: "No result"]
        )
      }
      return result
    }
  }
}
