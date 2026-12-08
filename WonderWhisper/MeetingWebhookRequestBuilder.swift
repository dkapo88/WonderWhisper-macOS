import CryptoKit
import Foundation

/// Assembles the HTTP request for one webhook attempt.
enum MeetingWebhookRequestBuilder {
  static let eventHeader = "X-WonderWhisper-Event"
  static let deliveryHeader = "X-WonderWhisper-Delivery"
  static let timestampHeader = "X-WonderWhisper-Timestamp"
  static let signatureHeader = "X-WonderWhisper-Signature"
  /// The delivery ID again, under the name MausBot and most receivers use for duplicates.
  static let idempotencyHeader = "Idempotency-Key"
  /// The event again, under a name MausBot's event filter reads.
  static let webhookEventHeader = "X-Webhook-Event"
  static let reservedPrefix = "x-wonderwhisper-"

  /// Custom headers may not replace `Content-Type`, `Idempotency-Key`, `X-Webhook-Event` or
  /// any `X-WonderWhisper-*` header (any case). For a MausBot address (`forMausBot`) they also
  /// may not set the other names MausBot reads as the event type or delivery ID.
  static func isReservedHeader(_ name: String, forMausBot: Bool = false) -> Bool {
    let lowered = name.trimmingCharacters(in: .whitespaces).lowercased()
    if lowered.hasPrefix(reservedPrefix)
        || MeetingWebhookMausBotAddress.alwaysReservedHeaders.contains(lowered) {
      return true
    }
    return forMausBot && MeetingWebhookMausBotAddress.mausBotReservedHeaders.contains(lowered)
  }

  /// The delivery ID as sent in the body's `deliveryId` and in both delivery headers.
  static func deliveryIDString(_ id: UUID) -> String {
    id.uuidString
  }

  /// A header name must be a non-empty HTTP token.
  static func isValidHeaderName(_ name: String) -> Bool {
    let allowed = CharacterSet(
      charactersIn: "!#$%&'*+-.^_`|~0123456789"
        + "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    )
    return !name.isEmpty && name.unicodeScalars.allSatisfy { allowed.contains($0) }
  }

  static func headers(
    event: MeetingWebhookEvent,
    deliveryID: UUID,
    timestamp: Int,
    body: Data,
    signingSecret: String?,
    userAgent: String,
    customHeaders: [String: String],
    forMausBot: Bool = false
  ) -> [String: String] {
    var headers: [String: String] = ["User-Agent": userAgent]
    for (name, value) in customHeaders.sorted(by: { $0.key < $1.key }) {
      let trimmed = name.trimmingCharacters(in: .whitespaces)
      // A saved header that is now reserved is never sent (the editor flags it).
      guard isValidHeaderName(trimmed), !isReservedHeader(trimmed, forMausBot: forMausBot) else {
        continue
      }
      // Case-insensitive replacement, so a custom User-Agent wins over the default.
      if let existing = headers.keys.first(where: { $0.lowercased() == trimmed.lowercased() }) {
        headers.removeValue(forKey: existing)
      }
      headers[trimmed] = value
    }
    headers["Content-Type"] = "application/json"
    headers[eventHeader] = event.rawValue
    headers[webhookEventHeader] = event.rawValue
    let delivery = deliveryIDString(deliveryID)
    headers[deliveryHeader] = delivery
    headers[idempotencyHeader] = delivery
    headers[timestampHeader] = String(timestamp)
    if let signingSecret, !signingSecret.isEmpty {
      headers[signatureHeader] = MeetingWebhookSigner.signature(
        secret: signingSecret,
        timestamp: timestamp,
        body: body
      )
    }
    return headers
  }

  static func request(for job: MeetingWebhookDeliveryJob, at date: Date) -> URLRequest {
    let timestamp = Int(date.timeIntervalSince1970)
    var request = URLRequest(
      url: job.url,
      cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: MeetingWebhookRetryPolicy.requestTimeout
    )
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.httpBody = job.body
    let headers = headers(
      event: job.event,
      deliveryID: job.deliveryID,
      timestamp: timestamp,
      body: job.body,
      signingSecret: job.signingSecret,
      userAgent: job.userAgent,
      customHeaders: job.customHeaders,
      forMausBot: MeetingWebhookMausBotAddress.matches(job.url.absoluteString)
    )
    for (name, value) in headers {
      request.setValue(value, forHTTPHeaderField: name)
    }
    return request
  }
}

/// HMAC-SHA256 signature over `"<unix timestamp>.<raw body>"`, sent as
/// `X-WonderWhisper-Signature: sha256=<lowercase hex>`.
enum MeetingWebhookSigner {
  static let headerPrefix = "sha256="

  static func signature(secret: String, timestamp: Int, body: Data) -> String {
    var message = Data("\(timestamp).".utf8)
    message.append(body)
    let key = SymmetricKey(data: Data(secret.utf8))
    let code = HMAC<SHA256>.authenticationCode(for: message, using: key)
    return headerPrefix + MeetingWebhookFingerprint.hex(code)
  }

  /// A new random signing secret: 32 random bytes as lowercase hex.
  static func generateSecret() -> String {
    let key = SymmetricKey(size: .bits256)
    return key.withUnsafeBytes { MeetingWebhookFingerprint.hex($0) }
  }
}
