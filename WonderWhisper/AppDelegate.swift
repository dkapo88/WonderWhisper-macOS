import AppKit

/// Owns the view model and everything that must work without a window: the menu bar item,
/// overlays, the updater and settings sync. All of it is built at launch, so a launch that
/// restores no window (the window was closed at the last quit) still has them; before, they
/// were built only when the main window first appeared.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private(set) lazy var vm = DictationViewModel()
  // These controllers subscribe to the view model themselves and are never read again: the
  // delegate only holds them so they live as long as the app.
  // periphery:ignore - only held, to keep the menu bar item alive
  private var menuBar: MenuBarController?
  // periphery:ignore - only held, to keep the recording bar overlay alive
  private var recordingBarOverlay: RecordingBarOverlayController?
  // periphery:ignore - only held, to keep the self-subscribing transcript overlay alive
  private var streamingTranscriptOverlay: StreamingTranscriptOverlay?
  // periphery:ignore - only held, to keep the Beeper reply window controller alive
  private var hermesResponseWindow: HermesResponseWindowController?
  // periphery:ignore - only held, to keep the meeting overlay alive
  private var meetingOverlay: MeetingOverlayWindowController?

  func applicationWillFinishLaunching(_ notification: Notification) {
    // Test host or harness launch: no Dock icon, and the app can never become active, so the
    // focus never leaves whatever the user is working in.
    if AppConfig.runsHeadless { NSApp.setActivationPolicy(.prohibited) }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    SettingsRouter.shared.viewModel = vm
    // Headless: no menu bar item, overlays or panels; nothing that could be ordered on screen.
    guard !AppConfig.runsHeadless else { return }
    menuBar = MenuBarController(viewModel: vm)
    recordingBarOverlay = RecordingBarOverlayController(viewModel: vm)
    // Live transcript overlay for Soniox/xAI streaming. It self-subscribes to the view model
    // (show/hide/updateText), so it works whether or not a window is open.
    streamingTranscriptOverlay = StreamingTranscriptOverlay(viewModel: vm)
    hermesResponseWindow = HermesResponseWindowController(viewModel: vm)
    meetingOverlay = MeetingOverlayWindowController(coordinator: vm.meetingCoordinator)
    // Touch the shared updater so Sparkle starts its scheduled check timer.
    _ = UpdaterController.shared
    // iCloud settings sync (opt-in; inert unless turned on in Settings → General).
    let settingsSync = SettingsSyncService.shared
    settingsSync.onRemoteChangesApplied = { [weak vm] keys in
      vm?.applySyncedSettings(changedKeys: keys)
    }
    settingsSync.start()
    // History and meeting sync is built only when on; Settings builds it when it is turned on.
    vm.startRecordSyncIfEnabled()
  }

  /// A running Funnel must end before the app (and its listener) goes away, or Tailscale
  /// would briefly forward to a free port another program could take. The shutdown always
  /// runs, so a Turn On still under way can't launch Funnel after this check. If a persistent
  /// Funnel route to the port can't be removed in time, the quit stops unless the user chooses
  /// to quit anyway.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let ending = MCPServerController.shared.beginQuitShutdown() else {
      return .terminateNow
    }
    Task { @MainActor in
      let quit = await ending.value || Self.confirmQuitWithFunnelRoute()
      if !quit { MCPServerController.shared.quitWasCancelled() }
      sender.reply(toApplicationShouldTerminate: quit)
    }
    return .terminateLater
  }

  private static func confirmQuitWithFunnelRoute() -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "A Tailscale Funnel route may still point at the MCP server"
    alert.informativeText = "WonderWhisper couldn't remove it, or couldn't confirm in time that "
      + "none is left. While WonderWhisper runs it keeps the port and refuses public requests; "
      + "after it quits, another program could take the port and receive what cloud agents "
      + "send. Check `tailscale funnel status`, or quit anyway."
    alert.addButton(withTitle: "Keep Running")
    alert.addButton(withTitle: "Quit Anyway")
    return alert.runModal() == .alertSecondButtonReturn
  }

  /// Quitting mid-dictation must not leave the speakers lowered, and a public MCP Funnel must
  /// not outlive the server.
  func applicationWillTerminate(_ notification: Notification) {
    SystemAudioController.shared.restoreImmediatelyForQuit()
    MCPServerController.shared.endPublicAccessForQuit()
  }
}
