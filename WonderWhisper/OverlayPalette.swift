import AppKit

/// Colors for the floating text surfaces (streaming preview). The recording bar keeps its own
/// light and dark palette in `RecordingBarPalette`.
enum OverlayPalette {
  static let hairlineWidth: CGFloat = 0.5

  /// Translucent dark backdrop for text overlays that sit on top of other apps.
  static let textBackdrop = NSColor.black.withAlphaComponent(0.72)
  static let textBackdropStroke = NSColor.white.withAlphaComponent(0.18)
}
