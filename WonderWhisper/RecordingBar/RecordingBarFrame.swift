import Foundation
import CoreGraphics

/// What the app tells the bar. Listening and speaking are not separate inputs: while
/// `recording`, the bar works them out from the audio level.
enum RecordingBarState: Equatable {
  case hidden
  case recording
  case processing
  case done
  case error(message: String?)
  case cancelled
}

/// What the bar is showing, for accessibility.
enum RecordingBarPhase: String {
  case hidden, listening, speaking, processing, done, error, cancelled
}

enum RecordingBarControl: Equatable {
  case cancel
  case finish
}

enum RecordingBarHover: Equatable {
  case none
  case bar
  case control(RecordingBarControl)
}

/// Fixed sizes, in points. `restWidth` x `height` is the bar while recording.
enum RecordingBarMetrics {
  static let height: Double = 28
  static let restWidth: Double = 120
  static let processingWidth: Double = 92
  static let glyphWidth: Double = 44
  static let dotWidth: Double = 28
  static let maxWidth: Double = 240
  static let buttonSize: Double = 19
  static let buttonInset: Double = 5
  /// Transparent room around the pill for its shadow and its spring overshoot.
  static let padding: Double = 40
  /// Gap between the menu bar and the top of the pill, as in today's overlay.
  static let topGap: Double = 6
  /// The size a host view or window needs.
  static let canvasSize = CGSize(
    width: maxWidth + padding * 2,
    height: height + padding * 2
  )
}

/// A polyline of ink in pill coordinates (origin bottom-left of the pill, y up).
struct InkStroke {
  var points: [CGPoint] = []
  var halves: [CGFloat] = []
}

/// Everything a renderer needs for one frame. The model produces it; the layer tree
/// applies it. It carries no colours: those depend on the appearance.
struct RecordingBarFrame {
  struct Button {
    var center: CGPoint = .zero
    var alpha: Double = 0
    var scale: Double = 1
    var highlight: Double = 0
  }

  // Pill
  var width: Double = RecordingBarMetrics.dotWidth
  var alpha: Double = 0
  var scale: Double = 1
  var offsetX: Double = 0
  var offsetY: Double = 0

  // Ink
  var strokes: [InkStroke] = []
  /// Changes whenever `strokes` does, so a renderer can skip rebuilding its paths.
  var inkVersion: [Double] = []
  /// 1 draws the broad-nib ribbon, 0 draws only the centre line.
  var ribbon: Double = 1
  var inkLineWidth: Double = 0.9
  var inkAlpha: Double = 0
  var inkGlow: Double = 1
  var fadeStart: Double = 6
  var fadeEnd: Double = 32
  /// Ink right of this x has been wiped away.
  var wipeEdge: Double = .infinity
  var nibRestX: Double = 14
  /// 0 is handwriting colour, 1 is set type.
  var typeMix: Double = 0
  var shimmer: Double = 0
  var shimmerPhase: Double = 0
  /// The dotted writing line the pen rests on.
  var guideAlpha: Double = 0
  var guideStart: Double = 0
  var guideEnd: Double = 0
  var guideY: Double = 0

  // Nib (a dot that becomes a caret)
  var nibCenter: CGPoint = .zero
  var nibSize: CGSize = .zero
  var nibAlpha: Double = 0
  var nibGlow: Double = 0

  // Right-hand slot
  var timerText: String = "0:00"
  var timerAlpha: Double = 0
  var hintAlpha: Double = 0

  // Controls
  var cancel = Button()
  var finish = Button()

  // Outcome glyphs
  var checkProgress: Double = 0
  var checkAlpha: Double = 0
  var checkScale: Double = 1
  var errorAlpha: Double = 0
  var errorScale: Double = 1
  var glyphX: Double = 0
  var message: String = ""
  var messageAlpha: Double = 0
  var messageX: Double = 0
  var messageWidth: Double = 0

  // Colour mixes
  var successMix: Double = 0
  var errorMix: Double = 0
  var neutralMix: Double = 0
  var hintMix: Double = 0

  init() {}
}
