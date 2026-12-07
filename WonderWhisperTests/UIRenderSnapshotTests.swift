import AppKit
import Foundation
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import WonderWhisper

/// Renders the main screens offscreen to PNG for visual review, once per appearance. Opt-in: runs
/// only when `WW_RENDER_DIR` is set, e.g.
/// `TEST_RUNNER_WW_RENDER_DIR=/path xcodebuild test -only-testing:WonderWhisperTests/UIRenderSnapshotTests`.
/// `WW_RENDER_APPEARANCES` picks the appearances (`dark`, `light` or `dark,light`, the default);
/// each image name ends in `-dark` or `-light`.
@MainActor
struct UIRenderSnapshotTests {
  private static let outputDirectory = ProcessInfo.processInfo.environment["WW_RENDER_DIR"]
  private static let appearances: [ColorScheme] = {
    let raw = ProcessInfo.processInfo.environment["WW_RENDER_APPEARANCES"] ?? "dark,light"
    let schemes = raw.split(separator: ",").compactMap { name -> ColorScheme? in
      switch name.trimmingCharacters(in: .whitespaces) {
      case "dark": return .dark
      case "light": return .light
      default: return nil
      }
    }
    return schemes.isEmpty ? [.dark, .light] : schemes
  }()

  @Test(.enabled(if: outputDirectory != nil))
  func renderScreens() async throws {
    let directory = try #require(Self.outputDirectory)
    try FileManager.default.createDirectory(
      atPath: directory,
      withIntermediateDirectories: true
    )
    let vm = try await liveViewModel()

    // Taller than the real window so each pane renders top to bottom in one image.
    let settingsSize = CGSize(
      width: DesignTokens.Width.settingsWindow - DesignTokens.Width.settingsSidebar,
      height: 1500
    )
    let router = SettingsRouter.shared
    let panes: [(String, AnyView)] = [
      ("settings-1-general", AnyView(GeneralSettingsPane(vm: vm))),
      ("settings-2-transcription", AnyView(TranscriptionSettingsPane(vm: vm))),
      ("settings-3-models", AnyView(ModelsSettingsPane(vm: vm))),
      ("settings-4-audio", AnyView(AudioSettingsPane(vm: vm))),
      ("settings-5-meetings", AnyView(MeetingSettingsPane(
        coordinator: vm.meetingCoordinator,
        favoriteModels: vm.favoriteOpenRouterModels
      ))),
      ("settings-6-shortcuts", AnyView(ShortcutsSettingsPane(vm: vm))),
      ("settings-8-permissions", AnyView(PermissionsView()))
    ]
    // The whole Settings window, chrome and sidebar included, at its real size.
    let tabs = SettingsTab.allCases
    let originalTab = router.selectedTab
    for tab in tabs {
      router.selectedTab = tab
      try await render(
        AnyView(SettingsRootView(vm: vm)),
        size: CGSize(
          width: DesignTokens.Width.settingsWindow,
          height: DesignTokens.Width.settingsWindowHeight
        ),
        to: directory,
        name: "settings-window-\(tab.rawValue)",
        includeTitlebar: true,
        composited: true
      )
    }
    router.selectedTab = originalTab

    for (name, view) in panes {
      try await render(view, size: settingsSize, to: directory, name: name)
    }
    for integration in SettingsTab.Integration.allCases {
      router.selectedIntegration = integration
      try await render(
        AnyView(IntegrationsSettingsPane(vm: vm, router: router)),
        size: settingsSize,
        to: directory,
        name: "settings-7-integrations-\(integration.rawValue)"
      )
    }

    let mainSize = CGSize(width: 1100, height: 886)
    let original = vm.simpleSidebarSelection
    for item in SimpleSidebarItem.displayOrder {
      vm.simpleSidebarSelection = item
      try await render(
        AnyView(ContentView(vm: vm)),
        size: mainSize,
        to: directory,
        name: "main-\(SimpleSidebarItem.displayOrder.firstIndex(of: item) ?? 0)-\(item.rawValue)",
        includeTitlebar: true,
        composited: true
      )
    }
    vm.simpleSidebarSelection = original

    // The real sidebar is vibrant and can't be cached offscreen; render its content on a
    // plain background instead.
    try await render(
      AnyView(
        MainSidebarList(selection: .constant(.meetings))
          .scrollContentBackground(.hidden)
          .background(Color(nsColor: .underPageBackgroundColor))
      ),
      size: CGSize(width: 220, height: 420),
      to: directory,
      name: "main-sidebar"
    )
    try await render(
      AnyView(OpenRouterModelBrowserView(vm: vm)),
      size: CGSize(width: 700, height: 600),
      to: directory,
      name: "sheet-model-browser"
    )
    try await render(
      AnyView(SimpleHistoryView(vm: vm)),
      size: CGSize(width: 860, height: 700),
      to: directory,
      name: "content-history"
    )
  }

  private func liveViewModel() async throws -> DictationViewModel {
    for _ in 0..<50 {
      if let vm = SettingsRouter.shared.viewModel { return vm }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return try #require(SettingsRouter.shared.viewModel)
  }

  private func render(
    _ view: AnyView,
    size: CGSize,
    to directory: String,
    name: String,
    includeTitlebar: Bool = false,
    composited: Bool = false
  ) async throws {
    for scheme in Self.appearances {
      try await render(
        view,
        size: size,
        to: directory,
        name: "\(name)-\(scheme == .dark ? "dark" : "light")",
        includeTitlebar: includeTitlebar,
        composited: composited,
        scheme: scheme
      )
    }
  }

  private func render(
    _ view: AnyView,
    size: CGSize,
    to directory: String,
    name: String,
    includeTitlebar: Bool,
    composited: Bool,
    scheme: ColorScheme
  ) async throws {
    let styleMask: NSWindow.StyleMask = includeTitlebar
      ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
      : [.borderless]
    let window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: styleMask,
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    let host = NSHostingView(rootView: view.preferredColorScheme(scheme))
    host.frame = NSRect(origin: .zero, size: size)
    if includeTitlebar {
      let controller = NSHostingController(rootView: view.preferredColorScheme(scheme))
      window.contentViewController = controller
      window.setContentSize(size)
    } else {
      window.contentView = host
    }
    // A composited capture reads the window server's image, which is the only way materials
    // such as the vibrant sidebar render. It needs screen capture access already granted (it
    // never asks) and keeps the window off every display; otherwise the view is drawn directly.
    let usesWindowServer = composited && CGPreflightScreenCaptureAccess()
    window.orderFrontRegardless()
    window.alphaValue = usesWindowServer ? 1 : 0.01
    try await Task.sleep(nanoseconds: includeTitlebar ? 2_500_000_000 : 1_200_000_000)

    if usesWindowServer, let image = try await windowServerImage(of: window) {
      window.orderOut(nil)
      window.close()
      let rep = NSBitmapImageRep(cgImage: image)
      let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
      try rep.representation(using: .png, properties: [:])?.write(to: url)
      return
    }

    guard let target = includeTitlebar ? window.contentView?.superview : window.contentView else {
      return
    }
    target.layoutSubtreeIfNeeded()
    guard let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
    target.cacheDisplay(in: target.bounds, to: rep)
    window.orderOut(nil)
    window.close()
    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
    try rep.representation(using: .png, properties: [:])?.write(to: url)
  }

  private func windowServerImage(of window: NSWindow) async throws -> CGImage? {
    let content = try await SCShareableContent.excludingDesktopWindows(
      false,
      onScreenWindowsOnly: false
    )
    guard let scWindow = content.windows.first(where: {
      $0.windowID == CGWindowID(window.windowNumber)
    }) else { return nil }
    let filter = SCContentFilter(desktopIndependentWindow: scWindow)
    let configuration = SCStreamConfiguration()
    let scale = window.backingScaleFactor
    configuration.width = Int(scWindow.frame.width * scale)
    configuration.height = Int(scWindow.frame.height * scale)
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    return try await SCScreenshotManager.captureImage(
      contentFilter: filter,
      configuration: configuration
    )
  }
}
