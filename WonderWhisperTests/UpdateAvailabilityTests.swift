import Foundation
import Testing
@testable import WonderWhisper

/// The sidebar's update state, driven by a made-up updater (no network, no Sparkle windows).
@MainActor
struct UpdateAvailabilityTests {
  private func make(feedback: Duration = .seconds(60)) -> (UpdateAvailability, UpdateTestDriver) {
    let driver = UpdateTestDriver()
    return (UpdateAvailability(driver: driver, feedbackDuration: feedback), driver)
  }

  @Test func startsIdleWithoutCheckingOrShowingAnything() {
    let (updates, driver) = make()
    #expect(updates.status == .idle)
    #expect(driver.backgroundChecks == 0 && driver.shownUpdates == 0)
  }

  @Test func clickWhileIdleRunsAQuietCheckAndShowsChecking() {
    let (updates, driver) = make()
    updates.performPrimaryAction()
    #expect(updates.status == .checking)
    #expect(driver.backgroundChecks == 1)
    #expect(driver.shownUpdates == 0, "a check from the sidebar opens no Sparkle window")

    // A second click while checking does nothing.
    updates.performPrimaryAction()
    #expect(driver.backgroundChecks == 1)
  }

  @Test func manualCheckWithNothingNewerShowsUpToDateThenReturnsToIdle() async throws {
    let (updates, driver) = make(feedback: .milliseconds(50))
    updates.performPrimaryAction()
    updates.handle(.notFound)
    updates.handle(.cycleFinished(failed: false))
    #expect(updates.status == .upToDate)
    for _ in 0..<100 where updates.status != .idle {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(updates.status == .idle)
    #expect(driver.shownUpdates == 0)
  }

  @Test func manualCheckThatFindsAnUpdateShowsIt() {
    let (updates, driver) = make()
    updates.performPrimaryAction()
    updates.handle(.found(version: "2026-12-10.1"))
    #expect(updates.status == .updateAvailable(version: "2026-12-10.1"))
    // The check's end does not clear the waiting update.
    updates.handle(.cycleFinished(failed: false))
    #expect(updates.status == .updateAvailable(version: "2026-12-10.1"))
    #expect(driver.shownUpdates == 0)
  }

  @Test func manualCheckThatFailsShowsUnavailableAndAClickRetries() async throws {
    let (updates, driver) = make(feedback: .milliseconds(50))
    updates.performPrimaryAction()
    updates.handle(.cycleFinished(failed: true))
    #expect(updates.status == .unavailable)
    updates.performPrimaryAction()
    #expect(updates.status == .checking)
    #expect(driver.backgroundChecks == 2)
    // The earlier feedback's reset does not interrupt the new check.
    try await Task.sleep(for: .milliseconds(120))
    #expect(updates.status == .checking)
  }

  @Test func passiveCheckThatFindsAnUpdateOnlyChangesTheState() {
    let (updates, driver) = make()
    updates.handle(.found(version: "2026-12-10.1"))
    #expect(updates.status == .updateAvailable(version: "2026-12-10.1"))
    #expect(driver.shownUpdates == 0, "a scheduled check never opens Sparkle's window")
    #expect(driver.backgroundChecks == 0)
  }

  @Test func passiveChecksWithNothingNewerOrFailingStaySilent() {
    let (updates, _) = make()
    updates.handle(.notFound)
    updates.handle(.cycleFinished(failed: false))
    #expect(updates.status == .idle)
    updates.handle(.cycleFinished(failed: true))
    #expect(updates.status == .idle, "an offline scheduled check shows no warning")
  }

  @Test func clickWithAnUpdateWaitingOpensSparklesUpdateWindow() {
    let (updates, driver) = make()
    updates.handle(.found(version: nil))
    #expect(updates.status == .updateAvailable(version: nil))
    updates.performPrimaryAction()
    #expect(driver.shownUpdates == 1)
    #expect(driver.backgroundChecks == 0)
    #expect(updates.status == .updateAvailable(version: nil))
  }

  @Test func endingTheUpdateSessionClearsTheWaitingUpdate() {
    let (updates, _) = make()
    updates.handle(.found(version: "2026-12-10.1"))
    updates.handle(.sessionEnded)
    #expect(updates.status == .idle)
  }

  @Test func emptyVersionIsTreatedAsUnknown() {
    let (updates, _) = make()
    updates.handle(.found(version: ""))
    #expect(updates.status == .updateAvailable(version: nil))
  }

  @Test func clickWhileSparkleIsBusyBringsItsWindowForward() {
    let (updates, driver) = make()
    driver.canCheck = false
    updates.performPrimaryAction()
    #expect(driver.backgroundChecks == 0)
    #expect(driver.shownUpdates == 1)
    #expect(updates.status == .idle)
  }

  /// QA on #153: a click while Sparkle ran a silent check cancelled the feedback's reset and
  /// left "up to date" (or the warning) showing for good.
  @Test(arguments: [false, true])
  func clickWhileSparkleIsBusyNeverLeavesFeedbackStuck(failed: Bool) async throws {
    let (updates, driver) = make(feedback: .milliseconds(50))
    updates.performPrimaryAction()
    if failed {
      updates.handle(.cycleFinished(failed: true))
    } else {
      updates.handle(.notFound)
    }
    #expect(updates.status == (failed ? .unavailable : .upToDate))

    // A scheduled check starts; Sparkle reports it cannot start another.
    driver.canCheck = false
    updates.performPrimaryAction()
    #expect(updates.status == .idle, "the click clears the earlier feedback at once")
    #expect(driver.shownUpdates == 1)
    #expect(driver.backgroundChecks == 1)

    // Well past the feedback duration, nothing brings it back.
    try await Task.sleep(for: .milliseconds(150))
    #expect(updates.status == .idle)

    // The silent check's answer arrives: it stays silent, and the next click checks again.
    updates.handle(.notFound)
    updates.handle(.cycleFinished(failed: false))
    #expect(updates.status == .idle)
    driver.canCheck = true
    updates.performPrimaryAction()
    #expect(updates.status == .checking)
    #expect(driver.backgroundChecks == 2)
  }

  @Test func sparkleBridgeOptsScheduledChecksIntoGentleReminders() {
    let bridge = SparkleUpdateBridge()
    #expect(bridge.supportsGentleScheduledUpdateReminders)
  }

  @Test func onlyRealErrorsCountAsAFailedCheck() {
    #expect(!SparkleUpdateBridge.isFailure(nil))
    // Sparkle's SUSparkleErrorDomain and SUNoUpdateError, spelled out so the test bundle does
    // not link Sparkle itself.
    let sparkle = "SUSparkleErrorDomain"
    #expect(!SparkleUpdateBridge.isFailure(NSError(domain: sparkle, code: 1001)))
    #expect(SparkleUpdateBridge.isFailure(NSError(domain: sparkle, code: 2001)))
    #expect(SparkleUpdateBridge.isFailure(URLError(.notConnectedToInternet)))
  }
}
