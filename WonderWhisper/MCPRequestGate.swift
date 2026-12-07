import CryptoKit
import Foundation

/// The outcome of checking a request's credentials.
enum MCPAuthResult: Equatable, Sendable {
  case authorized
  case missing
  case invalid
}

/// Decides whether a request carries valid credentials. The server knows nothing else about
/// authentication, so another scheme (for example OAuth) can be added by implementing this.
protocol MCPAuthenticating: Sendable {
  func authenticate(_ head: MCPHTTPRequestHead) -> MCPAuthResult
}

/// `Authorization: Bearer <token>` against one token. Only a SHA-256 digest of the token is
/// kept, and digests are compared in constant time. With no token set, everything is refused.
final class MCPBearerTokenAuthenticator: MCPAuthenticating, @unchecked Sendable {
  private let lock = NSLock()
  private var expectedDigest: [UInt8]?

  init(token: String? = nil) {
    setToken(token)
  }

  /// Replaces the accepted token at once; the previous one stops working with the next request.
  func setToken(_ token: String?) {
    let digest = token.flatMap { $0.isEmpty ? nil : Self.digest($0) }
    lock.withLock { expectedDigest = digest }
  }

  func authenticate(_ head: MCPHTTPRequestHead) -> MCPAuthResult {
    let values = head.headerValues("Authorization")
    guard !values.isEmpty else { return .missing }
    guard values.count == 1, let presented = Self.bearerToken(from: values[0]) else {
      return .invalid
    }
    guard let expected = lock.withLock({ expectedDigest }) else { return .invalid }
    return MCPConstantTime.equal(Self.digest(presented), expected) ? .authorized : .invalid
  }

  /// The token in `Bearer <token>`, scheme case-insensitive, or nil for anything else.
  static func bearerToken(from value: String) -> String? {
    let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
    let token = parts[1].trimmingCharacters(in: .whitespaces)
    guard !token.isEmpty, token.count <= 512 else { return nil }
    return token
  }

  private static func digest(_ token: String) -> [UInt8] {
    Array(SHA256.hash(data: Data(token.utf8)))
  }
}

enum MCPConstantTime {
  /// Compares without returning early, so timing does not reveal where two values differ.
  /// The loop always runs over the longer input; a length difference also makes it unequal.
  static func equal(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
    var difference: UInt8 = lhs.count == rhs.count ? 0 : 1
    for index in 0..<max(lhs.count, rhs.count) {
      let left = index < lhs.count ? lhs[index] : 0
      let right = index < rhs.count ? rhs[index] : 0
      difference |= left ^ right
    }
    return difference == 0
  }
}

/// Which `Host` and `Origin` values the server accepts. Localhost forms on the server's port
/// always, plus one Tailscale hostname when the user sets it (served over HTTPS by Tailscale
/// Serve). Everything else is refused, which stops DNS rebinding and browser pages on other
/// origins.
struct MCPHostPolicy: Equatable, Sendable {
  static let localHostnames: Set<String> = ["127.0.0.1", "localhost", "[::1]"]

  let port: Int
  let tailscaleHostname: String?

  init(port: Int, tailscaleHostname: String?) {
    self.port = port
    self.tailscaleHostname = tailscaleHostname.flatMap(Self.normalizedHostname)
  }

  /// A lowercase DNS name from what the user typed (a scheme, path or trailing dot are
  /// dropped), or nil when it is not a plausible hostname.
  static func normalizedHostname(_ raw: String) -> String? {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for prefix in ["https://", "http://"] where value.hasPrefix(prefix) {
      value.removeFirst(prefix.count)
    }
    if let slash = value.firstIndex(of: "/") { value = String(value[..<slash]) }
    while value.hasSuffix(".") { value.removeLast() }
    guard !value.isEmpty, value.count <= 253, value.contains("."),
          !localHostnames.contains(value) else { return nil }
    let labels = value.split(separator: ".", omittingEmptySubsequences: false)
    let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
    for label in labels {
      guard !label.isEmpty, label.count <= 63, label.allSatisfy(allowed.contains),
            label.first != "-", label.last != "-" else { return nil }
    }
    return value
  }

  func allowsHost(_ rawHost: String) -> Bool {
    guard let (host, hostPort) = Self.splitHostPort(rawHost.lowercased()) else { return false }
    if Self.localHostnames.contains(host) {
      // Clients always send a non-default port, and the server never listens on port 80.
      return hostPort == port
    }
    if let tailscaleHostname, host == tailscaleHostname {
      return hostPort == nil || hostPort == 443
    }
    return false
  }

  /// An `Origin` header is only sent by browsers (and some proxies). It must be this server's
  /// own origin; any other site, and the opaque `null`, is refused.
  func allowsOrigin(_ rawOrigin: String) -> Bool {
    let origin = rawOrigin.lowercased()
    if Self.localHostnames.contains(where: { origin == "http://\($0):\(port)" }) {
      return true
    }
    if let tailscaleHostname {
      return origin == "https://\(tailscaleHostname)" || origin == "https://\(tailscaleHostname):443"
    }
    return false
  }

  /// `host[:port]` with IPv6 literals in brackets, or nil when malformed.
  static func splitHostPort(_ value: String) -> (String, Int?)? {
    guard !value.isEmpty, value.count <= 300 else { return nil }
    if value.hasPrefix("[") {
      guard let close = value.firstIndex(of: "]") else { return nil }
      let host = String(value[...close])
      let rest = value[value.index(after: close)...]
      if rest.isEmpty { return (host, nil) }
      guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port)
      else { return nil }
      return (host, port)
    }
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    switch parts.count {
    case 1:
      return (String(parts[0]), nil)
    case 2:
      guard let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
      return (String(parts[0]), port)
    default:
      return nil
    }
  }
}

/// Counts failed authentication across all clients (behind Tailscale Serve every request comes
/// from 127.0.0.1, so there is no per-client address to key on). Once `threshold` failures land
/// within `window`, unauthenticated requests get 429 until the oldest failure ages out. A
/// request with the right token still gets through, so a bad client cannot lock out the real
/// agent; the 256-bit token makes guessing hopeless anyway.
final class MCPFailedAuthLimiter: @unchecked Sendable {
  private let lock = NSLock()
  private let threshold: Int
  private let window: TimeInterval
  private let now: @Sendable () -> Date
  private var failures: [Date] = []

  init(threshold: Int = 10, window: TimeInterval = 60,
       now: @escaping @Sendable () -> Date = { Date() }) {
    self.threshold = threshold
    self.window = window
    self.now = now
  }

  /// Seconds until requests are accepted again, or nil when not locked.
  func lockedFor() -> Int? {
    lock.withLock {
      prune()
      guard failures.count >= threshold, let oldest = failures.first else { return nil }
      return max(1, Int((oldest.addingTimeInterval(window).timeIntervalSince(now())).rounded(.up)))
    }
  }

  func recordFailure() {
    lock.withLock {
      prune()
      failures.append(now())
      if failures.count > threshold { failures.removeFirst(failures.count - threshold) }
    }
  }

  private func prune() {
    let cutoff = now().addingTimeInterval(-window)
    failures.removeAll { !$0.isAfter(cutoff) }
  }
}

private extension Date {
  func isAfter(_ other: Date) -> Bool { timeIntervalSince(other) > 0 }
}

/// The checks every request passes before anything else is read: `Host`, `Origin`, the failed
/// attempt limit, then the token. Only the request head is looked at.
final class MCPRequestGate: @unchecked Sendable {
  private let lock = NSLock()
  private var policy: MCPHostPolicy
  let authenticator: any MCPAuthenticating
  let limiter: MCPFailedAuthLimiter

  init(policy: MCPHostPolicy, authenticator: any MCPAuthenticating,
       limiter: MCPFailedAuthLimiter = MCPFailedAuthLimiter()) {
    self.policy = policy
    self.authenticator = authenticator
    self.limiter = limiter
  }

  var hostPolicy: MCPHostPolicy {
    get { lock.withLock { policy } }
    set { lock.withLock { policy = newValue } }
  }

  /// Nil when the request may continue, else the response that refuses it. Refusals carry no
  /// meeting data and do not say which check failed beyond the status.
  func check(_ head: MCPHTTPRequestHead) -> MCPHTTPResponse? {
    let policy = hostPolicy
    let hosts = head.headerValues("Host")
    guard hosts.count == 1 else {
      return .error(400, code: -32600, message: "A single Host header is required")
    }
    guard policy.allowsHost(hosts[0]) else {
      return .error(403, code: -32600, message: "Host not allowed")
    }
    let origins = head.headerValues("Origin")
    if !origins.isEmpty {
      guard origins.count == 1, policy.allowsOrigin(origins[0]) else {
        return .error(403, code: -32600, message: "Origin not allowed")
      }
    }
    switch authenticator.authenticate(head) {
    case .authorized:
      return nil
    case .missing, .invalid:
      if let seconds = limiter.lockedFor() {
        return .error(429, code: -32000, message: "Too many failed attempts",
                      headers: [("Retry-After", String(seconds))])
      }
      limiter.recordFailure()
      return .error(401, code: -32000, message: "Unauthorized",
                    headers: [("WWW-Authenticate", "Bearer realm=\"WonderWhisper\"")])
    }
  }
}
