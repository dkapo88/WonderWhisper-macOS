import Foundation

#if DEBUG
/// Debug-only switches for hands-on QA of a QA build (`AppConfig.isQABuild`). They are read
/// only in QA builds and compiled out of Release, so they never change a shipping install.
enum QADefaultsKey {
  /// Rebuild the whole meeting transcript from retained audio when a meeting stops, as after
  /// a failed live stream, so Soniox async recovery can be exercised on demand.
  static let forceFullRecovery = "qa.meetings.forceFullRecovery"
  /// Make Soniox async recovery fail, so the local recovery fallback can be exercised.
  static let failSonioxAsyncRecovery = "qa.meetings.failSonioxAsyncRecovery"
  /// The only app a QA build may paste into; any other frontmost app gets nothing.
  static let insertionTargetBundle = "qa.insertion.targetBundle"
  /// Run a scripted live meeting with test data at launch, without capturing audio, so the
  /// live transcript surfaces can be checked by hand.
  static let simulatedLiveTranscript = "qa.meetings.simulatedLiveTranscript"
  /// How many finished turns the simulated meeting starts with.
  static let simulatedSeedTurns = "qa.meetings.simulatedSeedTurns"
}
#endif
