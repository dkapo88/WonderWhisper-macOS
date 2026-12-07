import AppKit
import SwiftUI

/// Shared navigation state for the Settings window and the main window, so any surface
/// (a toolbar gear, the menu bar menu) can open Settings on a specific tab or bring the main
/// window back.
@MainActor
final class SettingsRouter: ObservableObject {
  static let shared = SettingsRouter()

  static let mainWindowID = "main"

  @Published var selectedTab: SettingsTab = .general
  @Published var selectedIntegration: SettingsTab.Integration = .codex

  /// Captured from a live SwiftUI environment; used when the app-menu route is unavailable.
  var openSettingsAction: OpenSettingsAction?
  var openWindowAction: OpenWindowAction?
  /// The app's view model, so tooling (offscreen UI renders in the test host) can reach the
  /// live instance instead of building a second one.
  weak var viewModel: DictationViewModel?

  private init() {}

  /// Selects a tab (and optionally an integration) and opens the Settings window.
  func show(_ tab: SettingsTab, integration: SettingsTab.Integration? = nil) {
    selectedTab = tab
    if let integration {
      selectedIntegration = integration
    }
    openSettingsWindow()
  }

  /// Opens the Settings scene. The app menu's own "Settings…" item is the most reliable route
  /// from AppKit code (`showSettingsWindow:` is ignored on macOS 14+), with the SwiftUI
  /// `openSettings` action as a fallback.
  func openSettingsWindow() {
    NSApp.activate()
    if let (menu, index) = Self.menuItemLocation(menuIndex: 0, key: ",") {
      menu.performActionForItem(at: index)
    } else {
      openSettingsAction?()
    }
  }

  /// Brings the main window forward, creating it if it is closed or was never opened. Before
  /// any window has captured `openWindow` (a windowless launch), File → New Window creates it.
  /// - Parameter activate: false when the system is already activating the app (a Dock click).
  func openMainWindow(activate: Bool = true) {
    if activate { NSApp.activate() }
    if let window = NSApp.windows.first(where: Self.isMainWindow) {
      if window.isMiniaturized { window.deminiaturize(nil) }
      window.makeKeyAndOrderFront(nil)
    } else if let openWindowAction {
      openWindowAction(id: Self.mainWindowID)
    } else if let (menu, index) = Self.menuItemLocation(menuIndex: 1, key: "n") {
      menu.performActionForItem(at: index)
    }
  }

  static func isMainWindow(_ window: NSWindow) -> Bool {
    window.identifier?.rawValue.hasPrefix(mainWindowID) == true
  }

  /// The ⌘-`key` item of the main menu's top-level menu at `menuIndex` (0 = app, 1 = File).
  private static func menuItemLocation(menuIndex: Int, key: String) -> (NSMenu, Int)? {
    guard let items = NSApp.mainMenu?.items, items.indices.contains(menuIndex),
          let menu = items[menuIndex].submenu else { return nil }
    guard let index = menu.items.firstIndex(where: {
      $0.keyEquivalent == key && $0.keyEquivalentModifierMask.contains(.command)
    }) else { return nil }
    return (menu, index)
  }
}
