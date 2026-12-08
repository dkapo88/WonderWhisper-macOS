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

  @Test func historyGroupsByDayNewestFirst() {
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

  /// The store orders by file modification time, which can interleave recorded days (an older
  /// file touched later). Groups and rows still read newest first by recorded date.
  @Test func interleavedStoreOrderStillReadsNewestFirst() {
    let now = date(2026, 12, 8, 18)
    let olderYesterday = entry("A", at: date(2026, 12, 7, 9))
    let today = entry("B", at: date(2026, 12, 8, 10))
    let laterYesterday = entry("C", at: date(2026, 12, 7, 16))
    let groups = HistoryDayGroup.groups(
      for: [olderYesterday, today, laterYesterday],
      now: now,
      calendar: calendar
    )
    #expect(groups.map(\.title) == ["Today", "Yesterday"])
    #expect(groups.flatMap(\.entries).map(\.transcript) == ["B", "C", "A"])
  }

  /// Reprocessing keeps the entry's ID and stamps the current date, so a selected older entry
  /// moves to the top of Today under the same ID the list selection holds.
  @Test func reprocessedEntryMovesToTodayUnderTheSameID() {
    let now = date(2026, 12, 8, 18)
    var reprocessed = entry("Old", at: date(2026, 12, 5, 9))
    let today = entry("Today", at: date(2026, 12, 8, 10))
    reprocessed.date = date(2026, 12, 8, 17)
    let groups = HistoryDayGroup.groups(for: [reprocessed, today], now: now, calendar: calendar)
    #expect(groups.count == 1)
    #expect(groups[0].title == "Today")
    #expect(groups[0].entries.first?.id == reprocessed.id)
  }

  @Test func noEntriesMakeNoGroups() {
    #expect(HistoryDayGroup.groups(for: [], calendar: calendar).isEmpty)
  }
}
