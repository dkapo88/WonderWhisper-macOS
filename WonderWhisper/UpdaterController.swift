import Foundation
import Combine
import Sparkle

/// Owns the Sparkle updater for the app's lifetime.
///
/// Sparkle checks on its own schedule (see `SUScheduledCheckInterval` in Info.plist): shortly
/// after launch and then daily. Those scheduled checks use gentle reminders: a found update is
/// shown by the main window sidebar's update control and the menu bar's "Install Update…" item
/// instead of Sparkle's alert popping up over the user's work. `availability` carries that state.
/// Checks the user asks for ("Check for Updates…", clicking the update control once an update is
/// known) still open Sparkle's own window.
///
/// Updates are verified twice before install: an EdDSA signature over the DMG (`SUPublicEDKey`)
/// and a check that the new build's code signature matches the running app. That second check is
/// why an update cannot silently swap in a differently-signed build and reset the user's
/// Accessibility/Microphone grants.
@MainActor
final class UpdaterController: ObservableObject {
  static let shared = UpdaterController()

  private let updaterController: SPUStandardUpdaterController
  /// Sparkle holds its delegates weakly, so the bridge is kept here.
  // periphery:ignore - only held, to keep Sparkle's weakly held delegate alive
  private let bridge: SparkleUpdateBridge

  /// Whether an update is out, for the sidebar's update control.
  let availability: UpdateAvailability

  /// False while a check is already running, so the menu item can disable itself.
  @Published private(set) var canCheckForUpdates = false

  private init() {
    let bridge = SparkleUpdateBridge()
    let controller = SPUStandardUpdaterController(
      // Headless launches never check, so Sparkle's window cannot pop up over the user's work.
      startingUpdater: !AppConfig.runsHeadless,
      updaterDelegate: bridge,
      userDriverDelegate: bridge
    )
    let availability = UpdateAvailability(driver: SparkleUpdateDriver(updater: controller.updater))
    bridge.onEvent = { availability.handle($0) }
    updaterController = controller
    self.bridge = bridge
    self.availability = availability
    controller.updater
      .publisher(for: \.canCheckForUpdates)
      .assign(to: &$canCheckForUpdates)
  }

  func checkForUpdates() {
    updaterController.updater.checkForUpdates()
  }
}

/// `UpdateDriver` over Sparkle's updater.
@MainActor
private final class SparkleUpdateDriver: UpdateDriver {
  private let updater: SPUUpdater

  init(updater: SPUUpdater) {
    self.updater = updater
  }

  var canCheck: Bool { updater.canCheckForUpdates }

  func checkInBackground() {
    updater.checkForUpdatesInBackground()
  }

  func showUpdate() {
    // With a gentle reminder pending, this brings that update's window forward.
    updater.checkForUpdates()
  }
}
