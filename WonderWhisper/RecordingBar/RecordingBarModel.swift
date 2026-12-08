import Foundation
import CoreGraphics

/// The bar's behaviour, with no drawing in it.
///
/// Feed it a state and audio levels, advance it by the frame time, and read back a
/// `RecordingBarFrame`. Every animated quantity is a spring whose target is a pure
/// function of the state, so any state can interrupt any other mid-flight.
final class RecordingBarModel {
  struct Options {
    /// Fades and a still line instead of springs, travel and handwriting.
    var reduceMotion = false
    /// Keep Cancel and Finish on show instead of revealing them on hover.
    var controlsAlwaysVisible = false
    /// Seconds of dead input before the "no audio" hint replaces the timer.
    var noInputHintDelay = 4.0
    var doneHold = 0.95
    var errorHold = 1.5
    var errorMessageHold = 2.8
    /// Width of an error message in points; the view supplies real text metrics.
    var measureMessage: (String) -> Double = { Double($0.count) * 6.1 }
    init() {}
  }

  enum Activity {
    /// Hidden and still: nothing to draw.
    case asleep
    /// Recording in silence: only the nib's slow breath is moving, which the view can
    /// hand to Core Animation and stop its display link.
    case idle
    case animating
  }

  var options = Options() {
    didSet {
      // Reduce Motion stops the handwriting; a pen left down would keep the bar animating.
      if options.reduceMotion != oldValue.reduceMotion { scribe.release() }
      configureSprings()
    }
  }
  private(set) var state: RecordingBarState = .hidden
  /// Seconds the model has been advanced; idle loops are phased off this clock.
  private(set) var time: Double = 0
  var hover: RecordingBarHover = .none
  var pressed: RecordingBarControl?

  static let breathPeriod = 3.4

  private var analyser = LevelAnalyser()
  private var scribe = Scribe()
  private var stateAge = 0.0
  private var recordingElapsed = 0.0
  private var errorText = ""
  private var lastWipeEdge = Double.infinity
  private var strokeVersion: [Double] = []
  private var strokeCache: [InkStroke] = []
  private var lastNibRestX = 0.0

  private var presence = Spring(0)
  private var width = Spring(RecordingBarMetrics.dotWidth)
  private var timer = Spring(0)
  private var controls = Spring(0)
  private var inkFlat = Spring(0)
  private var inkAlpha = Spring(0)
  private var inkDim = Spring(1)
  private var typeMix = Spring(0)
  private var wipe = Spring(0)
  private var nibAlpha = Spring(0)
  private var caret = Spring(0)
  private var idle = Spring(0)
  private var check = Spring(0)
  private var checkScale = Spring(1)
  private var errorGlyph = Spring(0)
  private var errorScale = Spring(1)
  private var messageAlpha = Spring(0)
  private var success = Spring(0)
  private var failure = Spring(0)
  private var neutral = Spring(0)
  private var hint = Spring(0)
  private var shimmer = Spring(0)
  private var shake = Spring(0)
  private var calmLength = Spring(5)
  private var guide = Spring(0)
  private var cancelHover = Spring(0)
  private var finishHover = Spring(0)
  private var cancelPress = Spring(0)
  private var finishPress = Spring(0)

  init(options: Options = Options()) {
    self.options = options
    configureSprings()
  }

  // MARK: - Inputs

  func setState(_ newState: RecordingBarState) {
    guard newState != state else { return }
    let old = state
    state = newState
    stateAge = 0

    switch newState {
    case .recording:
      if presence.value < 0.02 { resetVisuals() }
      // Every recording is a new session: its timer and no-audio hint start fresh.
      analyser.reset()
      recordingElapsed = 0
      if old != .processing {
        // Ink from the last recording must not jump: drop only what cannot be seen.
        if wipe.value > 0.002 {
          scribe.erase(rightOf: lastWipeEdge - lastNibRestX)
          wipe.snap(to: 0)
        } else if inkAlpha.value < 0.02 {
          scribe.reset()
        } else {
          scribe.release()
        }
      }
    case .processing:
      scribe.release()
      if !options.reduceMotion && scribe.inkExtent(within: 64) < 12 {
        scribe.writePlaceholderWords()
        inkAlpha.value = 0
      }
    case .done:
      scribe.release()
      if check.value < 0.05 { checkScale.value = 0.55 }
    case .error(let message):
      scribe.release()
      errorText = message ?? ""
      if errorGlyph.value < 0.05 { errorScale.value = 0.55 }
      if !options.reduceMotion { shake.velocity += 250 }
    case .cancelled, .hidden:
      scribe.release()
    }
    updateTargets()
  }

  /// The latest meter level, 0...1. Call at whatever cadence the app has.
  func pushLevel(_ level: Float) {
    guard state == .recording else { return }
    analyser.push(Double(level))
  }

  // MARK: - Outputs

  var phase: RecordingBarPhase {
    switch state {
    case .hidden: return .hidden
    case .recording: return analyser.isVoiced ? .speaking : .listening
    case .processing: return .processing
    case .done: return .done
    case .error: return .error
    case .cancelled: return .cancelled
    }
  }

  var elapsedSeconds: Int { Int(recordingElapsed) }

  /// True once the bar has faded out completely.
  var isFullyHidden: Bool { state == .hidden && presence.value < 0.01 && presence.isSettled() }

  var activity: Activity {
    if isFullyHidden { return .asleep }
    guard state == .recording else { return .animating }
    if analyser.isAudible || scribe.isMoving { return .animating }
    // Wait until every timed change in silence has happened before sleeping.
    if analyser.silence < 1.6 || stateAge < 0.6 { return .animating }
    if !analyser.everHeard && stateAge < options.noInputHintDelay + 0.2 { return .animating }
    if hover != .none || pressed != nil { return .animating }
    return allSpringsSettled ? .idle : .animating
  }

  /// Where the nib's breath is in its cycle, 0...1, at the model's current time.
  var breath: Double {
    0.5 - 0.5 * cos(2 * Double.pi * time / Self.breathPeriod)
  }

  /// Hit rectangles for the two controls, in pill coordinates.
  func controlRect(_ control: RecordingBarControl) -> CGRect {
    let size = RecordingBarMetrics.buttonSize
    let inset = RecordingBarMetrics.buttonInset
    let y = (RecordingBarMetrics.height - size) / 2
    switch control {
    case .cancel: return CGRect(x: inset, y: y, width: size, height: size)
    case .finish: return CGRect(x: currentWidth - inset - size, y: y, width: size, height: size)
    }
  }

  /// Where a click counts for a control: the button plus 2 pt, never past the middle, so the
  /// two never overlap.
  func hitRect(_ control: RecordingBarControl) -> CGRect {
    let rect = controlRect(control).insetBy(dx: -2, dy: -2)
    let mid = currentWidth / 2
    let minX = control == .cancel ? rect.minX : max(rect.minX, mid)
    let maxX = control == .cancel ? min(rect.maxX, mid) : rect.maxX
    return CGRect(x: minX, y: rect.minY, width: max(0, maxX - minX), height: rect.height)
  }

  /// Recording, and the entry has settled: no clicks land on controls still unfurling.
  var controlsAreReachable: Bool {
    state == .recording && presence.isSettled(tolerance: 0.01) && width.isSettled(tolerance: 0.5)
  }

  var currentWidth: Double { max(20, width.value) }

  // MARK: - Simulation

  func advance(by dt: Double) {
    guard dt > 0 else { return }
    let step = min(dt, 0.05)
    time += dt
    stateAge += dt

    let onset = analyser.step(step)
    if state == .recording {
      recordingElapsed += dt
      if options.reduceMotion {
        scribe.settle(step)
      } else {
        scribe.step(step, envelope: analyser.envelope, voiced: analyser.isVoiced, onset: onset)
        scribe.trim(keeping: 150)
      }
    } else {
      scribe.settle(step)
    }

    switch state {
    case .done where stateAge > options.doneHold:
      setState(.hidden)
    case .error where stateAge > (errorText.isEmpty ? options.errorHold : options.errorMessageHold):
      setState(.hidden)
    case .cancelled where stateAge > 0.32:
      setState(.hidden)
    default:
      break
    }

    updateTargets()
    stepSprings(step)
  }

  private func updateTargets() {
    let reduce = options.reduceMotion
    let recording = state == .recording
    let processing = state == .processing
    let live = recording || processing
    let isHidden = state == .hidden

    presence.target = isHidden ? 0 : 1

    switch state {
    case .hidden:
      if !reduce { width.target = RecordingBarMetrics.dotWidth }
    case .recording:
      // The dot lands first, then unfurls.
      let landing = !reduce && stateAge < 0.11 && width.value < RecordingBarMetrics.dotWidth + 6
      width.target = landing ? RecordingBarMetrics.dotWidth : RecordingBarMetrics.restWidth
    case .processing:
      width.target = RecordingBarMetrics.processingWidth
    case .done:
      width.target = RecordingBarMetrics.glyphWidth
    case .error:
      if errorText.isEmpty {
        width.target = RecordingBarMetrics.glyphWidth
      } else {
        let wanted = 14 + 12 + 6 + options.measureMessage(errorText) + 15
        width.target = min(RecordingBarMetrics.maxWidth, wanted)
      }
    case .cancelled:
      break
    }

    timer.target = recording && stateAge > 0.17 ? 1 : 0
    let reveal = hover != .none || options.controlsAlwaysVisible
    controls.target = recording && reveal && stateAge > 0.25 ? 1 : 0

    if recording {
      inkFlat.target = 0
      typeMix.target = 0
      caret.target = 0
      wipe.target = 0
    } else if processing {
      inkFlat.target = 1
      typeMix.target = 1
      caret.target = 1
      wipe.target = 0
    } else if state == .cancelled {
      wipe.target = 1
    }

    switch state {
    case .recording, .processing, .cancelled: inkAlpha.target = 1
    default: inkAlpha.target = 0
    }
    let recentlySpoke = analyser.isVoiced || analyser.silence < 1.4
    inkDim.target = recording && !recentlySpoke ? 0.6 : 1
    nibAlpha.target = live ? 1 : 0
    idle.target = recording && !analyser.isVoiced && !scribe.penDown ? 1 : 0
    shimmer.target = processing ? 1 : 0
    guide.target = recording && stateAge > 0.3 ? 1 : 0
    hint.target = recording && !analyser.everHeard && stateAge > options.noInputHintDelay ? 1 : 0

    if !isHidden {
      // While the bar fades out it keeps whatever outcome it was showing.
      let isDone = state == .done
      var isError = false
      if case .error = state { isError = true }
      check.target = isDone && (stateAge > 0.09 || reduce) ? 1 : 0
      checkScale.target = 1
      success.target = isDone ? 1 : 0
      errorGlyph.target = isError ? 1 : 0
      errorScale.target = 1
      failure.target = isError ? 1 : 0
      messageAlpha.target = isError && !errorText.isEmpty && stateAge > 0.14 ? 1 : 0
      neutral.target = state == .cancelled ? 1 : 0
    }

    if reduce {
      let level = recording ? analyser.slow : 0
      calmLength.target = processing ? 15 : 5 + 22 * level
    }

    cancelHover.target = hover == .control(.cancel) ? 1 : 0
    finishHover.target = hover == .control(.finish) ? 1 : 0
    cancelPress.target = pressed == .cancel ? 1 : 0
    finishPress.target = pressed == .finish ? 1 : 0
  }

  private func configureSprings() {
    let reduce = options.reduceMotion
    func tune(_ spring: inout Spring, _ response: Double, _ damping: Double) {
      spring.response = response
      spring.damping = reduce ? 1 : damping
    }
    tune(&presence, reduce ? 0.3 : 0.4, 0.66)
    tune(&width, reduce ? 0.34 : 0.46, 0.74)
    tune(&timer, 0.3, 1)
    tune(&controls, 0.32, 0.78)
    tune(&inkFlat, 0.4, 0.62)
    tune(&inkAlpha, 0.2, 1)
    tune(&inkDim, 0.7, 1)
    tune(&typeMix, 0.35, 1)
    tune(&wipe, 0.36, 1)
    tune(&nibAlpha, 0.22, 1)
    tune(&caret, 0.36, 0.7)
    tune(&idle, 0.5, 1)
    tune(&check, reduce ? 0.25 : 0.36, 0.9)
    tune(&checkScale, 0.34, 0.5)
    tune(&errorGlyph, 0.25, 1)
    tune(&errorScale, 0.34, 0.5)
    tune(&messageAlpha, 0.3, 1)
    tune(&success, 0.3, 1)
    tune(&failure, 0.3, 1)
    tune(&neutral, 0.2, 1)
    tune(&hint, 0.4, 1)
    tune(&shimmer, 0.4, 1)
    tune(&shake, 0.17, 0.22)
    tune(&calmLength, 0.3, 1)
    tune(&guide, 0.45, 1)
    tune(&cancelHover, 0.22, 0.7)
    tune(&finishHover, 0.22, 0.7)
    tune(&cancelPress, 0.14, 1)
    tune(&finishPress, 0.14, 1)
  }

  private func stepSprings(_ dt: Double) {
    presence.step(dt); width.step(dt); timer.step(dt); controls.step(dt)
    inkFlat.step(dt); inkAlpha.step(dt); inkDim.step(dt); typeMix.step(dt)
    wipe.step(dt); nibAlpha.step(dt); caret.step(dt); idle.step(dt)
    check.step(dt); checkScale.step(dt); errorGlyph.step(dt); errorScale.step(dt)
    messageAlpha.step(dt); success.step(dt); failure.step(dt); neutral.step(dt)
    hint.step(dt); shimmer.step(dt); shake.step(dt); calmLength.step(dt); guide.step(dt)
    cancelHover.step(dt); finishHover.step(dt); cancelPress.step(dt); finishPress.step(dt)
  }

  private var allSpringsSettled: Bool {
    presence.isSettled() && width.isSettled(tolerance: 0.02) && timer.isSettled()
      && controls.isSettled() && inkFlat.isSettled() && inkAlpha.isSettled()
      && inkDim.isSettled() && typeMix.isSettled() && wipe.isSettled()
      && nibAlpha.isSettled() && caret.isSettled() && idle.isSettled()
      && check.isSettled() && errorGlyph.isSettled() && messageAlpha.isSettled()
      && success.isSettled() && failure.isSettled() && neutral.isSettled()
      && hint.isSettled() && shimmer.isSettled() && shake.isSettled(tolerance: 0.02)
      && guide.isSettled()
      && cancelHover.isSettled() && finishHover.isSettled()
  }

  private func resetVisuals() {
    width.snap(to: RecordingBarMetrics.dotWidth)
    if options.reduceMotion { width.snap(to: RecordingBarMetrics.restWidth) }
    for keyPath in [
      \RecordingBarModel.timer, \.controls, \.inkFlat, \.inkAlpha, \.typeMix, \.wipe, \.nibAlpha,
      \.caret, \.check, \.errorGlyph, \.messageAlpha, \.success, \.failure, \.neutral, \.hint,
      \.shimmer, \.shake, \.guide
    ] {
      self[keyPath: keyPath].snap(to: 0)
    }
    inkDim.snap(to: 1)
    idle.snap(to: 1)
    calmLength.snap(to: 5)
  }

  // MARK: - Frame

  func makeFrame() -> RecordingBarFrame {
    var f = RecordingBarFrame()
    let reduce = options.reduceMotion
    let mid = RecordingBarMetrics.height / 2
    let w = currentWidth
    let p = presence.value

    f.width = w
    if reduce {
      f.alpha = clamp01(p)
      f.scale = 1
      f.offsetY = 0
    } else {
      f.alpha = clamp01(p * 1.8)
      f.scale = 0.55 + 0.45 * min(p, 1.12)
      f.offsetY = (1 - min(p, 1.12)) * 12
    }
    f.offsetX = shake.value

    let timerValue = clamp01(timer.value)
    let reveal = clamp01(controls.value)
    let hintValue = clamp01(hint.value)
    let slot = timerSlotWidth
    let rightInset = lerp(14, 10 + slot + 12, timerValue)
    // In the landing dot the nib sits dead centre; it slides out as the pill unfurls.
    let unfurl = smoothstep(0, 1, (w - RecordingBarMetrics.dotWidth) / 30)
    let nibRestX = lerp(w / 2, w - rightInset, unfurl)
    f.nibRestX = nibRestX

    // Ink
    let flat = inkFlat.value
    let flatClamped = clamp01(flat)
    f.fadeStart = lerp(6, 27, reveal)
    f.fadeEnd = f.fadeStart + 24
    f.typeMix = clamp01(typeMix.value)
    f.shimmer = clamp01(shimmer.value)
    f.shimmerPhase = (time / 1.25).truncatingRemainder(dividingBy: 1)
    f.inkGlow = 1 - f.typeMix
    let wipeValue = clamp01(wipe.value)
    f.wipeEdge = wipeValue < 0.002 ? .infinity : lerp(nibRestX + 12, f.fadeStart - 12, wipeValue)
    lastWipeEdge = f.wipeEdge
    lastNibRestX = nibRestX

    if reduce {
      let centre = (11 + nibRestX + 2) / 2
      let half = max(2, calmLength.value)
      var stroke = InkStroke()
      stroke.points = [CGPoint(x: centre - half, y: mid), CGPoint(x: centre + half, y: mid)]
      stroke.halves = [0, 0]
      f.strokes = [stroke]
      f.inkVersion = [centre, half]
      f.ribbon = 0
      f.inkLineWidth = 2.6 + 1.2 * analyser.slow
      let pulse = 0.72 + 0.28 * cos(2 * Double.pi * time / 1.8)
      f.inkAlpha = clamp01(inkAlpha.value) * lerp(1, pulse, clamp01(shimmer.value))
      f.fadeStart = -40
      f.fadeEnd = -20
      f.inkGlow = 0
      f.shimmer = 0
    } else {
      f.ribbon = max(0, 1 - flat)
      f.inkLineWidth = lerp(0.85, 2.6, flatClamped)
      f.inkAlpha = clamp01(inkAlpha.value) * inkDim.value
      // Ink only changes while the pen or the paper moves, or while it is being set.
      let version = [scribe.paper, Double(scribe.points.count), flat, nibRestX, f.fadeStart]
      if version != strokeVersion {
        strokeVersion = version
        strokeCache = makeStrokes(nibRestX: nibRestX, flat: flat, leftEdge: f.fadeStart - 6, mid: mid)
      }
      f.strokes = strokeCache
      f.inkVersion = version
      f.guideAlpha = clamp01(guide.value) * (1 - flatClamped)
      f.guideStart = f.fadeStart + 5
      f.guideEnd = nibRestX - 7
      f.guideY = mid + Scribe.baseline
    }

    // Nib
    let env = analyser.envelope
    let idleValue = clamp01(idle.value)
    let caretValue = caret.value
    let caretClamped = clamp01(caretValue)
    let pulse = breath * idleValue * (1 - caretClamped)
    let dot = (4.2 + 2.1 * env) * (1 + 0.2 * pulse)
    f.nibSize = CGSize(width: lerp(dot, 2, caretClamped), height: max(2, lerp(dot, 12, caretValue)))
    f.nibCenter = CGPoint(
      x: nibRestX + scribe.nibX * (1 - flatClamped) + 4 * caretClamped,
      y: mid + scribe.nibY * (1 - flatClamped)
    )
    let blink = 0.5 + 0.5 * cos(2 * Double.pi * time / 1.05)
    let resting = 1 - 0.3 * idleValue * (1 - caretClamped) * (1 - breath)
    f.nibAlpha = clamp01(nibAlpha.value) * resting * lerp(1, 0.3 + 0.7 * blink, caretClamped)
    f.nibGlow = (0.5 + 0.5 * env) * (1 - 0.4 * idleValue * (1 - breath)) * (1 - caretClamped)
    if reduce { f.nibAlpha = 0 }

    // Right-hand slot
    f.timerText = Self.format(seconds: elapsedSeconds)
    // The clock waits for the pill to finish unfurling, so the nib never crosses it.
    let room = smoothstep(RecordingBarMetrics.restWidth - 26, RecordingBarMetrics.restWidth - 5, w)
    let slotOpen = smoothstep(0.75, 1, timerValue) * room
    f.timerAlpha = slotOpen * (1 - reveal) * (1 - hintValue)
    f.hintAlpha = slotOpen * (1 - reveal) * hintValue
    f.hintMix = hintValue

    // Controls
    let buttonY = mid
    let half = RecordingBarMetrics.buttonSize / 2 + RecordingBarMetrics.buttonInset
    f.cancel.center = CGPoint(x: half, y: buttonY)
    f.finish.center = CGPoint(x: w - half, y: buttonY)
    f.cancel.alpha = reveal
    f.finish.alpha = reveal
    let base = reduce ? 1 : 0.6 + 0.4 * controls.value
    f.cancel.scale = base * (1 + 0.07 * cancelHover.value - 0.1 * cancelPress.value)
    f.finish.scale = base * (1 + 0.07 * finishHover.value - 0.1 * finishPress.value)
    f.cancel.highlight = clamp01(cancelHover.value + cancelPress.value)
    f.finish.highlight = clamp01(finishHover.value + finishPress.value)

    // Outcome
    f.checkProgress = clamp01(check.value)
    f.checkAlpha = clamp01(check.value * 4)
    f.checkScale = reduce ? 1 : checkScale.value
    f.errorAlpha = clamp01(errorGlyph.value)
    f.errorScale = reduce ? 1 : errorScale.value
    f.message = errorText
    f.messageAlpha = clamp01(messageAlpha.value)
    f.glyphX = errorText.isEmpty || f.errorAlpha < 0.01 ? w / 2 : 14 + 6
    if f.checkAlpha > 0.01 { f.glyphX = w / 2 }
    f.messageX = 14 + 12 + 6
    f.messageWidth = max(0, w - f.messageX - 11)

    f.successMix = clamp01(success.value)
    f.errorMix = clamp01(failure.value)
    f.neutralMix = clamp01(neutral.value)
    return f
  }

  private func makeStrokes(nibRestX: Double, flat: Double, leftEdge: Double, mid: Double) -> [InkStroke] {
    let points = scribe.points
    guard !points.isEmpty else { return [] }
    let origin = nibRestX - scribe.paper
    let squash = 1 - flat
    let ribbon = max(0, squash)
    // As the scrawl is pressed flat it also breaks into words, the way type would set it.
    let gap = 2.5 * clamp01(flat)
    var breaks: [Double] = []
    if gap > 0.05 {
      for p in points where p.breaksWord { breaks.append(p.x) }
    }
    var nextBreak = 0
    var strokes: [InkStroke] = []
    var current = InkStroke()
    var skipping = true
    for p in points {
      let x = origin + p.x
      if x < leftEdge {
        skipping = true
        continue
      }
      if !breaks.isEmpty {
        while nextBreak < breaks.count - 1, breaks[nextBreak] + gap < p.x { nextBreak += 1 }
        if abs(p.x - breaks[nextBreak]) < gap {
          skipping = true
          continue
        }
      }
      if p.startsStroke || skipping {
        if current.points.count > 1 { strokes.append(current) }
        current = InkStroke()
        current.points.reserveCapacity(96)
        current.halves.reserveCapacity(96)
        skipping = false
      }
      current.points.append(CGPoint(x: x, y: mid + p.y * squash))
      current.halves.append(CGFloat(p.half * ribbon))
    }
    if current.points.count > 1 { strokes.append(current) }
    return strokes
  }

  private var timerSlotWidth: Double {
    let seconds = elapsedSeconds
    if seconds >= 3600 { return 42 }
    return seconds >= 600 ? 30 : 24
  }

  static func format(seconds: Int) -> String {
    let s = max(0, seconds)
    if s >= 3600 {
      return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
    return String(format: "%d:%02d", s / 60, s % 60)
  }
}
