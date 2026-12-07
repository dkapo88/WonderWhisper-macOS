import Foundation

/// Meetings in the list, grouped by the day they started: "Today", "Yesterday", then the
/// date. Groups and the meetings inside them keep newest first.
struct MeetingDayGroup: Identifiable, Equatable {
  let day: Date
  let title: String
  let sessions: [MeetingSession]

  var id: Date { day }

  static func == (lhs: MeetingDayGroup, rhs: MeetingDayGroup) -> Bool {
    lhs.day == rhs.day && lhs.title == rhs.title && lhs.sessions.map(\.id) == rhs.sessions.map(\.id)
  }

  static func groups(
    for sessions: [MeetingSession],
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> [MeetingDayGroup] {
    let sorted = sessions.sorted { $0.startedAt > $1.startedAt }
    var order: [Date] = []
    var byDay: [Date: [MeetingSession]] = [:]
    for session in sorted {
      let day = calendar.startOfDay(for: session.startedAt)
      if byDay[day] == nil { order.append(day) }
      byDay[day, default: []].append(session)
    }
    return order.map { day in
      MeetingDayGroup(
        day: day,
        title: title(for: day, now: now, calendar: calendar),
        sessions: byDay[day] ?? []
      )
    }
  }

  static func title(for day: Date, now: Date, calendar: Calendar) -> String {
    if calendar.isDate(day, inSameDayAs: now) { return "Today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
       calendar.isDate(day, inSameDayAs: yesterday) {
      return "Yesterday"
    }
    var style = Date.FormatStyle(date: .omitted, time: .omitted)
      .weekday(.wide)
      .day()
      .month(.wide)
    if calendar.component(.year, from: day) != calendar.component(.year, from: now) {
      style = style.year()
    }
    style.calendar = calendar
    style.timeZone = calendar.timeZone
    return day.formatted(style)
  }
}

/// A meeting's length as "42m" or "1h 5m".
enum MeetingDurationText {
  static func text(for duration: TimeInterval) -> String {
    let minutes = max(0, Int(duration / 60))
    if minutes >= 60 {
      return "\(minutes / 60)h \(minutes % 60)m"
    }
    return "\(minutes)m"
  }
}

/// What a finished meeting with notes shows below its header.
enum MeetingContentTab: String, CaseIterable, Identifiable {
  case notes
  case transcript

  var id: String { rawValue }

  var title: String {
    switch self {
    case .notes: return "Notes"
    case .transcript: return "Transcript"
    }
  }
}
