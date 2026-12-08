import Foundation
import Testing
@testable import WonderWhisper

struct SimpleSidebarItemTests {
  @Test func sidebarHoldsTimelineFiltersThenSetUpPages() {
    #expect(SimpleSidebarItem.displayOrder == [
      .history,
      .dictations,
      .commands,
      .meetings,
      .dictation,
      .command,
      .vocabulary
    ])
    #expect(SimpleSidebarItem.displayOrder.map(\.title) == [
      "All", "Dictations", "Commands", "Meetings", "Dictation", "Command", "Vocabulary"
    ])
    #expect(SimpleSidebarItem.Group.allCases.map(\.title) == [nil, "Set up"])
    // Retired or moved pages stay reachable from the header's More menu, not the sidebar.
    #expect(!SimpleSidebarItem.displayOrder.contains(.hermes))
    #expect(!SimpleSidebarItem.displayOrder.contains(.comparison))
  }

  @Test func savedHistorySelectionOpensTheTimeline() {
    #expect(SimpleSidebarItem(rawValue: "history") == .history)
    #expect(SimpleSidebarItem.history.timelineFilter == .all)
    #expect(SimpleSidebarItem.history.pageTitle == "All activity")
    #expect(SimpleSidebarItem.meetings.timelineFilter == .meetings)
    #expect(SimpleSidebarItem.vocabulary.timelineFilter == nil)
  }

  @Test func removedSidebarItemsNoLongerDecode() {
    // Persisted selections for pages that moved into the Settings window fall back to the
    // default instead of crashing or showing an empty detail.
    for raw in ["settings", "codex", "beeper", "microphone", "permissions"] {
      #expect(SimpleSidebarItem(rawValue: raw) == nil)
    }
  }
}
