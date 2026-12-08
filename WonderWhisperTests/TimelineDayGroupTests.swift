import Foundation
import Testing
@testable import WonderWhisper

struct TimelineDayGroupTests {
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? Date()
  }

  private func entry(
    _ text: String,
    at date: Date,
    app: String = "Notes",
    promptID: UUID? = nil
  ) -> HistoryEntry {
    HistoryEntry(
      id: UUID(), date: date, appName: app, bundleID: nil, transcript: text, output: text,
      audioFilename: nil, screenContext: nil, screenContextMethod: nil, screenImageFilename: nil,
      screenImageMimeType: nil, screenImageWidth: nil, screenImageHeight: nil, selectedText: nil,
      activeTextField: nil, llmSystemMessage: nil, llmUserMessage: nil, transcriptionModel: nil,
      llmModel: nil, transcriptionSeconds: nil, llmSeconds: nil, totalSeconds: nil,
      promptID: promptID
    )
  }

  private func meeting(_ title: String, at date: Date) -> MeetingSession {
    MeetingSession(
      title: title, startedAt: date, endedAt: date.addingTimeInterval(1800),
      recordedDuration: 1800, detectedApp: "Zoom", status: .completed
    )
  }

  private func titles(_ groups: [TimelineDayGroup]) -> [[String]] {
    groups.map { group in
      group.items.map { item in
        switch item {
        case .entry(let entry): return entry.transcript
        case .meeting(let session): return session.title
        }
      }
    }
  }

  @Test func itemsGroupByDayNewestFirst() {
    let now = date(2026, 12, 8, 18)
    let items = [
      entry("Latest", at: date(2026, 12, 8, 15)),
      entry("Morning", at: date(2026, 12, 8, 9)),
      entry("Yesterday", at: date(2026, 12, 7, 11)),
      entry("Older", at: date(2026, 12, 1, 9))
    ].map(TimelineItem.entry)
    let groups = TimelineDayGroup.groups(for: items, now: now, calendar: calendar)
    #expect(groups.count == 3)
    #expect(groups.map(\.title).prefix(2) == ["Today", "Yesterday"])
    #expect(titles(groups) == [["Latest", "Morning"], ["Yesterday"], ["Older"]])
  }

  /// The store orders by file modification time, which can interleave recorded days (an older
  /// file touched later). Groups and rows still read newest first by recorded date.
  @Test func interleavedStoreOrderStillReadsNewestFirst() {
    let now = date(2026, 12, 8, 18)
    let items = [
      entry("A", at: date(2026, 12, 7, 9)),
      entry("B", at: date(2026, 12, 8, 10)),
      entry("C", at: date(2026, 12, 7, 16))
    ].map(TimelineItem.entry)
    let groups = TimelineDayGroup.groups(for: items, now: now, calendar: calendar)
    #expect(groups.map(\.title) == ["Today", "Yesterday"])
    #expect(titles(groups) == [["B"], ["C", "A"]])
  }

  /// Reprocessing keeps the entry's ID and stamps the current date, so an older entry moves to
  /// the top of Today under the same ID.
  @Test func reprocessedEntryMovesToTodayUnderTheSameID() {
    let now = date(2026, 12, 8, 18)
    var reprocessed = entry("Old", at: date(2026, 12, 5, 9))
    let today = entry("Today", at: date(2026, 12, 8, 10))
    reprocessed.date = date(2026, 12, 8, 17)
    let groups = TimelineDayGroup.groups(
      for: [reprocessed, today].map(TimelineItem.entry),
      now: now,
      calendar: calendar
    )
    #expect(groups.count == 1)
    #expect(groups[0].title == "Today")
    #expect(groups[0].items.first?.id == reprocessed.id)
  }

  @Test func meetingsInterleaveWithEntriesAndAreCounted() {
    let now = date(2026, 12, 8, 18)
    let items = TimelineItem.items(
      entries: [
        entry("Dictated", at: date(2026, 12, 8, 9)),
        entry("Ran", at: date(2026, 12, 8, 11), promptID: SimplePromptKind.command.promptID)
      ],
      meetings: [meeting("Weekly sync", at: date(2026, 12, 8, 10))],
      filter: .all
    )
    let groups = TimelineDayGroup.groups(for: items, now: now, calendar: calendar)
    #expect(titles(groups) == [["Ran", "Weekly sync", "Dictated"]])
    #expect(groups[0].summary(calendar: calendar).hasSuffix("1 dictation · 1 command · 1 meeting"))
  }

  @Test func filtersSplitDictationsFromCommandsAndLeaveMeetingsToAll() {
    let dictation = entry("Dictated", at: date(2026, 12, 8, 9))
    let command = entry("Ran", at: date(2026, 12, 8, 11), promptID: SimplePromptKind.command.promptID)
    // Entries from before the prompt was recorded count as dictations.
    let legacy = entry("Legacy", at: date(2026, 12, 8, 8))
    let blank = entry("", at: date(2026, 12, 8, 7))
    let meetings = [meeting("Weekly sync", at: date(2026, 12, 8, 10))]
    let entries = [dictation, command, legacy, blank]

    func ids(_ filter: TimelineFilter, search: String = "") -> Set<UUID> {
      Set(TimelineItem.items(entries: entries, meetings: meetings, filter: filter, search: search)
        .map(\.id))
    }
    #expect(ids(.all) == [dictation.id, command.id, legacy.id, meetings[0].id])
    #expect(ids(.dictations) == [dictation.id, legacy.id])
    #expect(ids(.commands) == [command.id])
    #expect(ids(.all, search: "weekly SYNC") == [meetings[0].id])
    #expect(ids(.all, search: "notes ran") == [command.id])
  }

  @Test func entriesSavedBeforePromptIDsDecodeAsDictations() throws {
    let saved = entry("Saved", at: date(2026, 12, 1, 9))
    var json = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any]
    )
    json.removeValue(forKey: "promptID")
    let decoded = try JSONDecoder().decode(
      HistoryEntry.self,
      from: JSONSerialization.data(withJSONObject: json)
    )
    #expect(decoded.promptID == nil)
    #expect(decoded.kind == .dictation)
  }

  @Test func noItemsMakeNoGroups() {
    #expect(TimelineDayGroup.groups(for: [], calendar: calendar).isEmpty)
  }
}
