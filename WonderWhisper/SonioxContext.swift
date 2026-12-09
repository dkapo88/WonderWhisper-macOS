import Foundation

/// The `context` object of a Soniox V6 start message: a few short `general` facts and the
/// `terms` to spell the user's way. Soniox rejects a context over about 10,000 characters,
/// so `jsonObject` always fits `maximumCharacters`, measured as compact JSON.
struct SonioxContext: Equatable, Sendable {
  struct GeneralEntry: Equatable, Sendable {
    let key: String
    let value: String
  }

  static let maximumCharacters = 10_000
  /// Soniox recommends 2 to 8 general pairs.
  static let maximumGeneralEntries = 8
  static let maximumGeneralValueCharacters = 200

  let general: [GeneralEntry]
  let terms: [String]

  init(general: [GeneralEntry] = [], terms: [String] = []) {
    var seenKeys: Set<String> = []
    self.general = general.compactMap { entry in
      let key = Self.collapsed(entry.key)
      let value = String(Self.collapsed(entry.value).prefix(Self.maximumGeneralValueCharacters))
      guard !key.isEmpty, !value.isEmpty, seenKeys.insert(key.lowercased()).inserted else {
        return nil
      }
      return GeneralEntry(key: key, value: value)
    }
    .prefix(Self.maximumGeneralEntries)
    .map { $0 }
    self.terms = terms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  /// The `context` value for the start message, or nil when there is nothing to send.
  /// Over budget, terms are dropped from the end first (the most important come first),
  /// then general entries from the end, so the result is the same for the same input.
  var jsonObject: [String: Any]? {
    let budgeted = withinBudget()
    var object: [String: Any] = [:]
    if !budgeted.general.isEmpty {
      object["general"] = budgeted.general.map { ["key": $0.key, "value": $0.value] }
    }
    if !budgeted.terms.isEmpty {
      object["terms"] = budgeted.terms
    }
    return object.isEmpty ? nil : object
  }

  /// This context cut down to `maximumCharacters` of compact JSON.
  func withinBudget() -> SonioxContext {
    // `{}` plus `"general":[]` and `"terms":[]` with the comma between them.
    var used = 2 + 12 + 10 + 1
    var keptGeneral: [GeneralEntry] = []
    for entry in general {
      // `{"key":K,"value":V}` and a separating comma.
      let cost = 18 + Self.jsonLength(entry.key) + Self.jsonLength(entry.value)
      guard used + cost <= Self.maximumCharacters else { break }
      used += cost
      keptGeneral.append(entry)
    }
    var keptTerms: [String] = []
    for term in terms {
      let cost = Self.jsonLength(term) + 1
      guard used + cost <= Self.maximumCharacters else { break }
      used += cost
      keptTerms.append(term)
    }
    return SonioxContext(general: keptGeneral, terms: keptTerms)
  }

  /// Compact JSON length of the context Soniox receives, for logs and tests.
  var serializedCharacterCount: Int {
    guard let object = jsonObject,
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let string = String(data: data, encoding: .utf8) else { return 0 }
    return string.count
  }

  // MARK: - Builders

  /// Facts about a meeting known before the call: the user, the topic (a title the user
  /// gave, never a dated placeholder), the meeting app, the other people and the
  /// organisations behind any attendee email addresses.
  static func meetingGeneral(
    title: String?,
    titleIsPlaceholder: Bool,
    userName: String?,
    attendees: [String],
    meetingApp: String?
  ) -> [GeneralEntry] {
    var entries: [GeneralEntry] = []
    if !titleIsPlaceholder, let title {
      entries.append(GeneralEntry(key: "topic", value: title))
    }
    if let userName {
      entries.append(GeneralEntry(key: "speaker on the microphone", value: userName))
    }
    let user = userName.map { collapsed($0).lowercased() }
    var seenPeople: Set<String> = []
    let people = attendees.map { collapsed($0) }.filter { person in
      let lowered = person.lowercased()
      return !person.isEmpty && lowered != user && seenPeople.insert(lowered).inserted
    }
    if !people.isEmpty {
      entries.append(GeneralEntry(key: "people", value: people.joined(separator: ", ")))
    }
    let organisations = organisationDomains(in: attendees)
    if !organisations.isEmpty {
      entries.append(
        GeneralEntry(key: "organisations", value: organisations.joined(separator: ", "))
      )
    }
    if let meetingApp {
      entries.append(GeneralEntry(key: "meeting app", value: meetingApp))
    }
    return entries
  }

  /// Facts known the moment dictation starts, read without waiting on any capture.
  static func dictationGeneral(userName: String?, activeApp: String?) -> [GeneralEntry] {
    var entries: [GeneralEntry] = []
    if let userName {
      entries.append(GeneralEntry(key: "speaker", value: userName))
    }
    if let activeApp {
      entries.append(GeneralEntry(key: "active app", value: activeApp))
    }
    return entries
  }

  /// Lowercased email domains, in first-seen order, for attendees typed as addresses.
  static func organisationDomains(in attendees: [String]) -> [String] {
    var seen: Set<String> = []
    var domains: [String] = []
    for attendee in attendees {
      for word in attendee.split(whereSeparator: { $0.isWhitespace || $0 == "<" || $0 == ">" }) {
        guard let at = word.lastIndex(of: "@") else { continue }
        let domain = word[word.index(after: at)...]
          .trimmingCharacters(in: .punctuationCharacters)
          .lowercased()
        guard domain.contains("."), !domain.hasPrefix("."),
              seen.insert(domain).inserted else { continue }
        domains.append(domain)
      }
    }
    return domains
  }

  // MARK: - Helpers

  private static func collapsed(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func jsonLength(_ string: String) -> Int {
    guard let data = try? JSONSerialization.data(
            withJSONObject: string,
            options: [.fragmentsAllowed]
          ),
          let encoded = String(data: data, encoding: .utf8) else {
      return string.count * 6 + 2
    }
    return encoded.count
  }
}
