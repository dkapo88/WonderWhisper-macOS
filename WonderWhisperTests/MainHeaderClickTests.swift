import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WonderWhisper

/// Clicks the main window header the way AppKit delivers a click: hit-testing at the centre of
/// each control, then a synthetic mouse-down and mouse-up sent to the hosting window (never the
/// system event stream). Windows are borderless, far off every display and never key, and the
/// app never activates.
///
/// The real window has a hidden title bar with a unified toolbar, which gives its content a
/// 52 pt top safe area that a borderless window lacks, so the stage adds it. With it, a page's
/// scroll view grows up under the header; the header must still take the clicks (#145).
@MainActor
@Suite(.serialized)
struct MainHeaderClickTests {
  private static let titleBarInset = MainHeader.Layout.height
  /// The main window's default and minimum sizes.
  private static let sizes: [CGSize] = [
    CGSize(width: 1100, height: 720), CGSize(width: 780, height: 500)
  ]

  // MARK: - The header on its own

  @Test func headerControlsTakeClicksAndFire() async throws {
    let state = HeaderState()
    let meetings = try await loadedMeetings()
    let stage = Stage(HeaderHarness(state: state, meetings: meetings),
                      size: CGSize(width: 900, height: MainHeader.Layout.height), inset: 0)
    defer { stage.close() }
    await stage.settle()

    let more = try #require(stage.moreButton)
    #expect(stage.hitLands(on: more, at: more.centre))
    try await expectSearchOpensClearsAndCloses(stage, isOpen: { state.isSearching },
                                               setQuery: { state.search = $0 },
                                               query: { state.search })

    #expect(!stage.hitIsUnderPage(stage.startMeetingCentre))
    await stage.click(stage.startMeetingCentre)
    #expect(state.meetingStarts == 1)

    let menu = try #require(stage.populatedMenu(of: more))
    let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    #expect(titles == ["Compare Models", "Detect Meetings Automatically",
                       "Meeting Settings\u{2026}", "Settings\u{2026}"])
    // Each entry is live. Only Compare Models is fired: the others open Settings or change
    // meeting detection.
    let entries = menu.items.filter { !$0.isSeparatorItem }
    #expect(entries.allSatisfy { $0.isEnabled && $0.action != nil })
    let compare = try #require(menu.items.firstIndex { $0.title == "Compare Models" })
    menu.performActionForItem(at: compare)
    #expect(state.selected == .comparison)
  }

  // MARK: - The real main window

  @Test(arguments: sizes)
  func mainWindowHeaderTakesClicksOverTheTimeline(size: CGSize) async throws {
    let vm = try await liveViewModel()
    let seeded = try await seedHistory(into: vm.history)
    let original = vm.simpleSidebarSelection
    defer {
      vm.simpleSidebarSelection = original
      seeded.forEach(vm.history.delete(entry:))
    }
    vm.simpleSidebarSelection = .history
    var meetingStarts = 0
    let stage = Stage(
      ContentView(vm: vm).environment(\.startMeeting) { _ in meetingStarts += 1 },
      size: size,
      inset: Self.titleBarInset
    )
    defer { stage.close() }
    await stage.settle()
    #expect(stage.pageScrollView != nil, "the Timeline should be a scroll view under the header")

    let more = try #require(stage.moreButton)
    #expect(stage.hitLands(on: more, at: more.centre))
    #expect(!stage.hitIsUnderPage(stage.searchIconCentre))
    #expect(!stage.hitIsUnderPage(stage.startMeetingCentre))
    try await expectSearchOpensClearsAndCloses(stage, isOpen: { stage.searchField != nil },
                                               setQuery: { _ in }, query: { "" })
    await stage.click(stage.startMeetingCentre)
    #expect(meetingStarts == 1)

    // More › Compare Models opens Compare, whose page scrolls under the header too.
    let menu = try #require(stage.populatedMenu(of: more))
    let compare = try #require(menu.items.firstIndex { $0.title == "Compare Models" })
    menu.performActionForItem(at: compare)
    await stage.settle()
    #expect(vm.simpleSidebarSelection == .comparison)
    #expect(stage.searchField == nil && stage.pageScrollView != nil)
    let compareMore = try #require(stage.moreButton)
    #expect(stage.hitLands(on: compareMore, at: compareMore.centre))
    #expect(!stage.hitIsUnderPage(stage.startMeetingCentre))
    await stage.click(stage.startMeetingCentre)
    #expect(meetingStarts == 2)
  }

  /// A Timeline entry's Compare Models opens Compare with Back; the header and Back both work.
  @Test func compareOpenedFromAnEntryKeepsHeaderAndBack() async throws {
    let vm = try await liveViewModel()
    let seeded = try await seedHistory(into: vm.history)
    let original = vm.simpleSidebarSelection
    defer {
      vm.simpleSidebarSelection = original
      seeded.forEach(vm.history.delete(entry:))
    }
    vm.simpleSidebarSelection = .history
    var meetingStarts = 0
    let stage = Stage(
      ContentView(vm: vm).environment(\.startMeeting) { _ in meetingStarts += 1 },
      size: Self.sizes[0],
      inset: Self.titleBarInset
    )
    defer { stage.close() }
    await stage.settle()

    // The newest entry is open; its menu holds Compare Models.
    let entryMenu = try #require(
      stage.views(NSPopUpButton.self).compactMap(stage.populatedMenu(of:)).first { menu in
        menu.items.contains { $0.title.hasPrefix("Compare Models") }
      }
    )
    let compare = try #require(entryMenu.items.firstIndex { $0.title.hasPrefix("Compare Models") })
    entryMenu.performActionForItem(at: compare)
    await stage.settle()
    #expect(vm.simpleSidebarSelection == .comparison)

    let more = try #require(stage.moreButton)
    #expect(stage.hitLands(on: more, at: more.centre))
    #expect(!stage.hitIsUnderPage(stage.startMeetingCentre))
    await stage.click(stage.startMeetingCentre)
    #expect(meetingStarts == 1)

    // Back sits at the top of the page, below the header: click along its row until it fires.
    let column = try #require(stage.pageScrollView).frameInWindow
    let backRow = stage.height - Self.titleBarInset - 22 - 8
    var x = column.minX + 8
    while x < column.midX && vm.simpleSidebarSelection == .comparison {
      await stage.click(CGPoint(x: x, y: backRow))
      x += 12
    }
    #expect(vm.simpleSidebarSelection == .history)
    #expect(stage.searchField == nil)
    #expect(!stage.hitIsUnderPage(stage.searchIconCentre))
  }

  // MARK: - Captures (opt-in)

  private static let renderDirectory = ProcessInfo.processInfo.environment["WW_RENDER_DIR"]

  /// The Timeline under the header, at the top and scrolled, in both appearances:
  /// `TEST_RUNNER_WW_RENDER_DIR=/path ... -only-testing:WonderWhisperTests/MainHeaderClickTests/`
  /// `renderHeaderOverScrolledTimeline()`. Off-screen captures do not draw the system blur.
  @Test(.enabled(if: renderDirectory != nil))
  func renderHeaderOverScrolledTimeline() async throws {
    let directory = try #require(Self.renderDirectory)
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let vm = try await liveViewModel()
    let seeded = try await seedHistory(into: vm.history)
    let original = vm.simpleSidebarSelection
    defer {
      vm.simpleSidebarSelection = original
      seeded.forEach(vm.history.delete(entry:))
    }
    vm.simpleSidebarSelection = .history
    for scheme in [ColorScheme.dark, .light] {
      let stage = Stage(ContentView(vm: vm).preferredColorScheme(scheme), size: Self.sizes[0],
                        inset: Self.titleBarInset)
      stage.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      await stage.settle(seconds: 1.2)
      let name = scheme == .dark ? "dark" : "light"
      try stage.capture(to: directory, name: "header-top-\(name)")
      if let scroll = stage.pageScrollView {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + 150))
        scroll.reflectScrolledClipView(clip)
        await stage.settle(seconds: 0.8)
      }
      try stage.capture(to: directory, name: "header-scrolled-\(name)")
      stage.close()
    }
  }

  // MARK: - Shared steps

  /// Search opens by click and by ⌘F, and its close button and Escape each clear and close it.
  private func expectSearchOpensClearsAndCloses(
    _ stage: Stage,
    isOpen: () -> Bool,
    setQuery: (String) -> Void,
    query: () -> String
  ) async throws {
    await stage.click(stage.searchIconCentre)
    #expect(isOpen(), "clicking the search icon opens search")
    let field = try #require(stage.searchField)
    #expect(stage.hitLands(on: field, at: field.centre), "the open field takes clicks")
    setQuery("court")
    await stage.settle()
    let close = CGPoint(x: field.frameInWindow.maxX - 3 - 9, y: field.centre.y)
    #expect(!stage.hitIsUnderPage(close))
    await stage.click(close)
    #expect(!isOpen(), "the close button closes search")
    #expect(query().isEmpty, "closing clears the query")

    stage.press("f", keyCode: 3, modifiers: .command)
    #expect(isOpen(), "⌘F opens search")
    setQuery("court")
    stage.press("\u{1B}", keyCode: 53, modifiers: [])
    #expect(!isOpen(), "Escape closes search")
    #expect(query().isEmpty)
  }

  private func loadedMeetings() async throws -> MeetingCoordinator {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("WWHeaderMeetings-\(UUID().uuidString)", isDirectory: true)
    let meetings = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    for _ in 0..<50 where meetings.isLoadingSessions {
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    #expect(!meetings.isLoadingSessions)
    return meetings
  }

  private func liveViewModel() async throws -> DictationViewModel {
    for _ in 0..<50 {
      if let vm = SettingsRouter.shared.viewModel { return vm }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return try #require(SettingsRouter.shared.viewModel)
  }

  /// Enough made-up entries in the test host's scratch history for the Timeline to scroll.
  private func seedHistory(into history: HistoryStore) async throws -> [HistoryEntry] {
    let directory = AppStoragePaths.appSupportRoot()
      .appendingPathComponent("History/entries", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let now = Date()
    let entries = (0..<24).map { index in
      HistoryEntry(
        id: UUID(), date: now.addingTimeInterval(-Double(index) * 2_400), appName: "Notes",
        bundleID: "com.apple.Notes", transcript: "book the court for thursday \(index)",
        output: "Book the court for Thursday at 7pm, doubles (\(index)).", audioFilename: nil,
        screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
        screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil,
        selectedText: nil, activeTextField: nil, llmSystemMessage: nil, llmUserMessage: nil,
        transcriptionModel: "parakeet-unified", llmModel: nil, transcriptionSeconds: 0.4,
        llmSeconds: nil, totalSeconds: 0.6, promptID: SimplePromptKind.dictation.promptID
      )
    }
    for entry in entries {
      let url = directory.appendingPathComponent("\(entry.id).json")
      try JSONEncoder().encode(entry).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: entry.date], ofItemAtPath: url.path)
    }
    history.refresh()
    let ids = Set(entries.map(\.id))
    for _ in 0..<50 where history.displayEntries.filter({ ids.contains($0.id) }).count < 10 {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    return entries
  }
}

// MARK: - Stage

/// A borderless window far off every display, never key, with the main window's top safe area.
@MainActor
private final class Stage {
  let window: NSWindow
  let host: NSView
  var height: CGFloat { host.bounds.height }

  init(_ view: some View, size: CGSize, inset: CGFloat) {
    window = NSWindow(
      contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.alphaValue = 0.01
    let host = NSHostingView(rootView: AnyView(view))
    host.frame = NSRect(origin: .zero, size: size)
    host.additionalSafeAreaInsets = NSEdgeInsets(top: inset, left: 0, bottom: 0, right: 0)
    window.contentView = host
    self.host = host
    window.orderFrontRegardless()
  }

  func close() {
    window.orderOut(nil)
    window.close()
  }

  func settle(seconds: Double = 0.4) async {
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    host.layoutSubtreeIfNeeded()
  }

  // MARK: Controls

  /// The header row: the top 52 pt of the window.
  private var headerMidY: CGFloat { height - MainHeader.Layout.height / 2 }

  /// The More menu: the only pop-up button in the header row.
  var moreButton: NSPopUpButton? {
    views(NSPopUpButton.self).first { $0.frameInWindow.midY > height - MainHeader.Layout.height }
  }

  /// The open search field, if any.
  var searchField: NSTextField? {
    views(NSTextField.self).first {
      $0.isEditable && $0.frameInWindow.midY > height - MainHeader.Layout.height
    }
  }

  /// The search icon is the 28 pt button 6 pt before More.
  var searchIconCentre: CGPoint {
    CGPoint(x: (moreButton?.frameInWindow.minX ?? 0) - 6 - 14, y: headerMidY)
  }

  /// Start Meeting fills the row from just after More to the 20 pt trailing margin.
  var startMeetingCentre: CGPoint {
    let start = (moreButton?.frameInWindow.maxX ?? 0) + 6 + DesignTokens.Spacing.xxSmall
    return CGPoint(x: (start + host.bounds.width - 20) / 2, y: headerMidY)
  }

  /// The page's scroll view (not the sidebar's list).
  var pageScrollView: NSScrollView? {
    views(NSScrollView.self)
      .filter { $0.frameInWindow.width > 400 }
      .max { $0.frameInWindow.height < $1.frameInWindow.height }
  }

  func views<T: NSView>(_ type: T.Type) -> [T] {
    var found: [T] = []
    func walk(_ view: NSView) {
      if let match = view as? T, !view.isHiddenOrHasHiddenAncestor { found.append(match) }
      view.subviews.forEach(walk)
    }
    walk(host)
    return found
  }

  /// A pop-up's menu with its items built, as AppKit asks for them just before it opens, without
  /// opening it (an open menu would show on a display).
  func populatedMenu(of popup: NSPopUpButton) -> NSMenu? {
    guard let menu = popup.menu else { return nil }
    // SwiftUI fills the menu when the pop-up's cell says it will show it, as AppKit does just
    // before a menu opens; nothing is shown here.
    let willShow = NSSelectorFromString("popUpButtonCell:willShowMenu:")
    if let delegate = menu.delegate as? NSObject, delegate.responds(to: willShow) {
      delegate.perform(willShow, with: popup.cell, with: menu)
    }
    if menu.items.isEmpty { Issue.record("The pop-up's menu has no items") }
    return menu
  }

  // MARK: Hit testing and events

  /// The view AppKit sends a click at this window point to.
  func hitView(at point: CGPoint) -> NSView? {
    let frameView = window.contentView?.superview ?? host
    return frameView.hitTest(frameView.convert(point, from: nil))
  }

  func hitLands(on control: NSView, at point: CGPoint) -> Bool {
    guard let hit = hitView(at: point) else { return false }
    return hit === control || hit.isDescendant(of: control)
  }

  /// Whether a click here goes to a page's scroll view instead of the header.
  func hitIsUnderPage(_ point: CGPoint) -> Bool {
    var view = hitView(at: point)
    while let current = view {
      if current is NSScrollView { return true }
      view = current.superview
    }
    return false
  }

  func click(_ point: CGPoint) async {
    await SyntheticClickGate.run {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
        ) else { continue }
        window.sendEvent(event)
        await settle(seconds: 0.15)
      }
      await settle()
    }
  }

  /// A key press as the app would route it: key equivalents first, then the first responder.
  func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
    guard let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: modifiers,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: characters, charactersIgnoringModifiers: characters,
      isARepeat: false, keyCode: keyCode
    ) else { return }
    if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    host.layoutSubtreeIfNeeded()
  }

  func capture(to directory: String, name: String) throws {
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    host.cacheDisplay(in: host.bounds, to: rep)
    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
    try rep.representation(using: .png, properties: [:])?.write(to: url)
  }
}

private extension NSView {
  var frameInWindow: CGRect { convert(bounds, to: nil) }
  var centre: CGPoint { CGPoint(x: frameInWindow.midX, y: frameInWindow.midY) }
}

// MARK: - Header harness

@MainActor
private final class HeaderState: ObservableObject {
  @Published var search = ""
  @Published var isSearching = false
  var selected: SimpleSidebarItem?
  var meetingStarts = 0
}

private struct HeaderHarness: View {
  @ObservedObject var state: HeaderState
  let meetings: MeetingCoordinator

  var body: some View {
    MainHeader(
      page: .history,
      meetings: meetings,
      search: $state.search,
      isSearching: $state.isSearching,
      onSelect: { state.selected = $0 }
    )
    .environment(\.startMeeting) { _ in state.meetingStarts += 1 }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }
}
