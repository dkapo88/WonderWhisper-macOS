import AppKit

public enum RecordingBarAppearance {
  case dark
  case light
}

/// A colour as plain numbers so the renderer can mix states without touching AppKit.
struct Ink: Equatable {
  var r: Double
  var g: Double
  var b: Double
  var a: Double = 1

  func mixed(_ other: Ink, _ t: Double) -> Ink {
    let k = clamp01(t)
    return Ink(
      r: r + (other.r - r) * k,
      g: g + (other.g - g) * k,
      b: b + (other.b - b) * k,
      a: a + (other.a - a) * k
    )
  }

  func alpha(_ value: Double) -> Ink { Ink(r: r, g: g, b: b, a: value) }
  func faded(_ factor: Double) -> Ink { Ink(r: r, g: g, b: b, a: a * factor) }

  var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

/// Every colour the bar uses, for one appearance.
///
/// Dark is light-writing on smoked glass; light is ink on paper. The warm ramp is the
/// app's existing signal ramp (amber into coral), so the bar still reads as WonderWhisper.
struct RecordingBarPalette {
  /// Ink colour by distance behind the nib: fresh ink first.
  var inkStops: [(distance: Double, colour: Ink)]
  var nib: Ink
  var nibGlow: Ink
  var type: Ink
  var typeBright: Ink
  var neutral: Ink
  var success: Ink
  var failure: Ink
  var hint: Ink
  var secondaryText: Ink
  var primaryText: Ink
  /// Laid over the blur so content keeps its contrast on any wallpaper.
  var glassTint: Ink
  var solidFill: Ink
  var border: Ink
  var sheenTop: Ink
  var cancelFill: Ink
  var cancelGlyph: Ink
  var finishFill: Ink
  var finishGlyph: Ink
  var shadowOpacity: Float
  var glows: Bool

  static func make(_ appearance: RecordingBarAppearance) -> RecordingBarPalette {
    switch appearance {
    case .dark:
      return RecordingBarPalette(
        inkStops: [
          (0, Ink(r: 1.00, g: 0.94, b: 0.74)),
          (7, Ink(r: 1.00, g: 0.82, b: 0.35)),
          (28, Ink(r: 1.00, g: 0.58, b: 0.31)),
          (58, Ink(r: 0.99, g: 0.40, b: 0.42))
        ],
        nib: Ink(r: 1.00, g: 0.96, b: 0.84),
        nibGlow: Ink(r: 1.00, g: 0.70, b: 0.30),
        type: Ink(r: 1, g: 1, b: 1, a: 0.42),
        typeBright: Ink(r: 1, g: 1, b: 1, a: 1),
        neutral: Ink(r: 0.62, g: 0.63, b: 0.66),
        success: Ink(r: 0.37, g: 0.90, b: 0.61),
        failure: Ink(r: 1.00, g: 0.43, b: 0.42),
        hint: Ink(r: 1.00, g: 0.76, b: 0.28),
        secondaryText: Ink(r: 1, g: 1, b: 1, a: 0.62),
        primaryText: Ink(r: 1, g: 1, b: 1, a: 0.94),
        glassTint: Ink(r: 0.05, g: 0.05, b: 0.07, a: 0.74),
        solidFill: Ink(r: 0.11, g: 0.11, b: 0.13),
        border: Ink(r: 1, g: 1, b: 1, a: 0.16),
        sheenTop: Ink(r: 1, g: 1, b: 1, a: 0.10),
        cancelFill: Ink(r: 1, g: 1, b: 1, a: 0.15),
        cancelGlyph: Ink(r: 1, g: 1, b: 1, a: 0.92),
        finishFill: Ink(r: 0.99, g: 0.42, b: 0.36),
        finishGlyph: Ink(r: 1, g: 1, b: 1),
        shadowOpacity: 0.30,
        glows: true
      )
    case .light:
      return RecordingBarPalette(
        inkStops: [
          (0, Ink(r: 0.92, g: 0.29, b: 0.17)),
          (9, Ink(r: 0.74, g: 0.21, b: 0.24)),
          (30, Ink(r: 0.17, g: 0.18, b: 0.34)),
          (58, Ink(r: 0.13, g: 0.15, b: 0.30))
        ],
        nib: Ink(r: 0.92, g: 0.29, b: 0.17),
        nibGlow: Ink(r: 0.92, g: 0.29, b: 0.17, a: 0.5),
        type: Ink(r: 0.10, g: 0.11, b: 0.16, a: 0.36),
        typeBright: Ink(r: 0.10, g: 0.11, b: 0.16, a: 0.92),
        neutral: Ink(r: 0.50, g: 0.51, b: 0.55),
        success: Ink(r: 0.09, g: 0.60, b: 0.36),
        failure: Ink(r: 0.84, g: 0.17, b: 0.20),
        hint: Ink(r: 0.78, g: 0.46, b: 0.02),
        secondaryText: Ink(r: 0, g: 0, b: 0, a: 0.56),
        primaryText: Ink(r: 0, g: 0, b: 0, a: 0.88),
        glassTint: Ink(r: 0.98, g: 0.975, b: 0.96, a: 0.80),
        solidFill: Ink(r: 0.97, g: 0.965, b: 0.95),
        border: Ink(r: 0, g: 0, b: 0, a: 0.13),
        sheenTop: Ink(r: 1, g: 1, b: 1, a: 0.55),
        cancelFill: Ink(r: 0, g: 0, b: 0, a: 0.09),
        cancelGlyph: Ink(r: 0, g: 0, b: 0, a: 0.78),
        finishFill: Ink(r: 0.90, g: 0.27, b: 0.20),
        finishGlyph: Ink(r: 1, g: 1, b: 1),
        shadowOpacity: 0.20,
        glows: false
      )
    }
  }

  func ink(behindNib distance: Double) -> Ink {
    guard let first = inkStops.first, let last = inkStops.last else { return nib }
    if distance <= first.distance { return first.colour }
    for index in 1..<inkStops.count where distance <= inkStops[index].distance {
      let a = inkStops[index - 1]
      let b = inkStops[index]
      return a.colour.mixed(b.colour, (distance - a.distance) / (b.distance - a.distance))
    }
    return last.colour
  }
}
