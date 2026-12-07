import AppKit
import CoreText

public enum BarAppearance: Sendable { case dark, light }

struct RGBA {
  var r, g, b, a: Double
  init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) {
    self.r = r; self.g = g; self.b = b; self.a = a
  }
  func mix(_ o: RGBA, _ t: Double) -> RGBA {
    let t = min(1, max(0, t))
    return RGBA(r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t, a + (o.a - a) * t)
  }
  func alpha(_ x: Double) -> RGBA { RGBA(r, g, b, a * x) }
  var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: min(1, max(0, a))) }
}

/// Every colour and type decision in one place, per appearance.
struct BarPalette {
  let tint: RGBA
  let solid: RGBA
  let sheen: RGBA
  let innerStroke: RGBA
  let outerStroke: RGBA
  let shadow: RGBA
  let contact: RGBA
  let glyph: RGBA
  let secondary: RGBA
  let stopDisc: RGBA
  let stopSquare: RGBA
  let hoverDisc: RGBA
  // The string.
  let rest: RGBA
  let whisper: RGBA
  let warm: RGBA
  let hot: RGBA
  let processing: RGBA
  let done: RGBA
  let error: RGBA
  let glowStrength: Double

  static let dark = BarPalette(
    tint: RGBA(0.075, 0.075, 0.09, 0.68),
    solid: RGBA(0.12, 0.12, 0.14, 1),
    sheen: RGBA(1, 1, 1, 0.07),
    innerStroke: RGBA(1, 1, 1, 0.13),
    outerStroke: RGBA(0, 0, 0, 0.32),
    shadow: RGBA(0, 0, 0, 0.36),
    contact: RGBA(0, 0, 0, 0.22),
    glyph: RGBA(1, 1, 1, 0.62),
    secondary: RGBA(1, 1, 1, 0.55),
    stopDisc: RGBA(1, 1, 1, 0.13),
    stopSquare: RGBA(1, 1, 1, 0.94),
    hoverDisc: RGBA(1, 1, 1, 0.12),
    rest: RGBA(1, 1, 1, 0.40),
    whisper: RGBA(1.0, 0.95, 0.88, 0.9),
    warm: RGBA(1.0, 0.76, 0.40, 1),
    hot: RGBA(1.0, 0.47, 0.42, 1),
    processing: RGBA(0.56, 0.68, 1.0, 1),
    done: RGBA(0.44, 0.90, 0.64, 1),
    error: RGBA(1.0, 0.43, 0.42, 1),
    glowStrength: 0.9
  )

  static let light = BarPalette(
    tint: RGBA(0.985, 0.985, 0.99, 0.70),
    solid: RGBA(0.965, 0.965, 0.97, 1),
    sheen: RGBA(1, 1, 1, 0.45),
    innerStroke: RGBA(1, 1, 1, 0.55),
    outerStroke: RGBA(0, 0, 0, 0.13),
    shadow: RGBA(0, 0, 0, 0.20),
    contact: RGBA(0, 0, 0, 0.12),
    glyph: RGBA(0, 0, 0, 0.55),
    secondary: RGBA(0, 0, 0, 0.5),
    stopDisc: RGBA(0, 0, 0, 0.075),
    stopSquare: RGBA(0.1, 0.1, 0.12, 0.88),
    hoverDisc: RGBA(0, 0, 0, 0.07),
    rest: RGBA(0, 0, 0, 0.34),
    whisper: RGBA(0.30, 0.24, 0.20, 0.9),
    warm: RGBA(0.93, 0.50, 0.08, 1),
    hot: RGBA(0.89, 0.27, 0.27, 1),
    processing: RGBA(0.22, 0.42, 0.96, 1),
    done: RGBA(0.13, 0.64, 0.38, 1),
    error: RGBA(0.86, 0.22, 0.22, 1),
    glowStrength: 0.42
  )

  static func of(_ appearance: BarAppearance) -> BarPalette {
    appearance == .dark ? .dark : .light
  }
}

public enum BarStyle {
  static let messageFont = NSFont.systemFont(ofSize: 11, weight: .medium)
  static let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)

  static func measure(_ text: String, font: NSFont = messageFont) -> Double {
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: text, attributes: [.font: font])
    )
    return ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
  }

  /// "MacBook Pro Microphone" -> "MacBook Pro Mic"; keeps the hint short.
  static func shortDevice(_ name: String) -> String {
    var n = name.replacingOccurrences(of: "Microphone", with: "Mic")
    if n.count > 18 { n = String(n.prefix(17)) + "…" }
    return n
  }
}
