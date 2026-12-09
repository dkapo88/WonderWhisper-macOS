import Foundation
import Sparkle

/// Turns Sparkle's delegate callbacks into `UpdateAvailability.Event`s and opts scheduled checks
/// into gentle reminders. Sparkle calls its delegates on the main thread.
final class SparkleUpdateBridge: NSObject, SPUUpdaterDelegate,
  SPUStandardUserDriverDelegate {
  /// `SUNoUpdateError`: the check worked and found nothing newer.
  private static let noUpdateErrorCode = 1001

  var onEvent: (@MainActor (UpdateAvailability.Event) -> Void)?

  private func emit(_ event: UpdateAvailability.Event) {
    MainActor.assumeIsolated { onEvent?(event) }
  }

  // MARK: SPUUpdaterDelegate

  func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
    emit(.found(version: item.displayVersionString))
  }

  func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
    emit(.notFound)
  }

  func updater(
    _ updater: SPUUpdater,
    didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
    error: (any Error)?
  ) {
    emit(.cycleFinished(failed: Self.isFailure(error)))
  }

  /// Whether a finished check failed: any error but Sparkle's "no update found".
  static func isFailure(_ error: (any Error)?) -> Bool {
    guard let error = error.map({ $0 as NSError }) else { return false }
    return !(error.domain == SUSparkleErrorDomain && error.code == noUpdateErrorCode)
  }

  // MARK: SPUStandardUserDriverDelegate

  var supportsGentleScheduledUpdateReminders: Bool { true }

  /// Scheduled checks never open Sparkle's alert; the sidebar and menu bar show the update.
  /// Checks the user asks for always use Sparkle's window (Sparkle does not ask here for those).
  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem,
    andInImmediateFocus immediateFocus: Bool
  ) -> Bool {
    false
  }

  /// Sparkle expects this when the delegate shows scheduled updates itself. Nothing to do here:
  /// `didFindValidUpdate` already put the update in `availability`, which the sidebar shows.
  func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool,
    forUpdate update: SUAppcastItem,
    state: SPUUserUpdateState
  ) {}

  func standardUserDriverWillFinishUpdateSession() {
    emit(.sessionEnded)
  }
}
