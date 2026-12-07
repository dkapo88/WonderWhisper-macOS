import Foundation

/// What the app tells the bar. "Speaking" is not a state: the bar derives it from the level.
public enum RecordingBarState: Equatable, Sendable {
  case hidden
  case listening
  /// Not in the app today; designed so a future pause/mute has a home.
  case paused
  case processing
  case done
  case error(String)
  case cancelled

  var name: String {
    switch self {
    case .hidden: "hidden"
    case .listening: "listening"
    case .paused: "paused"
    case .processing: "processing"
    case .done: "done"
    case .error: "error"
    case .cancelled: "cancelled"
    }
  }
}

public enum BarControl: Sendable { case cancel, stop }

/// How often the host should call `step`. Lets the live view idle the display link.
public enum FrameDemand: Sendable { case none, low, full }

/// Owns every animated value. Pure model: no AppKit, deterministic for a given input stream,
/// so the live view and the offscreen renderer draw exactly the same frames.
public final class RecordingBarModel {
  public enum Metrics {
    public static let height = 28.0
    public static let pad = 5.0
    public static let button = 18.0
    public static let slot = 23.0
    public static let restString = 72.0
    /// 5 + 23 + 72 + 23 + 5 = 128, today's width.
    public static var restWidth: Double { pad * 2 + slot * 2 + restString }
    public static let dot = 10.0
    public static let timerSlot = 27.0
    public static let timerAfter = 10.0
    public static let hintAfter = 2.5
    public static let hintFor = 4.0
    public static let maxMessageWidth = 150.0
    public static let samples = 56
  }

  public private(set) var state: RecordingBarState = .hidden
  public var reduceMotion: Bool
  /// Shown in the "no sound" hint. Optional; the app has `audioInputSelection` for it.
  public var inputDeviceName: String?
  /// Called when the bar moves itself on (done/error/cancel end in `.hidden`).
  public var onStateChange: ((RecordingBarState) -> Void)?

  public private(set) var time: Double = 0
  private var stateSince: Double = 0
  private var listeningStarted: Double?
  private var hintShownAt: Double?
  private var hintDone = false
  private var timerShown = false
  private var message: String = ""
  private var messageKind: BarFrame.MessageKind = .none
  private var messageWidth: Double = 0

  var voice = VoiceAnalyzer()
  var string = StringField()

  // Geometry (points).
  private var height = Spring(Metrics.dot)
  private var yOffset = Spring(-10)
  private var presence = Spring(0)
  private var shake = Spring(0)
  private var cancelSlot = Spring(0)
  private var stopSlot = Spring(0)
  private var timerSlot = Spring(0)
  private var textSlot = Spring(0)
  private var stringRegion = Spring(0)
  // Content.
  private var stringDraw = Spring(0)
  private var cancelAlpha = Spring(0)
  private var stopAlpha = Spring(0)
  private var timerAlpha = Spring(0)
  private var textAlpha = Spring(0)
  private var check = Spring(0)
  private var sag = Spring(0)
  private var snapCut = Spring(0)
  private var processing = Spring(0)
  private var paused = Spring(0)
  private var tintDone = Spring(0)
  private var tintError = Spring(0)
  private var tintProcessing = Spring(0)
  private var hoverCancel = Spring(0, response: 0.25, damping: 1)
  private var hoverStop = Spring(0, response: 0.25, damping: 1)
  private var pressCancel = Spring(0, response: 0.2, damping: 0.7)
  private var pressStop = Spring(0, response: 0.2, damping: 0.7)
  private var glow = Follower(attack: 0.05, release: 0.35)

  private var ghosts: [[Double]] = []
  private var lastGhostAt: Double = 0
  private var current = [Double](repeating: 0, count: Metrics.samples)

  public init(reduceMotion: Bool = false) {
    self.reduceMotion = reduceMotion
  }

  // MARK: Inputs

  public func ingestLevel(_ level: Float) {
    guard state == .listening else { return }
    voice.ingest(Double(level))
  }

  public func setHover(_ control: BarControl?) {
    hoverCancel.set(control == .cancel ? 1 : 0)
    hoverStop.set(control == .stop ? 1 : 0)
  }

  public func press(_ control: BarControl) {
    if control == .cancel { pressCancel.snap(1); pressCancel.set(0) } else {
      pressStop.snap(1); pressStop.set(0)
    }
  }

  public func setState(_ next: RecordingBarState) {
    guard next != state else { return }
    let previous = state
    state = next
    stateSince = time
    choreograph(from: previous, to: next)
    onStateChange?(next)
  }

  // MARK: Choreography

  private typealias Key = ReferenceWritableKeyPath<RecordingBarModel, Spring>

  /// Retarget one spring. Under Reduce Motion geometry jumps and everything else fades.
  private func go(
    _ key: Key, _ target: Double, _ response: Double = 0.4, _ damping: Double = 0.85,
    delay: Double = 0, geometry: Bool = false
  ) {
    if reduceMotion {
      if geometry {
        self[keyPath: key].snap(target)
      } else {
        self[keyPath: key].set(target, response: 0.28, damping: 1, delay: min(delay, 0.08))
      }
    } else {
      self[keyPath: key].set(target, response: response, damping: damping, delay: delay)
    }
  }

  private func choreograph(from previous: RecordingBarState, to next: RecordingBarState) {
    switch next {
    case .hidden:
      dismiss()
    case .listening, .paused:
      if previous == .hidden || presence.target < 0.5 { appear() }
      listeningStarted = listeningStarted ?? time
      if previous != .paused && previous != .listening {
        listeningStarted = time
        hintDone = false
        hintShownAt = nil
        timerShown = false
        voice.reset()
        string.reset()
      }
      setMessage(nil)
      go(\.cancelSlot, Metrics.slot, 0.5, 0.78, delay: delayIfAppearing(0.07), geometry: true)
      go(\.stopSlot, Metrics.slot, 0.5, 0.78, delay: delayIfAppearing(0.07), geometry: true)
      go(\.stringDraw, 1, 0.55, 0.8, delay: delayIfAppearing(0.12))
      go(\.cancelAlpha, 1, 0.3, 1, delay: delayIfAppearing(0.18))
      go(\.stopAlpha, 1, 0.3, 1, delay: delayIfAppearing(0.2))
      for key: Key in [\.check, \.sag, \.snapCut, \.processing, \.tintDone, \.tintError,
                       \.tintProcessing] {
        go(key, 0, 0.4, 1)
      }
      go(\.paused, next == .paused ? 1 : 0, 0.45, 1)
      updateTimerSlot(delay: delayIfAppearing(0.05))
    case .processing:
      ensureVisible()
      setMessage(nil)
      go(\.stopSlot, 0, 0.42, 0.86, geometry: true)
      go(\.stopAlpha, 0, 0.16, 1)
      go(\.cancelSlot, Metrics.slot, 0.42, 0.86, geometry: true)
      go(\.cancelAlpha, 0.75, 0.3, 1)
      go(\.timerSlot, 0, 0.42, 0.9, geometry: true)
      go(\.timerAlpha, 0, 0.15, 1)
      go(\.stringRegion, 50, 0.48, 0.8, geometry: true)
      go(\.stringDraw, 1, 0.4, 1)
      go(\.processing, 1, 0.5, 0.9, delay: 0.05)
      go(\.tintProcessing, 1, 0.6, 1)
      go(\.paused, 0, 0.3, 1)
      for key: Key in [\.check, \.sag, \.snapCut, \.tintDone, \.tintError] { go(key, 0, 0.3, 1) }
    case .done:
      ensureVisible()
      setMessage(nil)
      collapseControls()
      go(\.stringRegion, 34, 0.42, 0.72, geometry: true)
      go(\.processing, 0, 0.3, 1)
      go(\.tintProcessing, 0, 0.4, 1)
      go(\.check, 1, 0.46, 0.62, delay: 0.04)
      go(\.tintDone, 1, 0.35, 1)
      go(\.sag, 0, 0.3, 1)
      go(\.snapCut, 0, 0.3, 1)
      go(\.tintError, 0, 0.3, 1)
    case .error(let text):
      ensureVisible()
      collapseControls()
      setMessage(text, kind: .error)
      go(\.stringRegion, 26, 0.42, 0.8, geometry: true)
      go(\.processing, 0, 0.25, 1)
      go(\.tintProcessing, 0, 0.3, 1)
      go(\.check, 0, 0.3, 1)
      go(\.sag, 1, 0.55, 0.5)
      go(\.tintError, 1, 0.25, 1)
      if !reduceMotion { shake.kick(-230) }
      shake.set(0, response: 0.2, damping: 0.2)
    case .cancelled:
      setMessage(nil)
      go(\.snapCut, 1, 0.32, 0.8)
      // The capsule contracts while the halves recoil, so it is never left empty.
      for key: Key in [\.cancelSlot, \.stopSlot, \.timerSlot, \.textSlot] {
        go(key, 0, 0.34, 1, delay: 0.06, geometry: true)
      }
      go(\.stringRegion, 30, 0.34, 1, delay: 0.06, geometry: true)
      go(\.cancelAlpha, 0, 0.14, 1)
      go(\.stopAlpha, 0, 0.14, 1)
      go(\.timerAlpha, 0, 0.12, 1)
      go(\.processing, 0, 0.2, 1)
    }
  }

  private var isAppearing: Bool { presence.target > 0.5 && presence.value < 0.5 }
  private func delayIfAppearing(_ d: Double) -> Double { isAppearing ? d : 0 }

  private func appear() {
    // Seed the start pose only when nothing is visible; re-appearing mid-dismiss must
    // continue from wherever the bar is.
    if !reduceMotion && presence.value < 0.02 {
      height.snap(Metrics.dot)
      yOffset.snap(-10)
    }
    go(\.presence, 1, 0.22, 1)
    go(\.yOffset, 0, 0.5, 0.68, geometry: true)
    go(\.height, Metrics.height, 0.44, 0.7, delay: 0.03, geometry: true)
  }

  private func ensureVisible() {
    if presence.target < 0.5 { appear() }
  }

  private func dismiss() {
    setMessage(nil)
    for key: Key in [\.cancelAlpha, \.stopAlpha, \.timerAlpha, \.textAlpha] { go(key, 0, 0.14, 1) }
    if reduceMotion {
      // Calm alternative: keep the shape, just fade it away.
      go(\.presence, 0, 0.25, 1)
    } else {
      go(\.stringDraw, 0, 0.3, 1, delay: 0.02)
      for key: Key in [\.cancelSlot, \.stopSlot, \.timerSlot, \.textSlot, \.stringRegion] {
        go(key, 0, 0.36, 1, delay: 0.04)
      }
      height.set(Metrics.dot, response: 0.34, damping: 1, delay: 0.1)
      yOffset.set(-8, response: 0.36, damping: 1, delay: 0.16)
      presence.set(0, response: 0.2, damping: 1, delay: 0.2)
    }
    listeningStarted = nil
  }

  private func collapseControls() {
    for key: Key in [\.cancelSlot, \.stopSlot, \.timerSlot] { go(key, 0, 0.4, 0.86, geometry: true) }
    for key: Key in [\.cancelAlpha, \.stopAlpha, \.timerAlpha] { go(key, 0, 0.14, 1) }
  }

  private func setMessage(_ text: String?, kind: BarFrame.MessageKind = .hint) {
    guard let text, !text.isEmpty else {
      if messageKind != .none {
        go(\.textAlpha, 0, 0.14, 1)
        go(\.textSlot, 0, 0.42, 0.86, delay: 0.04, geometry: true)
        messageKind = .none
      }
      return
    }
    message = text
    messageKind = kind
    messageWidth = min(Metrics.maxMessageWidth, BarStyle.measure(text))
    go(\.textSlot, messageWidth + 8, 0.46, 0.8, geometry: true)
    go(\.textAlpha, 1, 0.3, 1, delay: 0.12)
  }

  private func updateTimerSlot(delay: Double = 0) {
    let show = timerShown && messageKind == .none && state == .listening
    go(\.timerSlot, show ? Metrics.timerSlot : 0, 0.5, 0.82, geometry: true)
    go(\.timerAlpha, show ? 1 : 0, 0.3, 1, delay: show ? 0.12 : 0)
    let base = Metrics.restString - (show ? Metrics.timerSlot : 0)
    let hinting = messageKind == .hint
    go(\.stringRegion, hinting ? 24 : base, 0.5, 0.76, delay: delay, geometry: true)
  }

  // MARK: Time

  public func step(_ dt: Double) {
    let dt = min(max(dt, 0), 0.1)
    time += dt
    let onset = voice.step(dt)
    let live = state == .listening && !reduceMotion
    if live && onset > 0 { string.pluck(strength: onset, loudness: voice.loud) }
    string.step(dt, drive: live ? voice.env : 0, speaking: live && voice.isSpeaking)
    glow.step(toward: state == .listening ? voice.env : 0, dt: dt)

    let all: [Key] = [\.height, \.yOffset, \.presence, \.shake, \.cancelSlot, \.stopSlot,
                      \.timerSlot, \.textSlot, \.stringRegion, \.stringDraw, \.cancelAlpha,
                      \.stopAlpha, \.timerAlpha, \.textAlpha, \.check, \.sag, \.snapCut,
                      \.processing, \.paused, \.tintDone, \.tintError, \.tintProcessing,
                      \.hoverCancel, \.hoverStop, \.pressCancel, \.pressStop]
    for key in all { self[keyPath: key].step(dt) }

    runTimeline()
    sampleString()
  }

  private func runTimeline() {
    let inState = time - stateSince
    switch state {
    case .listening:
      guard let started = listeningStarted else { break }
      let listened = time - started
      if !hintDone, !voice.heardVoice, listened > Metrics.hintAfter, hintShownAt == nil {
        hintShownAt = time
        let device = inputDeviceName.map { "No sound from \(BarStyle.shortDevice($0))" }
        setMessage(device ?? "No sound yet", kind: .hint)
        updateTimerSlot()
      }
      if let shown = hintShownAt, !hintDone,
         voice.isSpeaking || time - shown > Metrics.hintFor {
        hintDone = true
        setMessage(nil)
        updateTimerSlot()
      }
      if !timerShown, listened >= Metrics.timerAfter {
        timerShown = true
        updateTimerSlot()
      }
    case .done where inState > 1.05:
      setState(.hidden)
    case .error where inState > 2.6:
      setState(.hidden)
    case .cancelled where inState > (reduceMotion ? 0.15 : 0.2):
      setState(.hidden)
    default:
      break
    }
  }

  private func sampleString() {
    let n = Metrics.samples
    if string.isAtRest {
      if current.contains(where: { $0 != 0 }) {
        current = [Double](repeating: 0, count: n)
      }
    } else {
      for i in 0..<n { current[i] = string.displacement(at: Double(i) / Double(n - 1)) }
    }
    // Persistence of vision: keep a few recent poses ~16 ms apart, like a real
    // vibrating string blurs into its envelope.
    if time - lastGhostAt >= 0.016 {
      lastGhostAt = time
      ghosts.insert(current, at: 0)
      if ghosts.count > 3 { ghosts.removeLast() }
    }
  }

  // MARK: Output

  public var frameDemand: FrameDemand {
    if state == .hidden && presence.isSettled && presence.value < 0.001 { return .none }
    if !string.isAtRest || voice.env > 0.002 { return .full }
    if state == .processing && !reduceMotion { return .full }
    let springs: [Spring] = [height, yOffset, presence, shake, cancelSlot, stopSlot, timerSlot,
                             textSlot, stringRegion, stringDraw, cancelAlpha, stopAlpha,
                             timerAlpha, textAlpha, check, sag, snapCut, processing, paused,
                             tintDone, tintError, tintProcessing, hoverCancel, hoverStop,
                             pressCancel, pressStop]
    if springs.contains(where: { !$0.isSettled }) { return .full }
    if ghosts.contains(where: { $0.contains { $0 != 0 } }) { return .full }
    // Listening silence only breathes slowly; a dozen frames a second is plenty.
    return .low
  }

  public var isFullyHidden: Bool { frameDemand == .none }

  public func frame() -> BarFrame {
    let elapsed = listeningStarted.map { time - $0 } ?? 0
    let breathing = state == .listening && !voice.isSpeaking
    return BarFrame(
      time: time,
      state: state,
      height: height.value,
      yOffset: yOffset.value,
      presence: presence.value,
      shakeX: shake.value,
      cancelSlot: cancelSlot.value,
      stopSlot: stopSlot.value,
      timerSlot: timerSlot.value,
      textSlot: textSlot.value,
      stringRegion: stringRegion.value,
      stringDraw: stringDraw.value,
      cancelAlpha: cancelAlpha.value,
      stopAlpha: stopAlpha.value,
      timerAlpha: timerAlpha.value,
      textAlpha: textAlpha.value,
      check: check.value,
      sag: sag.value,
      snapCut: snapCut.value,
      processing: processing.value,
      paused: paused.value,
      tintDone: tintDone.value,
      tintError: tintError.value,
      tintProcessing: tintProcessing.value,
      hoverCancel: hoverCancel.value,
      hoverStop: hoverStop.value,
      pressCancel: pressCancel.value,
      pressStop: pressStop.value,
      energy: glow.value,
      loudness: voice.loud,
      breath: breathing ? min(1, voice.silentFor / 1.2) : 0,
      displacement: current,
      ghosts: ghosts,
      timerText: clock(elapsed),
      message: message,
      messageKind: messageKind,
      messageWidth: messageWidth,
      reduceMotion: reduceMotion
    )
  }

  private var clockCache: (Int, String) = (-1, "")
  /// "m:ss", formatted once per second rather than per frame.
  func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    if clockCache.0 != s {
      let secs = s % 60
      clockCache = (s, "\(s / 60):\(secs < 10 ? "0" : "")\(secs)")
    }
    return clockCache.1
  }
}

/// One immutable snapshot of everything the renderer needs.
public struct BarFrame {
  public enum MessageKind: Sendable { case none, hint, error }

  public var time: Double
  public var state: RecordingBarState
  public var height, yOffset, presence, shakeX: Double
  public var cancelSlot, stopSlot, timerSlot, textSlot, stringRegion, stringDraw: Double
  public var cancelAlpha, stopAlpha, timerAlpha, textAlpha: Double
  public var check, sag, snapCut, processing, paused: Double
  public var tintDone, tintError, tintProcessing: Double
  public var hoverCancel, hoverStop, pressCancel, pressStop: Double
  public var energy, loudness, breath: Double
  public var displacement: [Double]
  public var ghosts: [[Double]]
  public var timerText: String
  public var message: String
  public var messageKind: MessageKind
  public var messageWidth: Double
  public var reduceMotion: Bool

  public var width: Double {
    RecordingBarModel.Metrics.pad * 2 + cancelSlot + stopSlot + timerSlot + textSlot + stringRegion
  }
}
