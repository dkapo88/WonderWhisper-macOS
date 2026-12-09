import AppKit
import Foundation

/// Owns the MCP server for Settings: the on/off switch, port, Tailscale hostname, the access
/// token and the server's status. Settings live in `AppConfig.defaults`; the token lives only in
/// the Keychain (and in memory while the app runs), never in preferences, logs or files.
@MainActor
final class MCPServerController: ObservableObject {
  /// Under the test runner the token lives in memory, never in the Keychain.
  /// It never finds Tailscale there either, so tests cannot change network settings.
  static let shared = AppConfig.isTestRun
    ? MCPServerController(tokenStore: MCPInMemoryTokenStore(), funnel: .disabled)
    : MCPServerController()

  enum DefaultsKey {
    static let enabled = "mcp.server.enabled"
    static let port = "mcp.server.port"
    static let tailscaleHostname = "mcp.server.tailscaleHostname"
    /// Set when a regenerated token could not be saved and the old one could not be confirmed
    /// removed from the Keychain. While set, a stored token is never used. Not a secret.
    static let retiredTokenPending = "mcp.server.retiredTokenPending"
  }

  /// Not a common development port, and none of the ports other local tools here use.
  static let defaultPort = 7373
  static let portRange = 1024...65535

  enum Status: Equatable {
    case stopped
    case starting
    case running(port: Int)
    case portInUse(port: Int)
    case failed(String)
  }

  @Published private(set) var isEnabled: Bool
  @Published private(set) var port: Int
  @Published private(set) var tailscaleHostname: String
  @Published private(set) var status: Status = .stopped
  @Published private(set) var token: String?
  @Published private(set) var tokenError: String?
  @Published private(set) var publicAccess: PublicAccess = .unknown
  /// Newest first; in memory only.
  @Published private(set) var accessLog: [MCPAccessLogEntry] = []

  /// Public access through Tailscale Funnel, as Settings shows it.
  enum PublicAccess: Equatable {
    case unknown
    case checking
    case unavailable(String)
    case off
    /// `https://<hostname>/mcp` is reachable from the internet.
    case on(hostname: String)
    case conflict(hostname: String)
    case working(turningOn: Bool)
    case failed(String)

    var isOn: Bool {
      if case .on = self { return true }
      return false
    }
  }

  private let defaults: UserDefaults
  private let tokenStore: any MCPTokenStoring
  private let meetingsDirectory: () -> URL
  private let limits: MCPServerLimits
  private let authenticator = MCPBearerTokenAuthenticator()
  private let limiter = MCPFailedAuthLimiter()
  private let publicLimiter = MCPFailedAuthLimiter.publicLimiter()
  private let rateLimiter = MCPRequestRateLimiter.local()
  private let publicRateLimiter = MCPRequestRateLimiter.publicLimiter()
  private let funnel: MCPTailscaleFunnel
  /// At most one update is queued however many requests arrive; it reads the latest entries
  /// when it runs, so a Clear is never undone by an older snapshot.
  private lazy var log: MCPAccessLog = MCPAccessLog { [weak self] in
    DispatchQueue.main.async {
      MainActor.assumeIsolated { self?.publishAccessLog() }
    }
  }
  /// Whether the gate serves requests that come through Funnel.
  private var publicAccessAllowed = false
  private var funnelTask: Task<Void, Never>?
  private let sessions = MCPFunnelSessionSlot()
  private let routes = MCPFunnelRouteTracker()
  /// How long to wait before trying again to remove a persistent route Tailscale still reports.
  var routeRetryInterval: TimeInterval = 5
  private var funnelGeneration = 0
  /// Whether Tailscale last reported a public route to the MCP port that the app can't remove.
  /// The listener then refuses every request until the route is gone.
  private var externalRoute = false {
    didSet { gate?.servesRequests = !externalRoute }
  }
  private var gate: MCPRequestGate?
  private var server: MCPHTTPServer?
  /// Listeners kept bound until the Funnel that forwarded to them has ended, so Funnel never
  /// points at a free port another program could take.
  private var retiringServers: [MCPHTTPServer] = []
  private var startWhenRetired = false
  private var generation = 0

  init(
    defaults: UserDefaults = AppConfig.defaults,
    tokenStore: any MCPTokenStoring = MCPKeychainTokenStore(),
    meetingsDirectory: @escaping () -> URL = { MCPMeetingReader.appMeetingsDirectory },
    limits: MCPServerLimits = .standard,
    funnel: MCPTailscaleFunnel = MCPTailscaleFunnel()
  ) {
    self.defaults = defaults
    self.tokenStore = tokenStore
    self.meetingsDirectory = meetingsDirectory
    self.limits = limits
    self.funnel = funnel
    let settings = Self.loadSettings(from: defaults)
    isEnabled = settings.enabled
    port = settings.port
    tailscaleHostname = settings.tailscaleHostname
  }

  /// Settings as stored, with defaults for anything missing or of the wrong type (older
  /// installs have none of these keys).
  static func loadSettings(
    from defaults: UserDefaults
  ) -> (enabled: Bool, port: Int, tailscaleHostname: String) {
    let enabled = defaults.object(forKey: DefaultsKey.enabled) as? Bool ?? false
    let storedPort = defaults.object(forKey: DefaultsKey.port) as? Int
    let port = storedPort.flatMap { portRange.contains($0) ? $0 : nil } ?? defaultPort
    let host = defaults.object(forKey: DefaultsKey.tailscaleHostname) as? String ?? ""
    return (enabled, port, host)
  }

  // MARK: - Derived values

  var localURL: String { "http://127.0.0.1:\(port)\(MCPProtocolHandler.endpointPath)" }

  var normalizedTailscaleHostname: String? {
    MCPHostPolicy.normalizedHostname(tailscaleHostname)
  }

  var remoteURL: String? {
    normalizedTailscaleHostname.map { "https://\($0)\(MCPProtocolHandler.endpointPath)" }
  }

  var tailscaleHostnameIsInvalid: Bool {
    !tailscaleHostname.trimmingCharacters(in: .whitespaces).isEmpty
      && normalizedTailscaleHostname == nil
  }

  // MARK: - Actions

  /// Called once at launch: starts the server if the user turned it on earlier.
  func startIfEnabled() {
    guard isEnabled, server == nil else { return }
    // Funnel's state is read once the server is running (see `apply(_:)`).
    startServer()
  }

  func setEnabled(_ enabled: Bool) {
    guard enabled != isEnabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: DefaultsKey.enabled)
    if enabled {
      startServer()
    } else {
      stopServer()
      // Nothing answers when the server is off, but leave no public route behind either.
      turnOffPublicAccessIfOn()
    }
  }

  /// Applies a new port. Returns false (and changes nothing) when it is out of range.
  @discardableResult
  func setPort(_ newPort: Int) -> Bool {
    guard Self.portRange.contains(newPort) else { return false }
    guard newPort != port else { return true }
    // Funnel forwards to the old port; take it down rather than leave a dead public route.
    turnOffPublicAccessIfOn()
    port = newPort
    defaults.set(newPort, forKey: DefaultsKey.port)
    if isEnabled {
      stopServer()
      startServer()
    }
    return true
  }

  func setTailscaleHostname(_ value: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != tailscaleHostname else { return }
    tailscaleHostname = trimmed
    defaults.set(trimmed, forKey: DefaultsKey.tailscaleHostname)
    gate?.hostPolicy = hostPolicy
  }

  /// Loads the token for display, creating one if none exists yet.
  func loadToken() {
    guard token == nil else { return }
    if defaults.bool(forKey: DefaultsKey.retiredTokenPending) {
      // The stored token may be one the user retired: replace it rather than trust it.
      regenerateToken()
      return
    }
    switch tokenStore.load() {
    case let .found(stored) where stored.hasPrefix(MCPToken.prefix):
      token = stored
      tokenError = nil
    case .found, .notFound:
      regenerateToken()
    case let .failed(status):
      tokenError = "Couldn't read the token from the Keychain (status \(status))."
    }
    authenticator.setToken(token)
    if publicAccessBlocker != nil { turnOffPublicAccessIfOn() }
  }

  /// Makes a new token. The old one stops working at once, even if saving the new one fails.
  func regenerateToken() {
    authenticator.setToken(nil)
    token = nil
    let newToken: String
    do {
      newToken = try MCPToken.generate()
    } catch {
      tokenError = "Couldn't generate a token. Try again."
      turnOffPublicAccessIfOn()
      return
    }
    do {
      try tokenStore.save(newToken)
      defaults.removeObject(forKey: DefaultsKey.retiredTokenPending)
      token = newToken
      tokenError = nil
      authenticator.setToken(newToken)
    } catch {
      // Never leave the old token usable: remove it and accept no token until a save works.
      if tokenStore.delete() {
        defaults.removeObject(forKey: DefaultsKey.retiredTokenPending)
        tokenError = "Couldn't save the new token in the Keychain. The old token no longer "
          + "works. Try Regenerate again."
      } else {
        // Fail closed: until a new token is saved, no stored token is used, also after a
        // restart.
        defaults.set(true, forKey: DefaultsKey.retiredTokenPending)
        tokenError = "Couldn't save the new token or confirm the old one was removed from "
          + "the Keychain. No token works, also after a restart, until Regenerate succeeds."
      }
      turnOffPublicAccessIfOn()
    }
  }

  func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  /// Starts again after a failure such as a port in use.
  func restart() {
    guard isEnabled else { return }
    stopServer()
    startServer()
  }

  /// Stops the server and ends the app's Funnel, for tests and app termination.
  func shutdown() {
    endPublicAccessForQuit()
    stopServer()
  }

  // MARK: - Public access (Tailscale Funnel)

  var publicURL: String? {
    guard case let .on(hostname) = publicAccess else { return nil }
    return "https://\(hostname)\(MCPProtocolHandler.endpointPath)"
  }

  /// Why public access can't be turned on now, or nil when it can. Public access needs this
  /// server running on its port and a strong token in place: it never opens without
  /// authentication, and never publishes a port some other program holds.
  var publicAccessBlocker: String? {
    if !isEnabled { return "Turn on the MCP server first." }
    guard status == .running(port: port) else {
      return "The MCP server isn't running on port \(port)."
    }
    if tokenError != nil || defaults.bool(forKey: DefaultsKey.retiredTokenPending) {
      return "Fix the access token first."
    }
    guard let token, MCPToken.isStrong(token) else {
      return "An access token is needed first."
    }
    return nil
  }

  /// Reads Funnel's state from Tailscale. The app's own Funnel is on while its process runs.
  /// A persistent route to the MCP port (set up outside the app, or left from an older build)
  /// is never trusted: it is removed.
  func refreshPublicAccess() {
    guard !isFunnelBusy else { return }
    if let session = sessions.current, session.isRunning {
      publicAccess = .on(hostname: session.hostname)
      return
    }
    publicAccess = .checking
    let port = self.port
    let routes = self.routes
    runFunnelTask { funnel in
      let state = await funnel.status(port: port)
      routes.note(state, port: port)
      return { self.apply(funnelState: state, port: port) }
    }
  }

  /// Publishes the MCP server with Tailscale Funnel. Refused without a strong token.
  func turnOnPublicAccess() {
    guard !isFunnelBusy else { return }
    if let blocker = publicAccessBlocker {
      publicAccess = .failed(blocker)
      return
    }
    publicAccess = .working(turningOn: true)
    let port = self.port
    let sessions = self.sessions
    // Launching is allowed only until the listener goes away (see `stopServer()`).
    let ticket = sessions.open()
    let routes = self.routes
    runFunnelTask { funnel in
      // The session is held in `sessions` from launch, so a Turn Off queued meanwhile stops it
      // even if this result is dropped.
      let result = await funnel.start(port: port, in: sessions, ticket: ticket, routes: routes)
      // A start that succeeded removed any persistent route to the port first.
      if case .success = result { routes.clear(port) }
      return {
        switch result {
        case let .success(session):
          self.externalRoute = false
          self.finishTurningOn(session: session, port: port)
        case let .failure(error):
          self.allowPublicRequests(false)
          if case let .conflict(hostname) = error {
            self.publicAccess = .conflict(hostname: hostname)
          } else if case .external = error {
            self.externalRoute = true
            self.publicAccess = .failed(error.message)
          } else {
            self.publicAccess = .failed(error.message)
          }
        }
      }
    }
  }

  /// Stops serving public requests at once, then ends the app's Funnel and removes any
  /// persistent route to the MCP port.
  func turnOffPublicAccess() {
    allowPublicRequests(false)
    publicAccess = .working(turningOn: false)
    let port = self.port
    let sessions = self.sessions
    let routes = self.routes
    runFunnelTask { funnel in
      let session = sessions.take()
      await session?.stop()
      let result = await funnel.disable(port: port)
      routes.note(removal: result, port: port)
      return {
        switch result {
        case .success:
          self.externalRoute = false
          self.publicAccess = .off
        case .failure(.unavailable) where session != nil:
          // Our Funnel ended with its process, and start() leaves no persistent route.
          self.publicAccess = .off
        case let .failure(error):
          if case .external = error { self.externalRoute = true }
          // Requests through Funnel still get 403: the app refuses them while this is off.
          self.publicAccess = .failed("Couldn't turn Funnel off: \(error.message) Public "
            + "requests are refused meanwhile.")
        }
      }
    }
  }

  func clearAccessLog() {
    log.clear()
  }

  private func publishAccessLog() {
    accessLog = log.takeChanges()
  }

  private var isFunnelBusy: Bool {
    switch publicAccess {
    case .working, .checking: return true
    default: return false
    }
  }

  /// Turns public access off when it is on or on its way.
  private func turnOffPublicAccessIfOn() {
    switch publicAccess {
    case .on, .working(turningOn: true), .checking:
      turnOffPublicAccess()
    default:
      if publicAccessAllowed { turnOffPublicAccess() }
    }
  }

  /// Runs Tailscale commands one operation at a time, in order, off the main thread. Only the
  /// newest operation's result is applied, so a Turn Off is never undone by an earlier Turn On
  /// that finishes after it.
  /// Background work (`supersedes: false`) runs in the same order but never drops the result
  /// of a user's operation.
  private func runFunnelTask(
    supersedes: Bool = true,
    _ work: @escaping @Sendable (MCPTailscaleFunnel) async -> @MainActor () -> Void
  ) {
    let funnel = self.funnel
    let previous = funnelTask
    let routes = self.routes
    if supersedes { funnelGeneration += 1 }
    let generation = funnelGeneration
    routes.beginOperation()
    funnelTask = Task.detached(priority: .utility) { [weak self] in
      await previous?.value
      let apply = await work(funnel)
      await MainActor.run {
        defer { routes.endOperation() }
        guard let self, self.funnelGeneration == generation else { return }
        apply()
      }
    }
  }

  /// Returns once no persistent Funnel route to `port` may remain: queued Tailscale work has
  /// finished and any route found was confirmed removed. Until then (Tailscale still reports
  /// the route, or can't be read) it tries again, so the caller keeps its listener bound.
  private func confirmNoRoute(to port: Int) async {
    let routes = self.routes
    while !Task.isCancelled {
      await waitForPublicAccessWork()
      guard routes.mayHaveRoute(to: port) else { return }
      runFunnelTask(supersedes: false) { funnel in
        let result = await funnel.disable(port: port)
        routes.note(removal: result, port: port)
        return { [weak self] in
          guard let self, case .success = result, port == self.port, self.externalRoute else {
            return
          }
          // The route is gone: serve again, and show the state afresh (the restarted
          // listener checks once it runs).
          self.externalRoute = false
          self.quitWasCancelled()
        }
      }
      await waitForPublicAccessWork()
      guard routes.mayHaveRoute(to: port) else { return }
      try? await Task.sleep(nanoseconds: UInt64(routeRetryInterval * 1e9))
    }
  }

  /// Waits for queued Tailscale work, for tests.
  func waitForPublicAccessWork() async {
    while let task = funnelTask {
      await task.value
      if funnelTask == task { return }
    }
  }

  private func finishTurningOn(session: MCPFunnelSession, port: Int) {
    // The token may have gone, or the server been turned off, while Tailscale was working.
    guard publicAccessBlocker == nil, port == self.port, session.isRunning else {
      turnOffPublicAccess()
      return
    }
    session.onExit { [weak self, weak session] in
      Task { @MainActor [weak self] in
        guard let self, let session else { return }
        self.funnelEnded(session)
      }
    }
    setTailscaleHostname(session.hostname)
    allowPublicRequests(true)
    publicAccess = .on(hostname: session.hostname)
  }

  /// The app's Funnel process ended without Turn Off (Tailscale quit, signed out, or killed).
  private func funnelEnded(_ session: MCPFunnelSession) {
    guard sessions.take(ifCurrent: session) else { return }
    allowPublicRequests(false)
    publicAccess = .failed("Tailscale Funnel stopped, so public access is off.")
  }

  /// Last resort at app termination (a normal quit has already waited in
  /// `beginQuitShutdown`): closes the watchdog pipes without waiting. After a crash the watchdog
  /// ends Funnel the same way, on a best-effort basis.
  func endPublicAccessForQuit() {
    allowPublicRequests(false)
    sessions.close().forEach { $0.stopNow() }
  }

  /// After the user called a quit off: show Funnel's real state again. The quit dropped the
  /// results of Tailscale work still running, so a check could otherwise look busy forever.
  /// Also used once an external route is confirmed gone.
  func quitWasCancelled() {
    publicAccess = .unknown
    if status == .running(port: port) { refreshPublicAccess() }
  }

  /// Whether a Funnel process (running, or still being stopped) is alive.
  var hasRunningFunnel: Bool { sessions.hasRunning }

  /// For a normal quit, called unconditionally. Closes Funnel at once, so no Turn On still
  /// under way can launch it afterwards, and drops the result of any Funnel operation still
  /// running. Returns nil when nothing needs ending, so the app may quit at once. Otherwise
  /// returns a task that ends every Funnel process with the listener still bound, waits for
  /// queued Tailscale work, the removal of any persistent route and listeners still being
  /// retired, and finishes within about `limit` seconds: at the limit the remaining processes
  /// are killed at once.
  ///
  /// The task's value says whether the app may quit: false when a persistent route Tailscale
  /// still reports (or can't confirm removed) remains, since quitting would free the port
  /// while that route still forwards to it.
  func beginQuitShutdown(limit: TimeInterval = 10) -> Task<Bool, Never>? {
    allowPublicRequests(false)
    funnelGeneration += 1
    let ending = sessions.close()
    let port = self.port
    let routes = self.routes
    guard !ending.isEmpty || routes.isBusy || routes.mayHaveAnyRoute
            || !retiringServers.isEmpty else { return nil }
    let finished = MCPOnceFlag()
    let work = Task { @MainActor [weak self] in
      for session in ending { await session.stop() }
      await self?.confirmNoRoute(to: port)
      while let self, !self.retiringServers.isEmpty, !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
      finished.set()
    }
    return Task.detached(priority: .userInitiated) {
      let deadline = Date().addingTimeInterval(limit)
      while !finished.isSet, !Date().isOnOrAfter(deadline) {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
      if !finished.isSet {
        // At the limit: kill what is left at once and give it a moment.
        work.cancel()
        let killDeadline = Date().addingTimeInterval(1.5)
        while !finished.isSet, !Date().isOnOrAfter(killDeadline) {
          try? await Task.sleep(nanoseconds: 50_000_000)
        }
      }
      // Only a shutdown that finished (route discovery included) and left no route may quit.
      return finished.isSet && !routes.mayHaveAnyRoute
    }
  }

  /// The listener has already gone (it failed): end Funnel at once and let no start under way
  /// launch it.
  private func endPublicAccessWithoutListener() {
    allowPublicRequests(false)
    sessions.close().forEach { $0.stopNow() }
    turnOffPublicAccessIfOn()
  }

  private func apply(funnelState state: MCPFunnelState, port: Int) {
    guard port == self.port else { return }
    if let session = sessions.current, session.isRunning {
      publicAccess = .on(hostname: session.hostname)
      return
    }
    switch state {
    case .unavailable: break
    case .external: externalRoute = true
    case .off, .conflict, .on: externalRoute = false
    }
    switch state {
    case let .unavailable(reason):
      allowPublicRequests(false)
      publicAccess = .unavailable(reason)
    case .off:
      allowPublicRequests(false)
      publicAccess = .off
    case let .conflict(hostname):
      allowPublicRequests(false)
      publicAccess = .conflict(hostname: hostname)
    case let .external(hostname):
      allowPublicRequests(false)
      publicAccess = .failed(MCPFunnelError.external(hostname: hostname).message)
    case .on:
      // A persistent route outlives the listener, so it is never trusted.
      turnOffPublicAccess()
    }
  }

  private func allowPublicRequests(_ allowed: Bool) {
    publicAccessAllowed = allowed
    gate?.publicAccessAllowed = allowed
  }

  // MARK: - Server

  private var hostPolicy: MCPHostPolicy {
    MCPHostPolicy(port: port, tailscaleHostname: tailscaleHostname)
  }

  private func startServer() {
    guard retiringServers.isEmpty else {
      // The old listener may still hold this port; start once it is gone.
      startWhenRetired = true
      status = .starting
      return
    }
    startWhenRetired = false
    loadToken()
    // Look again once it runs: an external route may have gone while the server was off.
    if externalRoute { publicAccess = .unknown }
    let gate = MCPRequestGate(policy: hostPolicy, authenticator: authenticator,
                              limiter: limiter, publicLimiter: publicLimiter,
                              rateLimiter: rateLimiter, publicRateLimiter: publicRateLimiter)
    gate.publicAccessAllowed = publicAccessAllowed
    gate.servesRequests = !externalRoute
    let reader = MCPMeetingReader(rootDirectory: meetingsDirectory())
    let handler = MCPProtocolHandler(tools: MCPMeetingTools(reader: reader))
    generation += 1
    let generation = self.generation
    let server = MCPHTTPServer(port: port, limits: limits, gate: gate, handler: handler,
                               accessLog: log) {
      [weak self] state in
      Task { @MainActor [weak self] in
        guard let self, self.generation == generation else { return }
        self.apply(state)
      }
    }
    self.gate = gate
    self.server = server
    status = .starting
    server.start()
  }

  /// Stops the listener. Funnel must not outlive it: launching is closed at once, and when a
  /// Funnel is running the listener stays bound (refusing public requests) until that Funnel
  /// has ended, so the port is never published while it is free.
  private func stopServer() {
    generation += 1
    startWhenRetired = false
    allowPublicRequests(false)
    // Includes Funnels a Turn Off is still ending.
    let ending = sessions.close()
    let old = server
    let oldGate = gate
    server = nil
    gate = nil
    status = .stopped
    guard let old else {
      ending.forEach { $0.stopNow() }
      return
    }
    let oldPort = old.port
    guard !ending.isEmpty || routes.isBusy || routes.mayHaveRoute(to: oldPort) else {
      old.stop()
      return
    }
    // Also hold the port through queued Tailscale work and the removal of any persistent
    // route to it: such a route never enters `sessions`. Held only, it serves nothing.
    oldGate?.servesRequests = false
    retiringServers.append(old)
    Task { @MainActor [weak self] in
      for session in ending { await session.stop() }
      await self?.confirmNoRoute(to: oldPort)
      old.stop()
      guard let self else { return }
      self.retiringServers.removeAll { $0 === old }
      if self.retiringServers.isEmpty, self.startWhenRetired, self.isEnabled {
        self.startServer()
      }
    }
  }

  /// Waits until every retiring listener is released, for tests.
  func waitForRetiredListeners() async {
    while !retiringServers.isEmpty {
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  private func apply(_ state: MCPHTTPServer.State) {
    switch state {
    case .stopped:
      status = .stopped
    case .starting:
      status = .starting
    case let .running(port):
      status = .running(port: Int(port))
      // At launch, and after a restart, show (or take down) a Funnel left from before.
      if publicAccess == .unknown { refreshPublicAccess() }
    case let .failed(.portInUse(port)):
      status = .portInUse(port: Int(port))
      server = nil
      gate = nil
      // Another program has the port: Funnel must not publish it.
      endPublicAccessWithoutListener()
    case let .failed(.invalidPort(port)):
      status = .failed("Port \(port) is not valid.")
      server = nil
      gate = nil
      endPublicAccessWithoutListener()
    case let .failed(.other(message)):
      status = .failed(message)
      server = nil
      gate = nil
      endPublicAccessWithoutListener()
    }
  }
}

/// The app's running Funnel, shared by queued Tailscale operations off the main thread. A
/// session taken out to be stopped stays tracked until its process has exited, so the
/// listener is never released while a Funnel that forwards to it is still ending.
final class MCPFunnelSessionSlot: @unchecked Sendable {
  private let lock = NSLock()
  private var session: MCPFunnelSession?
  private var stopping: [MCPFunnelSession] = []
  private var ticket = 0
  private var isOpen = false

  enum Launch {
    /// The slot was closed (the listener went away) or reopened since the ticket was issued.
    case closed
    case failed
    case launched(MCPFunnelSession)
  }

  var current: MCPFunnelSession? { lock.withLock { session } }

  /// Allows one more launch, for a Turn On. Earlier tickets stop working.
  func open() -> Int {
    lock.withLock {
      ticket += 1
      isOpen = true
      return ticket
    }
  }

  /// Refuses every launch until the next `open()`. Returns every session still running: the
  /// current one and any still being stopped.
  func close() -> [MCPFunnelSession] {
    lock.withLock {
      ticket += 1
      isOpen = false
      if let session { retire(session) }
      session = nil
      stopping.removeAll { !$0.isRunning }
      return stopping
    }
  }

  /// Launches and holds a session, but only while `ticket` is open. The check and the launch
  /// happen under one lock, so a `close()` can never slip between them.
  func launch(ticket: Int, _ make: () -> MCPFunnelSession?) -> Launch {
    let (result, old): (Launch, MCPFunnelSession?) = lock.withLock {
      guard isOpen, ticket == self.ticket else { return (.closed, nil) }
      guard let started = make() else { return (.failed, nil) }
      let old = session
      if let old { retire(old) }
      session = started
      return (.launched(started), old)
    }
    old?.stopNow()
    return result
  }

  /// Takes the current session to stop it. It stays tracked until its process exits.
  func take() -> MCPFunnelSession? {
    lock.withLock {
      defer { session = nil }
      if let session { retire(session) }
      return session
    }
  }

  /// Takes this session to stop it, only if it is still the current one.
  func take(ifCurrent candidate: MCPFunnelSession) -> Bool {
    lock.withLock {
      guard session === candidate else { return false }
      retire(candidate)
      session = nil
      return true
    }
  }

  /// Whether the current session or one being stopped is still running.
  var hasRunning: Bool {
    lock.withLock {
      (session?.isRunning ?? false) || stopping.contains { $0.isRunning }
    }
  }

  /// Called with the lock held.
  private func retire(_ ended: MCPFunnelSession) {
    stopping.removeAll { !$0.isRunning || $0 === ended }
    stopping.append(ended)
  }
}

/// Ports that may still have a persistent Funnel route (one the app didn't start, such as a
/// `--bg` route set up by hand), and whether Tailscale work is queued. Updated from that work
/// off the main thread, so the listener is never released while such a route may remain.
final class MCPFunnelRouteTracker: @unchecked Sendable {
  private let lock = NSLock()
  private var suspected: Set<Int> = []
  private var operations = 0

  var isBusy: Bool { lock.withLock { operations > 0 } }

  func mayHaveRoute(to port: Int) -> Bool { lock.withLock { suspected.contains(port) } }
  var mayHaveAnyRoute: Bool { lock.withLock { !suspected.isEmpty } }

  func beginOperation() { lock.withLock { operations += 1 } }
  func endOperation() { lock.withLock { operations = max(0, operations - 1) } }

  func clear(_ port: Int) { lock.withLock { _ = suspected.remove(port) } }

  /// Records what a status check found. Only an explicit answer clears a route: when
  /// Tailscale can't be read (not running, or the command timed out), what was known stays.
  func note(_ state: MCPFunnelState, port: Int) {
    switch state {
    case .on, .external: lock.withLock { _ = suspected.insert(port) }
    case .off, .conflict: clear(port)
    case .unavailable: break
    }
  }

  /// Records a removal. A route counts as gone only when Tailscale confirmed it.
  func note(removal result: Result<Void, MCPFunnelError>, port: Int) {
    switch result {
    case .success: clear(port)
    case .failure(.unavailable): break
    case .failure: lock.withLock { _ = suspected.insert(port) }
    }
  }
}

/// A flag set once, readable from any thread.
final class MCPOnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var isSet: Bool { lock.withLock { value } }
  func set() { lock.withLock { value = true } }
}
