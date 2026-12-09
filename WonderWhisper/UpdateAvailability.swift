import Foundation
import Combine

/// Whether a newer build is out, for the main window sidebar's update control.
///
/// Scheduled checks are passive: a found update only changes `status` (Sparkle's gentle
/// reminders, see `UpdaterController`), so nothing pops up while the user works. A click on the
/// control either runs a quiet check, with brief "checking" and "up to date" feedback in place,
/// or, once an update is known, opens Sparkle's update window to install it.
@MainActor
final class UpdateAvailability: ObservableObject {
  enum Status: Equatable {
    case idle
    /// A check the user asked for from the sidebar is running.
    case checking
    /// Brief feedback after a check from the sidebar found nothing newer.
    case upToDate
    /// A newer build is ready; `version` is its display version when the appcast names one.
    case updateAvailable(version: String?)
    /// Brief feedback after a check from the sidebar failed (offline, appcast unreachable).
    case unavailable

    var isUpdateAvailable: Bool {
      if case .updateAvailable = self { return true }
      return false
    }
  }

  /// What the updater reports, in the order Sparkle reports it.
  enum Event: Equatable {
    case found(version: String?)
    case notFound
    /// The check ended; `failed` is true for an error other than "no update".
    case cycleFinished(failed: Bool)
    /// Sparkle closed the update session (installed, skipped or dismissed by the user).
    case sessionEnded
  }

  @Published private(set) var status: Status = .idle

  private let driver: UpdateDriver
  private let feedbackDuration: Duration
  /// Set while a check the user started from the sidebar waits for its answer, so only that
  /// check shows "up to date" or "unavailable". Scheduled checks stay silent.
  private var manualCheckPending = false
  private var feedbackReset: Task<Void, Never>?

  init(driver: UpdateDriver, feedbackDuration: Duration = .seconds(3)) {
    self.driver = driver
    self.feedbackDuration = feedbackDuration
  }

  /// The sidebar control's click.
  func performPrimaryAction() {
    switch status {
    case .checking:
      return
    case .updateAvailable:
      driver.showUpdate()
    case .idle, .upToDate, .unavailable:
      // Feedback from an earlier check ends here, with its reset timer, so it can never stay up.
      clearFeedback()
      status = .idle
      // Sparkle is already mid-check or showing its own window: bring that forward instead of
      // starting a check it would ignore.
      guard driver.canCheck else {
        driver.showUpdate()
        return
      }
      manualCheckPending = true
      status = .checking
      driver.checkInBackground()
    }
  }

  func handle(_ event: Event) {
    switch event {
    case .found(let version):
      clearFeedback()
      manualCheckPending = false
      status = .updateAvailable(version: version.flatMap { $0.isEmpty ? nil : $0 })
    case .notFound:
      if manualCheckPending {
        manualCheckPending = false
        showFeedback(.upToDate)
      } else if status.isUpdateAvailable {
        status = .idle
      }
    case .cycleFinished(let failed):
      guard manualCheckPending else { return }
      manualCheckPending = false
      if failed {
        showFeedback(.unavailable)
      } else if status == .checking {
        status = .idle
      }
    case .sessionEnded:
      if status.isUpdateAvailable { status = .idle }
    }
  }

  private func showFeedback(_ feedback: Status) {
    clearFeedback()
    status = feedback
    let duration = feedbackDuration
    feedbackReset = Task { [weak self] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled, let self, self.status == feedback else { return }
      self.status = .idle
    }
  }

  private func clearFeedback() {
    feedbackReset?.cancel()
    feedbackReset = nil
  }
}
