import ApplicationServices
import Foundation

/// The one place the app asks macOS for Accessibility trust.
///
/// The shipping app prompts exactly as before. A Debug QA build (see `AppConfig.isQABuild`), or a
/// Debug launch with `--qa-no-accessibility-prompt`, only checks trust silently and never shows
/// the system "would like to control this Mac" dialog, so hands-on QA cannot interrupt whoever
/// is using the Mac. Features that need Accessibility (event taps, synthetic paste and copy)
/// then stay off quietly unless the process is already trusted.
enum AccessibilityTrust {
  static let noPromptArgument = "--qa-no-accessibility-prompt"

  /// Whether this process may show the Accessibility prompt. Release builds always may.
  static func mayPrompt(isDebugBuild: Bool, isQABuild: Bool, arguments: [String]) -> Bool {
    guard isDebugBuild else { return true }
    return !isQABuild && !arguments.contains(noPromptArgument)
  }

  static let mayPrompt: Bool = {
    // A unit-test host must never raise the system dialog; it only checks trust silently.
    guard !AppConfig.isTestRun else { return false }
    #if DEBUG
    let isDebugBuild = true
    #else
    let isDebugBuild = false
    #endif
    return mayPrompt(
      isDebugBuild: isDebugBuild,
      isQABuild: AppConfig.isQABuild,
      arguments: ProcessInfo.processInfo.arguments
    )
  }()

  /// Returns whether the process is trusted, showing the system prompt first when it is not and
  /// prompting is allowed.
  static func requestIfNeeded() -> Bool {
    guard mayPrompt else { return AXIsProcessTrusted() }
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
  }

  /// Whether synthetic key events may be posted. Unchanged (always) when prompting is allowed;
  /// in no-prompt mode only when already trusted, since posting can raise the same dialog.
  static func canPostSyntheticEvents() -> Bool {
    mayPrompt || AXIsProcessTrusted()
  }
}
