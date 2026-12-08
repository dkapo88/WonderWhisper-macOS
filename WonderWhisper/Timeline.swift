import Foundation

/// Which items a Timeline page shows: everything, or only dictations, commands or meetings.
enum TimelineFilter: String, CaseIterable {
  case all
  case dictations
  case commands
  case meetings

  func includes(_ entry: HistoryEntry) -> Bool {
    switch self {
    case .all: return true
    case .dictations: return entry.kind == .dictation
    case .commands: return entry.kind == .command
    case .meetings: return false
    }
  }

  var includesMeetings: Bool { self == .all || self == .meetings }
}

/// One row of the Timeline: a dictation or command from history, or a meeting.
enum TimelineItem: Identifiable {
  case entry(HistoryEntry)
  case meeting(MeetingSession)

  var id: UUID {
    switch self {
    case .entry(let entry): return entry.id
    case .meeting(let session): return session.id
    }
  }

  var date: Date {
    switch self {
    case .entry(let entry): return entry.date
    case .meeting(let session): return session.startedAt
    }
  }

  /// The items a page shows: entries with no text are left out, and a search keeps items
  /// whose text, app or title contains every word.
  static func items(
    entries: [HistoryEntry],
    meetings: [MeetingSession],
    filter: TimelineFilter,
    search: String = ""
  ) -> [TimelineItem] {
    let words = search.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    func matches(_ fields: [String?]) -> Bool {
      guard !words.isEmpty else { return true }
      let haystack = fields.compactMap { $0?.lowercased() }.joined(separator: " ")
      return words.allSatisfy { haystack.contains($0) }
    }
    let rows = entries
      .filter { filter.includes($0) && !$0.isBlank }
      .filter { matches([$0.output, $0.transcript, $0.appName]) }
      .map(TimelineItem.entry)
    let meetingRows = filter.includesMeetings
      ? meetings
        .filter { matches([$0.title, $0.notesMarkdown, $0.detectedApp]) }
        .map(TimelineItem.meeting)
      : []
    return rows + meetingRows
  }
}

extension HistoryEntry {
  /// Nothing was captured: no output and no transcript.
  var isBlank: Bool {
    output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// What the entry produced: the output, or the transcript when nothing was processed.
  var displayText: String {
    output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? transcript : output
  }

  /// The text as one paragraph: line breaks (and blank lines between paragraphs) become spaces.
  var previewText: String {
    displayText
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}

/// Timeline items grouped by the day they happened, titled like the meetings list ("Today",
/// "Yesterday", then the date). Newest first by recorded date: the history store orders by
/// file modification time, which can interleave days.
struct TimelineDayGroup: Identifiable {
  let day: Date
  let title: String
  let items: [TimelineItem]

  var id: Date { day }

  /// "Tuesday 8 December · 14 dictations · 1 meeting": the date, then what the day holds.
  func summary(calendar: Calendar = .current) -> String {
    var style = Date.FormatStyle(date: .omitted, time: .omitted).weekday(.wide).day().month(.wide)
    style.calendar = calendar
    style.timeZone = calendar.timeZone
    // Older days are titled with the date already; Today and Yesterday add it here.
    let date = day.formatted(style)
    var parts = date == title ? [] : [date]
    var dictations = 0
    var commands = 0
    var meetings = 0
    for item in items {
      switch item {
      case .entry(let entry) where entry.kind == .command: commands += 1
      case .entry: dictations += 1
      case .meeting: meetings += 1
      }
    }
    if dictations > 0 { parts.append(Self.count(dictations, "dictation")) }
    if commands > 0 { parts.append(Self.count(commands, "command")) }
    if meetings > 0 { parts.append(Self.count(meetings, "meeting")) }
    return parts.joined(separator: " · ")
  }

  private static func count(_ value: Int, _ noun: String) -> String {
    "\(value) \(noun)\(value == 1 ? "" : "s")"
  }

  static func groups(
    for items: [TimelineItem],
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> [TimelineDayGroup] {
    var order: [Date] = []
    var byDay: [Date: [TimelineItem]] = [:]
    for item in items.sorted(by: { $0.date > $1.date }) {
      let day = calendar.startOfDay(for: item.date)
      if byDay[day] == nil { order.append(day) }
      byDay[day, default: []].append(item)
    }
    return order.map { day in
      TimelineDayGroup(
        day: day,
        title: MeetingDayGroup.title(for: day, now: now, calendar: calendar),
        items: byDay[day] ?? []
      )
    }
  }
}
