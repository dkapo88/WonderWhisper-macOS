import AppKit

/// Owns the view model and everything that must work without a window: the menu bar item,
/// overlays, the updater and settings sync. All of it is built at launch, so a login-item or
/// background launch has the menu bar and hotkeys without constructing the main window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private(set) lazy var vm = DictationViewModel()
  private var menuBar: MenuBarController?
  private var waveformOverlay: WaveformOverlayController?
  private var streamingTranscriptOverlay: StreamingTranscriptOverlay?
  private var hermesResponseWindow: HermesResponseWindowController?
  private var meetingOverlay: MeetingOverlayWindowController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    SettingsRouter.shared.viewModel = vm
    menuBar = MenuBarController(viewModel: vm)
    waveformOverlay = WaveformOverlayController(viewModel: vm)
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

    if Self.opensMainWindow(launch: notification) {
      SettingsRouter.shared.openMainWindow()
    }
  }

  /// Dock icon (or `open`) while running: bring the main window back. The overlays count as
  /// visible windows, so `hasVisibleWindows` cannot tell whether it is showing.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    SettingsRouter.shared.openMainWindow(activate: false)
    return false
  }

  /// The main window opens at a normal launch (Finder, Dock, Spotlight), never at a login-item
  /// launch or a background one (`open -g`), which AppKit reports as not a default launch, and
  /// never in the unit-test host.
  static func opensMainWindow(launch notification: Notification) -> Bool {
    guard !AppConfig.isTestRun else { return false }
    let key = NSApplication.launchIsDefaultUserInfoKey
    let isDefault = notification.userInfo?[key] as? Bool ?? true
    let event = NSAppleEventManager.shared().currentAppleEvent
    let loginItem = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
      == OSType(keyAELaunchedAsLogInItem)
    return isDefault && !loginItem
  }
}
