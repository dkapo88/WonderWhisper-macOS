import Foundation
import Testing
@testable import WonderWhisper

struct MeetingDayGroupTests {
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? Date()
  }

  @Test func earlierYearsIncludeTheYear() {
    let now = date(2026, 12, 7, 18)
    let title = MeetingDayGroup.title(for: date(2025, 3, 2, 0), now: now, calendar: calendar)
    #expect(title.contains("2025"))
    let thisYear = MeetingDayGroup.title(for: date(2026, 3, 2, 0), now: now, calendar: calendar)
    #expect(!thisYear.contains("2026"))
  }

  @Test func durationReadsInMinutesThenHours() {
    #expect(MeetingDurationText.text(for: 0) == "0m")
    #expect(MeetingDurationText.text(for: 42 * 60 + 30) == "42m")
    #expect(MeetingDurationText.text(for: 65 * 60) == "1h 5m")
  }

  @MainActor
  @Test func aNewCoordinatorsStatusCountsAsIdle() {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("WWMeetingIdle-\(UUID().uuidString)", isDirectory: true)
    let coordinator = MeetingCoordinator(store: MeetingSessionStore(rootDirectory: root))
    #expect(TimelinePage.idleMeetingStatuses.contains(coordinator.statusMessage))
  }
}
