import Foundation
import OSLog
import os.signpost

/// Bounded retry helper for cloud transcription HTTP requests.
/// At most 2 retries (3 attempts), each wait capped at 2 s (a `Retry-After` longer than 2 s
/// returns the error immediately), and total added retry time capped at 4 s on non-timeout paths.
enum CloudHTTPRetry {
  static let maxAttempts = 3
  static let maxWaitSeconds: TimeInterval = 2.0
  static let maxAddedRetrySeconds: TimeInterval = 4.0
  static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]
  static let connectionLostOnly: Set<Int> = [NSURLErrorNetworkConnectionLost]

  static func perform(
    request: URLRequest,
    session: URLSession,
    spLog: OSLog,
    context: String?,
    retryableURLErrorCodes: Set<Int> = connectionLostOnly,
    baseDelay: TimeInterval = 0.5
  ) async throws -> Data {
    let retriesTimeouts = retryableURLErrorCodes.contains(NSURLErrorTimedOut)
    var attempt = 0
    var lastError: Error?
    var retryDeadline: TimeInterval?

    while attempt < maxAttempts {
      try Task.checkCancellation()
      attempt += 1

      var attemptRequest = request
      if attempt > 1, !retriesTimeouts, let retryDeadline {
        let remaining = retryDeadline - DictationClock.now()
        guard remaining > 0.05 else { break }
        attemptRequest.timeoutInterval = min(max(1.0, request.timeoutInterval), remaining)
      }

      let spId = OSSignpostID(log: spLog)
      os_signpost(.begin, log: spLog, name: "HW.net.request", signpostID: spId, "attempt=%ld ctx=%{public}@", attempt, context ?? "-")

      do {
        let (data, response) = try await dataWithAttemptTimeout(for: attemptRequest, session: session)
        os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
          let status = http.statusCode
          let body = String(data: data, encoding: .utf8) ?? "<no body>"
          let httpError = ProviderError.http(status: status, body: body)
          lastError = httpError

          guard retryableStatusCodes.contains(status),
                attempt < maxAttempts,
                let delay = retryDelay(for: http, attempt: attempt, baseDelay: baseDelay) else {
            throw httpError
          }
          if retryDeadline == nil {
            retryDeadline = DictationClock.now() + maxAddedRetrySeconds
          }
          if !retriesTimeouts, let retryDeadline,
             delay >= (retryDeadline - DictationClock.now()) {
            throw httpError
          }
          AppLog.network.error("HTTP \(status, privacy: .public) attempt=\(attempt, privacy: .public)/\(maxAttempts, privacy: .public) retrying in \(delay, format: .fixed(precision: 2), privacy: .public)s")
          try await sleep(seconds: delay)
          continue
        }
        return data
      } catch {
        os_signpost(.end, log: spLog, name: "HW.net.request", signpostID: spId)
        if error is CancellationError { throw error }
        lastError = error
        let nsErr = error as NSError
        let shouldRetry = (nsErr.domain == NSURLErrorDomain)
          && retryableURLErrorCodes.contains(nsErr.code)
        guard attempt < maxAttempts, shouldRetry else { break }
        if retryDeadline == nil {
          retryDeadline = DictationClock.now() + maxAddedRetrySeconds
        }
        let delay = backoffDelay(attempt: attempt, baseDelay: baseDelay)
        if !retriesTimeouts, let retryDeadline,
           delay >= (retryDeadline - DictationClock.now()) {
          break
        }
        try await sleep(seconds: delay)
      }
    }

    throw lastError ?? ProviderError.networkError("Request failed without an error")
  }

  /// Returns `nil` when `Retry-After` exceeds `maxWaitSeconds` (2 s), signalling immediate failure.
  static func retryDelay(
    for response: HTTPURLResponse,
    attempt: Int,
    baseDelay: TimeInterval
  ) -> TimeInterval? {
    if (response.statusCode == 429 || response.statusCode == 503),
       let header = response.value(forHTTPHeaderField: "Retry-After"),
       let seconds = Double(header.trimmingCharacters(in: .whitespacesAndNewlines)),
       seconds.isFinite {
      if seconds > maxWaitSeconds { return nil }
      return max(0, seconds)
    }
    return backoffDelay(attempt: attempt, baseDelay: baseDelay)
  }

  private static func backoffDelay(attempt: Int, baseDelay: TimeInterval) -> TimeInterval {
    let clampedBase = max(0, baseDelay)
    guard clampedBase > 0 else { return 0 }
    let backoff = pow(2.0, Double(max(0, attempt - 1))) * clampedBase
    let jitter = Double.random(in: 0...(clampedBase * 0.5))
    return min(maxWaitSeconds, backoff + jitter)
  }

  private static func sleep(seconds: TimeInterval) async throws {
    guard seconds > 0 else { return }
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
  }

  private static func dataWithAttemptTimeout(
    for request: URLRequest,
    session: URLSession
  ) async throws -> (Data, URLResponse) {
    let timeout = max(0.05, request.timeoutInterval)
    return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
      group.addTask { try await session.data(for: request) }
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
        throw NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown)
      }
      return result
    }
  }
}
