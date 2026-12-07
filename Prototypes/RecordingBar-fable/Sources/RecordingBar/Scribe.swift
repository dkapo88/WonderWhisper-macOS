import Foundation

/// One sample of ink, in paper space: x grows to the right as the pen writes, y is up
/// from the vertical centre of the bar.
public struct InkPoint {
  public var x: Double
  public var y: Double
  /// Half the width of the broad nib at this point (pressure).
  public var half: Double
  /// True when the pen was lifted before this point, so it starts a new stroke.
  public var startsStroke: Bool
  /// True where set type would put a space: the scrawl runs words together, type does not.
  public var breaksWord = false
}

/// The visualiser's idea: speech drives a pen.
///
/// Handwriting is modelled the way Hollerbach described it: a steady drift to the
/// right plus two coupled oscillations, one vertical, one horizontal. Loudness sets the
/// stroke height and pressure, the pace of speech sets how fast the pen moves, a hard
/// syllable throws a tall ascender, and a pause between words lifts the pen and leaves
/// a gap. The result reads as a line of cursive whose rhythm is the rhythm of the voice.
public struct Scribe {
  public private(set) var points: [InkPoint] = []
  /// How far the paper has travelled past the nib, in points.
  public private(set) var paper: Double = 0
  /// Where the pen tip is relative to its rest position (x right, y up).
  public private(set) var nibX: Double = 0
  public private(set) var nibY: Double = Scribe.baseline
  public private(set) var penDown = false

  /// Strokes per second at an ordinary speaking level.
  var rate = 4.5
  /// Height of a lower-case letter at full level, in points.
  var xHeight = 6.2
  /// Where the writing line sits relative to the bar's centre. It matches the baseline
  /// of the timer's digits, so the handwriting and the clock share a line.
  public static let baseline = -3.4
  var baseline = Scribe.baseline
  var slant = 0.24
  /// Paper left between words.
  var wordGap = 6.5

  private var rng = SplitMix64(state: 0x5EED_CAFE)
  private var theta = 0.0
  private var amp = 0.0
  private var loop = 1.5
  private var loopTarget = 1.5
  private var height = 1.0
  private var pitch = 5.6
  private var lettersToBreak = 3
  private var pendingBreak = false
  private var closing = false
  private var gapLeft = 0.0
  private var strokeAge = 0.0
  private var lettersInWord = 0
  private var lastWasDescender = false
  private var carry = 0.0
  private var pendingOnset = 0.0
  private var startStroke = false

  /// The pen rests on the writing line.
  public var restY: Double { baseline }

  static let substep = 1.0 / 240.0

  public init() {}

  public mutating func reset() {
    let seed = rng
    self = Scribe()
    rng = seed
    nibY = baseline
  }

  /// True while the pen or the paper is still moving.
  public var isMoving: Bool {
    penDown || gapLeft > 0.05 || abs(nibY - baseline) > 0.02 || abs(nibX) > 0.02
  }

  /// Advances the pen. `voiced` is the analyser's gate; `onset` is the strength of a
  /// syllable attack that landed in this step (0 if none).
  public mutating func step(_ dt: Double, envelope: Double, voiced: Bool, onset: Double) {
    pendingOnset = max(pendingOnset, onset)
    carry += dt
    while carry >= Self.substep {
      carry -= Self.substep
      substep(Self.substep, envelope: envelope, voiced: voiced)
    }
  }

  /// Lifts the pen where it is (recording stopped).
  public mutating func release() {
    penDown = false
    closing = false
    gapLeft = 0
  }

  /// Lets the pen drift back to rest without writing.
  public mutating func settle(_ dt: Double) {
    let k = 1 - exp(-dt / 0.07)
    nibX += (0 - nibX) * k
    nibY += (baseline - nibY) * k
  }

  /// Drops ink more than `offset` points to the right of the nib's rest position
  /// (negative offsets are behind the nib). Used to make a wipe permanent.
  public mutating func erase(rightOf offset: Double) {
    release()
    let cutoff = paper + offset
    points.removeAll { $0.x > cutoff }
  }

  /// Forgets ink that has scrolled out of view.
  public mutating func trim(keeping span: Double) {
    let cutoff = paper - span
    guard let first = points.first, first.x < cutoff - 24 else { return }
    if let index = points.firstIndex(where: { $0.x >= cutoff }) {
      points.removeFirst(index)
      if !points.isEmpty { points[0].startsStroke = true }
    } else {
      points.removeAll(keepingCapacity: true)
    }
  }

  /// Total horizontal extent of the ink that is within `span` of the nib.
  public func inkExtent(within span: Double) -> Double {
    let cutoff = paper - span
    var lo = Double.infinity
    var hi = -Double.infinity
    for p in points where p.x >= cutoff {
      lo = min(lo, p.x)
      hi = max(hi, p.x)
    }
    return hi > lo ? hi - lo : 0
  }

  /// A few flat words, so "transcribing" has something to set in type even when
  /// nothing was written.
  public mutating func writePlaceholderWords() {
    release()
    paper += wordGap
    for length in [13.0, 8.0, 17.0] {
      var x = 0.0
      var first = true
      while x <= length {
        points.append(InkPoint(x: paper + x, y: baseline, half: 0.6, startsStroke: first))
        first = false
        x += 1
      }
      paper += length + wordGap
    }
    paper -= wordGap - 3
  }

  // MARK: - Pen

  private mutating func substep(_ h: Double, envelope: Double, voiced: Bool) {
    if voiced {
      if !penDown {
        penDown = true
        theta = 0
        amp = 0
        strokeAge = 0
        lettersInWord = 0
        startStroke = true
        gapLeft = 0
        pickLetter(envelope: envelope)
      }
      closing = false
    } else if penDown {
      closing = true
    }

    guard penDown else {
      // Pen is up: the finished word slides away by one word gap, then everything rests.
      if gapLeft > 0.01 {
        let move = gapLeft * (1 - exp(-h / 0.08))
        paper += move
        gapLeft -= move
      }
      let k = 1 - exp(-h / 0.07)
      nibX += (0 - nibX) * k
      nibY += (baseline - nibY) * k
      return
    }

    let pace = 0.78 + 0.6 * envelope
    theta += 2 * Double.pi * rate * pace * h
    if theta >= 2 * Double.pi {
      theta -= 2 * Double.pi
      if closing {
        // The letter is finished and the pen is back on the line: lift it.
        penDown = false
        closing = false
        gapLeft = wordGap
        return
      }
      pickLetter(envelope: envelope)
    }

    var ampTarget = xHeight * min(1.08, 0.16 + 0.98 * pow(envelope, 0.7))
    if closing { ampTarget = max(ampTarget, amp * 0.9) }
    amp += (ampTarget - amp) * (1 - exp(-h / 0.04))
    loop += (loopTarget - loop) * (1 - exp(-h / 0.018))
    strokeAge += h

    let c = pitch / (2 * Double.pi)
    paper += pitch * rate * pace * h
    let u = (1 - cos(theta)) / 2
    let rise = amp * height * u
    let localX = loop * c * sin(theta) + slant * rise
    nibX = localX
    nibY = baseline + rise

    let pressure = (0.42 + 0.7 * envelope) * min(1, strokeAge / 0.05)
    var point = InkPoint(x: paper + localX, y: nibY, half: pressure, startsStroke: startStroke)
    if startStroke {
      points.append(point)
      startStroke = false
      pendingBreak = false
    } else if let last = points.last {
      let dx = point.x - last.x
      let dy = point.y - last.y
      if dx * dx + dy * dy > 0.11 || pendingBreak {
        point.breaksWord = pendingBreak
        pendingBreak = false
        points.append(point)
      }
    }
  }

  /// Chooses the next letterform. Each one is just a height and a loop width.
  private mutating func pickLetter(envelope: Double) {
    let emphasis = pendingOnset
    pendingOnset = 0
    let r = rng.unit()
    let jitter = rng.unit()
    var descender = false
    if emphasis > 0.28 || (envelope > 0.82 && r < 0.45) {
      // A hard syllable or a shout throws an ascender.
      height = 1.9
      loopTarget = 2.5
    } else if r < 0.30 {
      height = 1.0   // e
      loopTarget = 2.1
    } else if r < 0.50 {
      height = 1.0   // n, m: round on top, sharp on the line
      loopTarget = -0.85
    } else if r < 0.65 {
      height = 0.95  // u, i: sharp on top
      loopTarget = 0.95
    } else if r < 0.79 {
      height = 1.85  // l, h
      loopTarget = 2.5
    } else if r < 0.90 && lettersInWord > 0 && !lastWasDescender {
      height = -1.05 // the tail of a g or y
      loopTarget = 2.3
      descender = true
    } else {
      height = 0.72  // o, a
      loopTarget = 2.4
    }
    lastWasDescender = descender
    lettersInWord += 1
    lettersToBreak -= 1
    if lettersToBreak <= 0 {
      pendingBreak = lettersInWord > 1
      lettersToBreak = 2 + Int(rng.unit() * 4)
    }
    pitch = 5.6 * (0.84 + 0.32 * jitter) * (abs(height) > 1.5 ? 0.92 : 1)
  }
}
