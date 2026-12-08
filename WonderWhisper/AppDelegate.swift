import AppKit

/// Owns the view model and everything that must work without a window: the menu bar item,
/// overlays, the updater and settings sync. All of it is built at launch, so a launch that
/// restores no window (the window was closed at the last quit) still has them; before, they
/// were built only when the main window first appeared.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private(set) lazy var vm = DictationViewModel()
  private var menuBar: MenuBarController?
  private var recordingBarOverlay: RecordingBarOverlayController?
  private var streamingTranscriptOverlay: StreamingTranscriptOverlay?
  private var hermesResponseWindow: HermesResponseWindowController?
  private var meetingOverlay: MeetingOverlayWindowController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    SettingsRouter.shared.viewModel = vm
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
    vm.recordSync.start()
  }
}
