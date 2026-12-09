import Foundation
@testable import WonderWhisper

/// A made-up updater: it records what `UpdateAvailability` asked for and never touches the
/// network or opens Sparkle's windows.
@MainActor
final class UpdateTestDriver: UpdateDriver {
  var canCheck = true
  private(set) var backgroundChecks = 0
  private(set) var shownUpdates = 0

  func checkInBackground() { backgroundChecks += 1 }
  func showUpdate() { shownUpdates += 1 }
}
