import AppKit
import Foundation
import Testing
@testable import WonderWhisper

/// The menu bar builds its menu once at launch (not once per subscription), dictation start and
/// stop only retint the icon, and the Input Device submenu is filled only when it opens. The
/// status item is a stand-in, so nothing appears in the real menu bar.
@Suite(.serialized)
@MainActor
struct MenuBarControllerLaunchTests {
  @MainActor
  final class StandInStatusItem: MenuBarStatusItemHosting {
    let button: NSStatusBarButton? = nil
    var menu: NSMenu?
  }

  /// Lets the main-queue hops of the Combine subscriptions run.
  private func drainMainQueue() async throws {
    for _ in 0..<5 {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  private func makeController() async throws
    -> (MenuBarController, StandInStatusItem, DictationViewModel) {
    let vm = DictationViewModel()
    // Meeting history finishing its load is a real menu change (it enables Start Meeting);
    // wait for it so the count below is about the launch build alone.
    for _ in 0..<500 where vm.meetingCoordinator.isLoadingSessions {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try await drainMainQueue()
    let item = StandInStatusItem()
    let controller = MenuBarController(viewModel: vm, statusItem: item)
    try await drainMainQueue()
    return (controller, item, vm)
  }

  @Test func launchBuildsTheMenuOnce() async throws {
    let (controller, item, _) = try await makeController()
    #expect(controller.menuBuildCount == 1)
    #expect(controller.statusIconUpdateCount == 1)
    #expect(item.menu != nil)
  }

  @Test func recordingToggleUpdatesOnlyTheStatusIcon() async throws {
    let (controller, _, vm) = try await makeController()
    let builds = controller.menuBuildCount
    let icons = controller.statusIconUpdateCount

    vm.isRecording = true
    try await drainMainQueue()
    vm.isRecording = false
    try await drainMainQueue()

    #expect(controller.menuBuildCount == builds)
    #expect(controller.statusIconUpdateCount == icons + 2)
  }

  @Test func inputDeviceSubmenuIsFilledOnlyWhenItOpens() async throws {
    let (controller, item, _) = try await makeController()
    let menu = try #require(item.menu)
    let inputItem = try #require(menu.items.first { $0.title == "Input Device" })
    let submenu = try #require(inputItem.submenu)
    #expect(submenu.items.isEmpty)
    #expect(submenu.delegate === controller)

    controller.menuNeedsUpdate(submenu)

    #expect(submenu.items.first?.title == "System Default")
    // Opening it again rebuilds the list rather than appending to it.
    let count = submenu.items.count
    controller.menuNeedsUpdate(submenu)
    #expect(submenu.items.count == count)
  }
}
