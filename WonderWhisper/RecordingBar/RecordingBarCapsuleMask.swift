import AppKit

/// The capsule-shaped mask under the recording bar's blur. The pill's height changes on every
/// frame while it lands (its scale animates), so masks are cached per half-point of height
/// instead of drawing a new image each frame; the cap insets stretch one across any width.
@MainActor
enum RecordingBarCapsuleMask {
  /// More heights than one landing animation passes through; cleared rather than evicted.
  static let cacheLimit = 32
  private static var cache: [Int: NSImage] = [:]

  /// The cache key for `height`: half-points, and never under 2 pt.
  static func bucket(forHeight height: CGFloat) -> Int {
    Int((max(2, height) * 2).rounded())
  }

  static func mask(height: CGFloat) -> NSImage {
    let key = bucket(forHeight: height)
    if let image = cache[key] { return image }
    if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
    let image = draw(height: CGFloat(key) / 2)
    cache[key] = image
    return image
  }

  private static func draw(height h: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: h + 1, height: h), flipped: false) { rect in
      NSColor.black.setFill()
      NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
      return true
    }
    image.capInsets = NSEdgeInsets(top: 0, left: h / 2, bottom: 0, right: h / 2)
    image.resizingMode = .stretch
    return image
  }
}
