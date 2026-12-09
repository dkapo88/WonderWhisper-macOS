import Foundation

/// Lets one synthetic click at a time run across the off-screen click suites
/// (`MainHeaderClickTests`, `MCPPublicAccessSettingsClickTests`, `IntegrationsSettingsClickTests`,
/// `UpdateSidebarClickTests`, `PromptDetailsClickTests`).
/// Each click is a mouse-down, a short wait and a mouse-up. Suites run in parallel on the main
/// actor, so without the gate one suite's mouse-down could land between another's down and up,
/// and SwiftUI would drop the first press.
@MainActor
enum SyntheticClickGate {
  private static var isBusy = false

  /// Runs `click` once no other suite is inside one. Every step runs on the main actor, so the
  /// check and the claim cannot be split by another click.
  static func run(_ click: () async -> Void) async {
    while isBusy {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    isBusy = true
    defer { isBusy = false }
    await click()
  }
}
