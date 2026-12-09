import Foundation
import OSLog
import os.signpost

/// Multipart upload client shared by the Groq, Cohere and xAI batch transcription providers.
/// Each provider's `Profile` (next to its provider) holds only what differs: session, signposts,
/// retried URL errors, extra headers and key check. Retries go through `CloudHTTPRetry`.
struct MultipartHTTPClient {
  struct MultipartFile {
    let fieldName: String
    let filename: String
    let mimeType: String
    let data: Data
  }

  struct Profile: Sendable {
    enum Telemetry: Sendable {
      /// Groq: `AppLog.network` lines around the upload and a "prepare" signpost event.
      case requestLog
      /// Cohere and xAI: one named signpost interval around the upload.
      case uploadSignpost(StaticString)
    }

    /// Transient URL errors that Groq and Cohere retry; xAI keeps the `CloudHTTPRetry` default.
    static let transientURLErrorCodes: Set<Int> = [
      NSURLErrorTimedOut,
      NSURLErrorNetworkConnectionLost,
      NSURLErrorCannotFindHost,
      NSURLErrorCannotConnectToHost
    ]

    let spLog: OSLog
    let telemetry: Telemetry
    let defaultSession: @Sendable () -> URLSession
    var retryableURLErrorCodes: Set<Int> = CloudHTTPRetry.connectionLostOnly
    var extraHeaders: [String: String] = [:]
    /// Throws for a key the provider would reject; runs on the trimmed, non-empty key.
    var validateKey: @Sendable (String) throws -> Void = { _ in }
  }

  let apiKeyProvider: () -> String?
  private let profile: Profile
  private let customSession: URLSession?
  private let retryBaseDelay: TimeInterval

  init(
    _ profile: Profile,
    apiKeyProvider: @escaping () -> String?,
    session: URLSession? = nil,
    retryBaseDelay: TimeInterval = 0.5
  ) {
    self.profile = profile
    self.apiKeyProvider = apiKeyProvider
    self.customSession = session
    self.retryBaseDelay = retryBaseDelay
  }

  /// Opens the connection an upload to `url` will use, ahead of that upload (see
  /// `ConnectionPrewarmer`). Only the provider's own session is warmed, never an injected one.
  func prewarm(_ url: URL) {
    guard customSession == nil else { return }
    ConnectionPrewarmer.shared.warm(url, session: profile.defaultSession)
  }

  private func authHeader() throws -> String {
    guard let rawKey = apiKeyProvider() else { throw ProviderError.missingAPIKey }
    let key = KeychainService.normalizedSecret(rawKey)
    guard !key.isEmpty else { throw ProviderError.missingAPIKey }
    try profile.validateKey(key)
    return "Bearer \(key)"
  }

  func postMultipart(
    to url: URL,
    fields: [(String, String)],
    files: [MultipartFile],
    timeout: TimeInterval,
    context: String? = nil
  ) async throws -> Data {
    let reqID = UUID().uuidString
    if case .requestLog = profile.telemetry {
      AppLog.network.log("POST Multipart [\(context ?? "-", privacy: .public)] to \(url.absoluteString, privacy: .public) with \(files.count, privacy: .public) file(s) req=\(reqID, privacy: .public)")
      let totalBytes = files.reduce(0) { $0 + $1.data.count }
      os_signpost(.event, log: profile.spLog, name: "HW.net.upload.prepare", "req=%{public}@ bytes=%{public}ld files=%{public}ld", reqID, totalBytes, files.count)
    }
    let boundary = "Boundary-\(UUID().uuidString)"
    var body = Data()
    let filesBytes = files.reduce(0) { $0 + $1.data.count }
    body.reserveCapacity(filesBytes + (fields.count * 128) + (files.count * 512) + 1024)

    func append(_ string: String) {
      body.append(Data(string.utf8))
    }

    for (name, value) in fields {
      append("--\(boundary)\r\n")
      append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
      append("\(value)\r\n")
    }

    for file in files {
      append("--\(boundary)\r\n")
      append("Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.filename)\"\r\n")
      append("Content-Type: \(file.mimeType)\r\n\r\n")
      body.append(file.data)
      append("\r\n")
    }
    append("--\(boundary)--\r\n")

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = "POST"
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(try authHeader(), forHTTPHeaderField: "Authorization")
    request.setValue(context ?? "-", forHTTPHeaderField: "X-WW-Context")
    request.setValue(reqID, forHTTPHeaderField: "X-WW-Request-ID")
    for (name, value) in profile.extraHeaders {
      request.setValue(value, forHTTPHeaderField: name)
    }
    request.networkServiceType = .voice
    request.httpBody = body

    let signpostID = OSSignpostID(log: profile.spLog)
    switch profile.telemetry {
    case .requestLog:
      AppLog.network.log("Multipart body ready req=\(reqID, privacy: .public) bytes=\(body.count, privacy: .public) timeout=\(timeout, format: .fixed(precision: 1), privacy: .public)s")
    case .uploadSignpost(let name):
      os_signpost(
        .begin, log: profile.spLog, name: name, signpostID: signpostID,
        "req=%{public}s bytes=%{public}lu", reqID, UInt(body.count)
      )
    }
    defer {
      if case .uploadSignpost(let name) = profile.telemetry {
        os_signpost(.end, log: profile.spLog, name: name, signpostID: signpostID)
      }
    }

    return try await CloudHTTPRetry.perform(
      request: request,
      session: customSession ?? profile.defaultSession(),
      spLog: profile.spLog,
      context: context,
      retryableURLErrorCodes: profile.retryableURLErrorCodes,
      baseDelay: retryBaseDelay
    )
  }
}
