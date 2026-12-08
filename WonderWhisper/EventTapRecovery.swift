import CoreGraphics

/// The system switches an event tap off when its callback runs too long or on secure input, and
/// it stays off until re-enabled: hotkeys and Escape would then silently stop working.
enum EventTapRecovery {
  /// Calls `reenable` and returns true when `type` is the system's tap-disabled notice; the
  /// callback should then pass the event through untouched.
  static func reenableIfDisabled(_ type: CGEventType, reenable: () -> Void) -> Bool {
    guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput else { return false }
    reenable()
    return true
  }
}
