import CoreGraphics
import Foundation

/// What the app tells the bar. Listening and speaking are not separate inputs: while
/// `recording`, the bar works them out from the audio level.
public enum RecordingBarState: Equatable {
  case hidden
  case recording
  case processing
  case done
  case error(message: String?)
  case cancelled
}

/// What the bar is showing, for accessibility and the demo captions.
public enum RecordingBarPhase: String {
  case hidden, listening, speaking, processing, done, error, cancelled
}

public enum RecordingBarControl: Equatable {
  case cancel
  case finish
}

public enum RecordingBarHover: Equatable {
  case none
  case bar
  case control(RecordingBarControl)
}

/// Fixed sizes, in points. `restWidth` x `height` is the bar while recording.
public enum RecordingBarMetrics {
  public static let height: Double = 28
  public static let restWidth: Double = 120
  public static let processingWidth: Double = 92
  public static let glyphWidth: Double = 44
  public static let dotWidth: Double = 28
  public static let maxWidth: Double = 240
  public static let buttonSize: Double = 19
  public static let buttonInset: Double = 5
  /// Transparent room around the pill for its shadow and its spring overshoot.
  public static let padding: Double = 40
  /// Gap between the menu bar and the top of the pill, as in today's overlay.
  public static let topGap: Double = 6
  /// The size a host view or window needs.
  public static let canvasSize = CGSize(
    width: maxWidth + padding * 2,
    height: height + padding * 2
  )
}

/// A polyline of ink in pill coordinates (origin bottom-left of the pill, y up).
public struct InkStroke {
  public var points: [CGPoint] = []
  public var halves: [CGFloat] = []
}

/// Everything a renderer needs for one frame. The model produces it; the layer tree
/// applies it. It carries no colours: those depend on the appearance.
public struct RecordingBarFrame {
  public struct Button {
    public var center: CGPoint = .zero
    public var alpha: Double = 0
    public var scale: Double = 1
    public var highlight: Double = 0
  }

  // Pill
  public var width: Double = RecordingBarMetrics.dotWidth
  public var alpha: Double = 0
  public var scale: Double = 1
  public var offsetX: Double = 0
  public var offsetY: Double = 0

  // Ink
  public var strokes: [InkStroke] = []
  /// Changes whenever `strokes` does, so a renderer can skip rebuilding its paths.
  public var inkVersion: [Double] = []
  /// 1 draws the broad-nib ribbon, 0 draws only the centre line.
  public var ribbon: Double = 1
  public var inkLineWidth: Double = 0.9
  public var inkAlpha: Double = 0
  public var inkGlow: Double = 1
  public var fadeStart: Double = 6
  public var fadeEnd: Double = 32
  /// Ink right of this x has been wiped away.
  public var wipeEdge: Double = .infinity
  public var nibRestX: Double = 14
  /// 0 is handwriting colour, 1 is set type.
  public var typeMix: Double = 0
  public var shimmer: Double = 0
  public var shimmerPhase: Double = 0
  /// The dotted writing line the pen rests on.
  public var guideAlpha: Double = 0
  public var guideStart: Double = 0
  public var guideEnd: Double = 0
  public var guideY: Double = 0

  // Nib (a dot that becomes a caret)
  public var nibCenter: CGPoint = .zero
  public var nibSize: CGSize = .zero
  public var nibAlpha: Double = 0
  public var nibGlow: Double = 0

  // Right-hand slot
  public var timerText: String = "0:00"
  public var timerAlpha: Double = 0
  public var hintAlpha: Double = 0

  // Controls
  public var cancel = Button()
  public var finish = Button()

  // Outcome glyphs
  public var checkProgress: Double = 0
  public var checkAlpha: Double = 0
  public var checkScale: Double = 1
  public var errorAlpha: Double = 0
  public var errorScale: Double = 1
  public var glyphX: Double = 0
  public var message: String = ""
  public var messageAlpha: Double = 0
  public var messageX: Double = 0
  public var messageWidth: Double = 0

  // Colour mixes
  public var successMix: Double = 0
  public var errorMix: Double = 0
  public var neutralMix: Double = 0
  public var hintMix: Double = 0

  public init() {}
}
