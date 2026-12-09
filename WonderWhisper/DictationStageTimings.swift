import Foundation
import Darwin

/// Uptime clock (seconds since boot) shared by hotkey events and the dictation pipeline. It is
/// the base of `ProcessInfo.systemUptime`, Carbon `GetEventTime` and `NSEvent.timestamp`.
enum DictationClock {
  static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

  /// Converts a `CGEvent.timestamp` to uptime seconds. The field is documented as nanoseconds,
  /// but some hardware fills it with Mach ticks, so whichever reading lands just before `now`
  /// wins. An implausible value (synthetic events often carry 0) falls back to `now`.
  static func uptime(
    fromEventTimestamp raw: UInt64,
    now: TimeInterval = now(),
    ticksToNanoseconds: Double = machTicksToNanoseconds
  ) -> TimeInterval {
    guard raw > 0 else { return now }
    let plausible = (now - 30)...(now + 0.05)
    let asNanoseconds = Double(raw) / 1_000_000_000
    if plausible.contains(asNanoseconds) { return asNanoseconds }
    let asTicks = Double(raw) * ticksToNanoseconds / 1_000_000_000
    if plausible.contains(asTicks) { return asTicks }
    return now
  }

  static let machTicksToNanoseconds: Double = {
    var info = mach_timebase_info_data_t()
    guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else { return 1 }
    return Double(info.numer) / Double(info.denom)
  }()
}

/// Times the app knows about a dictation's start or stop request before it reaches the
/// controller: when the key physically moved and when the hotkey callback ran.
struct DictationTriggerTimes: Sendable, Equatable {
  var keyEvent: TimeInterval?
  var callback: TimeInterval

  init(keyEvent: TimeInterval? = nil, callback: TimeInterval = DictationClock.now()) {
    self.keyEvent = keyEvent
    self.callback = callback
  }
}

/// What the screen-context wait after transcription found.
enum DictationScreenContextState: String, Sendable {
  /// Cleanup or screen context is off for this dictation, so nothing was waited for.
  case disabled
  /// Terms were captured before transcription finished.
  case ready
  /// The capture had already finished without terms.
  case noTerms
  /// Terms arrived during the wait.
  case readyAfterWait
  /// The capture finished during the wait without terms.
  case noTermsAfterWait
  /// The wait ran out and the capture was abandoned.
  case timeout
}

/// How a dictation's text was handed to the target app.
enum DictationPasteMethod: String, Sendable {
  /// Nothing was inserted (the output was empty).
  case none
  /// Typed into WonderWhisper's own focused text view.
  case firstResponder
  /// Set as the focused element's Accessibility value.
  case axValue
  /// The frontmost app's Paste menu item, pressed through Accessibility.
  case axMenu
  /// Command-V sent through System Events.
  case appleScript
  /// A synthesized Command-V key event.
  case cgEvent
  /// The Command-V fallback was skipped because Accessibility is not trusted.
  case notTrusted
  /// A QA build refused to paste outside its designated target app.
  case qaGuard

  /// Whether a paste was sent to the target app. Only then does the dictation have a
  /// paste-issued time.
  var issuedPaste: Bool {
    switch self {
    case .none, .notTrusted, .qaGuard: return false
    case .firstResponder, .axValue, .axMenu, .appleScript, .cgEvent: return true
    }
  }

  /// The `[Timing]` outcome of a dictation that reached the insertion step.
  var outcome: String {
    switch self {
    case .none: return "pasteSkipped"
    case .notTrusted: return "pasteUntrusted"
    case .qaGuard: return "pasteBlocked"
    case .firstResponder, .axValue, .axMenu, .appleScript, .cgEvent: return "pasteIssued"
    }
  }
}

/// How a dictation's cleanup request ended. Anything but `ok` pasted the raw transcript.
enum DictationCleanupOutcome: String, Sendable {
  case ok
  /// No content token before the first-token deadline.
  case noFirstToken
  /// The answer started, then nothing arrived for the idle timeout.
  case stalled
  /// The stream closed before the answer finished.
  case endedEarly
  /// The model stopped before the answer was complete (`finish_reason` such as `length`).
  case truncated
  case error

  init(_ result: Result<String, Error>) {
    switch result {
    case .success:
      self = .ok
    case .failure(ChatStreamError.noFirstToken):
      self = .noFirstToken
    case .failure(ChatStreamError.stalled):
      self = .stalled
    case .failure(ChatStreamError.truncated):
      self = .truncated
    case .failure(OpenRouterStreamParser.StreamError.endedEarly):
      self = .endedEarly
    case .failure:
      self = .error
    }
  }
}

/// Per-dictation stage timeline, logged as one `[Timing]` line when the dictation ends.
/// The line carries durations, the engine id and the audio length only, never transcript text.
/// "Paste issued" is when the paste was sent to the target app, not a verified insertion.
/// Every time comes from one monotonic clock (`DictationClock`).
struct DictationStageTimings: Sendable, Equatable {
  var session: Int
  var engine: String
  // Uptime instants.
  var physicalKeyDown: TimeInterval?
  var hotkeyCallback: TimeInterval?
  var recorderStarted: TimeInterval?
  /// The stop key event: a release, or the second press of a toggle.
  var keyUp: TimeInterval?
  /// When the controller began handling the stop. After `keyUp` by the toggle chord guard
  /// and the hops from the hotkey callback.
  var stopEntered: TimeInterval?
  var captureStopped: TimeInterval?
  /// Set only when a paste was sent (`DictationPasteMethod.issuedPaste`).
  var pasteIssued: TimeInterval?
  // Stage durations, seconds, in pipeline order.
  var releaseTail: TimeInterval?
  /// Stopping the audio stream and the file recorder.
  var captureStop: TimeInterval?
  /// The caller's capture-stopped callback (a main-actor hop), from the capture stopping to
  /// the callback returning. It runs alongside the stages after it, so it is reported on its
  /// own and is not one of `stopToPasteStages`.
  var onCaptureStopped: TimeInterval?
  var audioPrep: TimeInterval?
  var asr: TimeInterval?
  var vocabulary: TimeInterval?
  /// Waiting for the selected text and active text field read that started with the recording
  /// (nothing, unless it is still running), plus building the prompt (frontmost app,
  /// clipboard, vocabulary).
  var contextGather: TimeInterval?
  var screenContextWait: TimeInterval?
  var llm: TimeInterval?
  /// Streamed cleanup only: from sending the request to the first content token of the answer
  /// that was kept. It is part of `llm`, not a stage of its own.
  var llmFirstToken: TimeInterval?
  var paste: TimeInterval?
  // Context for bucketing measurements.
  var audioSeconds: Double?
  var modelWarmAtStart: Bool?
  var modelWarmAtASR: Bool?
  var screenContextState: DictationScreenContextState?
  /// The method that produced the screen terms (`ScreenContextPreprocessingMethod`).
  var screenContextTier: String?
  var pasteMethod: DictationPasteMethod?
  /// Whether the streamed cleanup sent its second (hedge) request. Nil when cleanup did not
  /// run or was not streamed.
  var llmHedged: Bool?
  var llmOutcome: DictationCleanupOutcome?
  /// Shadow mode (`DictationSpeculativeShadow`): whether the streaming engine's preview was
  /// byte-identical to the final transcript when the stop reached the controller, 150 ms
  /// later, and when the capture stopped. Nil where no snapshot was taken.
  var specHitKeyUp: Bool?
  var specHit150ms: Bool?
  var specHitCaptureStop: Bool?
  var outcome = "unknown"

  init(session: Int, engine: String) {
    self.session = session
    self.engine = engine
  }

  /// The stages between the stop key event and the paste, in order. They do not overlap, so
  /// their sum is the measured part of `keyUp` to `pasteIssued`.
  var stopToPasteStages: [TimeInterval?] {
    [
      Self.span(keyUp, stopEntered), releaseTail, captureStop, audioPrep, asr, vocabulary,
      contextGather, screenContextWait, llm, paste
    ]
  }

  /// Stop key event to paste issued, minus every recorded stage: time no stage accounts for.
  /// Near zero when the breakdown is complete; a large value means an unmeasured stall.
  var unaccounted: TimeInterval? {
    guard let total = Self.span(keyUp, pasteIssued) else { return nil }
    return total - stopToPasteStages.reduce(0) { $0 + ($1 ?? 0) }
  }

  /// `[Timing] session=3 engine=parakeet-local outcome=pasteIssued audioMs=3120 ...`
  func logLine() -> String {
    var fields: [(String, String)] = [
      ("session", "\(session)"),
      ("engine", engine),
      ("outcome", outcome),
      ("audioMs", Self.ms(audioSeconds)),
      ("warmAtStart", Self.flag(modelWarmAtStart)),
      ("warmAtAsr", Self.flag(modelWarmAtASR))
    ]
    fields += [
      ("keyDownToCallbackMs", Self.ms(Self.span(physicalKeyDown, hotkeyCallback))),
      ("callbackToRecorderMs", Self.ms(Self.span(hotkeyCallback, recorderStarted))),
      ("keyDownToRecorderMs", Self.ms(Self.span(physicalKeyDown ?? hotkeyCallback, recorderStarted))),
      ("keyUpToStopEnterMs", Self.ms(Self.span(keyUp, stopEntered))),
      ("releaseTailMs", Self.ms(releaseTail)),
      ("captureStopMs", Self.ms(captureStop)),
      ("keyUpToCaptureStoppedMs", Self.ms(Self.span(keyUp, captureStopped))),
      ("onCaptureStoppedMs", Self.ms(onCaptureStopped)),
      ("audioPrepMs", Self.ms(audioPrep)),
      ("asrMs", Self.ms(asr)),
      ("vocabMs", Self.ms(vocabulary))
    ]
    fields += [
      ("contextGatherMs", Self.ms(contextGather)),
      ("screenContextWaitMs", Self.ms(screenContextWait)),
      ("screenContextState", screenContextState?.rawValue ?? "-"),
      ("screenContextTier", screenContextTier ?? "-"),
      ("llmMs", Self.ms(llm)),
      ("llmTtftMs", Self.ms(llmFirstToken)),
      ("llmHedged", Self.flag(llmHedged)),
      ("llmOutcome", llmOutcome?.rawValue ?? "-"),
      ("pasteMs", Self.ms(paste)),
      ("pasteMethod", pasteMethod?.rawValue ?? "-"),
      ("keyUpToPasteIssuedMs", Self.ms(Self.span(keyUp, pasteIssued))),
      ("unaccountedMs", Self.ms(unaccounted))
    ]
    fields += [
      ("specHitKeyUp", Self.flag(specHitKeyUp)),
      ("specHit150ms", Self.flag(specHit150ms)),
      ("specHitCaptureStop", Self.flag(specHitCaptureStop))
    ]
    return "[Timing] " + fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
  }

  static func span(_ start: TimeInterval?, _ end: TimeInterval?) -> TimeInterval? {
    guard let start, let end else { return nil }
    return end - start
  }

  private static func ms(_ seconds: TimeInterval?) -> String {
    guard let seconds else { return "-" }
    return "\(Int((seconds * 1_000).rounded()))"
  }

  private static func flag(_ value: Bool?) -> String {
    guard let value else { return "-" }
    return value ? "1" : "0"
  }
}
