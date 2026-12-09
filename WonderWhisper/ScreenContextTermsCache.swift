import AppKit
import CoreGraphics
import Foundation

/// The window a screen capture was taken for. Two captures with equal keys saw the same
/// window, with the same title, in the same place.
struct ScreenContextWindowKey: Hashable, Sendable {
  var processIdentifier: pid_t
  var windowNumber: Int
  var title: String?
  var bounds: CGRect

  /// The frontmost app's front window, read from the window server (no Accessibility call, so
  /// the app itself is never waited on). Nil when the app has no ordinary window on screen.
  static func frontmost() -> ScreenContextWindowKey? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }
    return frontmost(in: windows, processIdentifier: app.processIdentifier)
  }

  /// The first (frontmost) ordinary window of `processIdentifier` in a window-server listing.
  static func frontmost(
    in windows: [[String: Any]], processIdentifier: pid_t
  ) -> ScreenContextWindowKey? {
    for window in windows {
      guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processIdentifier,
            (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
            let number = (window[kCGWindowNumber as String] as? NSNumber)?.intValue else { continue }
      var bounds = CGRect.zero
      if let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
         let rect = CGRect(dictionaryRepresentation: dictionary) {
        bounds = rect
      }
      return ScreenContextWindowKey(
        processIdentifier: processIdentifier,
        windowNumber: number,
        title: window[kCGWindowName as String] as? String,
        bounds: bounds
      )
    }
    return nil
  }
}

/// The screen terms of the last capture, kept for a few seconds. A second dictation into the
/// same window moments later (a reply sent in two parts, a retry) reuses them instead of
/// capturing and reading the screen again. Any change of window, title, position or size, or
/// `lifetime` passing, makes the next dictation capture afresh.
final class ScreenContextTermsCache: @unchecked Sendable {
  static let defaultLifetime: TimeInterval = 15

  private let lock = NSLock()
  private var entry: (key: ScreenContextWindowKey, result: ScreenContextPreprocessingResult, storedAt: TimeInterval)?
  private let lifetime: TimeInterval
  private let now: @Sendable () -> TimeInterval

  init(
    lifetime: TimeInterval = ScreenContextTermsCache.defaultLifetime,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.lifetime = lifetime
    self.now = clock
  }

  func result(for key: ScreenContextWindowKey) -> ScreenContextPreprocessingResult? {
    let time = now()
    return lock.withLock {
      guard let current = entry, current.key == key, time - current.storedAt < lifetime else {
        entry = nil
        return nil
      }
      return current.result
    }
  }

  func store(_ result: ScreenContextPreprocessingResult, for key: ScreenContextWindowKey) {
    let time = now()
    lock.withLock { entry = (key, result, time) }
  }
}
