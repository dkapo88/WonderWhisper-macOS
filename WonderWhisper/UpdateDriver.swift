import Foundation

/// What `UpdateAvailability` needs from the updater, so the sidebar's state can be driven by a
/// fake in tests without a network or Sparkle's windows. `UpdaterController` adapts Sparkle.
@MainActor
protocol UpdateDriver: AnyObject {
  /// False while a check is already running or the updater never started.
  var canCheck: Bool { get }
  /// A quiet check: no window opens, and the answer arrives as `UpdateAvailability.Event`s.
  func checkInBackground()
  /// Sparkle's own update window: the found update with Install, or a fresh visible check.
  func showUpdate()
}
