import Foundation
import Testing
@testable import WonderWhisper

struct HistoryDayGroupTests {
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? Date()
  }

  private func entry(_ text: String, at date: Date) -> HistoryEntry {
    HistoryEntry(
      id: UUID(), date: date, appName: "Notes", bundleID: nil, transcript: text, output: text,
      audioFilename: nil, screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
      screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil, selectedText: nil,
      activeTextField: nil, llmSystemMessage: nil, llmUserMessage: nil, transcriptionModel: nil,
      llmModel: nil, transcriptionSeconds: nil, llmSeconds: nil, totalSeconds: nil
    )
  }

  @Test func historyGroupsByDayAndKeepsTheStoreOrder() {
    let now = date(2026, 12, 8, 18)
    let entries = [
      entry("Latest", at: date(2026, 12, 8, 15)),
      entry("Morning", at: date(2026, 12, 8, 9)),
      entry("Yesterday", at: date(2026, 12, 7, 11)),
      entry("Older", at: date(2026, 12, 1, 9))
    ]
    let groups = HistoryDayGroup.groups(for: entries, now: now, calendar: calendar)
    #expect(groups.count == 3)
    #expect(groups.map(\.title).prefix(2) == ["Today", "Yesterday"])
    #expect(groups[0].entries.map(\.transcript) == ["Latest", "Morning"])
    #expect(groups.flatMap(\.entries).map(\.id) == entries.map(\.id))
  }

  @Test func noEntriesMakeNoGroups() {
    #expect(HistoryDayGroup.groups(for: [], calendar: calendar).isEmpty)
  }
}
