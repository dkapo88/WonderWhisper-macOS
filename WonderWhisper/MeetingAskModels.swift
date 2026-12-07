import Foundation

/// A note the Ask tab passed to the model and the model said it used.
struct MeetingAskSource: Codable, Equatable, Hashable, Sendable {
  /// The note's file name without `.md`.
  let title: String
  /// Path relative to the vault root, for display and opening.
  let relativePath: String
}

/// One question and its finished answer, kept with the meeting record.
///
/// Only completed answers are stored. Vault excerpts are never stored, only which notes the
/// answer named.
struct MeetingAskTurn: Codable, Identifiable, Equatable, Sendable {
  let id: UUID
  let question: String
  let answer: String
  let askedAt: Date
  let sources: [MeetingAskSource]
  /// Whether the user had "Search my Obsidian notes" on for this question.
  let searchedNotes: Bool

  init(
    id: UUID = UUID(),
    question: String,
    answer: String,
    askedAt: Date = Date(),
    sources: [MeetingAskSource] = [],
    searchedNotes: Bool = false
  ) {
    self.id = id
    self.question = question
    self.answer = answer
    self.askedAt = askedAt
    self.sources = sources
    self.searchedNotes = searchedNotes
  }

  private enum CodingKeys: String, CodingKey {
    case id, question, answer, askedAt, sources, searchedNotes
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    question = try container.decode(String.self, forKey: .question)
    answer = try container.decode(String.self, forKey: .answer)
    askedAt = try container.decode(Date.self, forKey: .askedAt)
    sources = try container.decodeIfPresent([MeetingAskSource].self, forKey: .sources) ?? []
    searchedNotes = try container.decodeIfPresent(Bool.self, forKey: .searchedNotes) ?? false
  }
}

enum MeetingAskPreferences {
  static let searchNotesKey = "meeting.ask.searchNotes"

  /// On unless the user turned it off. Only matters while an Obsidian folder is configured.
  static func searchNotes(defaults: UserDefaults = AppConfig.defaults) -> Bool {
    defaults.object(forKey: searchNotesKey) == nil ? true : defaults.bool(forKey: searchNotesKey)
  }

  static func setSearchNotes(_ value: Bool, defaults: UserDefaults = AppConfig.defaults) {
    defaults.set(value, forKey: searchNotesKey)
  }
}
