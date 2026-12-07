import Foundation

/// A slice of one Obsidian note passed to the model for a question.
struct MeetingAskNoteExcerpt: Equatable, Sendable {
  let title: String
  /// Path relative to the vault root.
  let relativePath: String
  let excerpt: String
  let isMeetingNote: Bool
  let modifiedAt: Date
}

enum MeetingAskVaultError: LocalizedError, Equatable {
  case unavailable
  case outsideVault
  case notANote

  var errorDescription: String? {
    switch self {
    case .unavailable: return "The Obsidian folder is missing or unreadable."
    case .outsideVault: return "That path is outside the Obsidian folder."
    case .notANote: return "Only Markdown notes in the Obsidian folder can be read."
    }
  }
}

/// What the Ask tab needs from the vault. Only the controller makes one, and only while
/// "Search my Obsidian notes" is on, so with the switch off nothing in the vault is touched.
protocol MeetingAskNoteSearching: Sendable {
  func search(question: String, followUpTo previousQuestion: String?,
              contextTerms: [String]) throws -> [MeetingAskNoteExcerpt]
}

/// Read-only search and read of Markdown notes inside one folder.
///
/// Every file is resolved to its real path (symlinks followed) and must sit inside the real
/// path of the folder, so `..`, absolute paths and symlinks pointing elsewhere are refused.
/// Hidden folders (`.obsidian`, `.trash`, `.git`) are skipped. It only ever opens files for
/// reading: it never creates, edits, moves or deletes anything.
struct MeetingAskVault: MeetingAskNoteSearching {
  struct Limits: Equatable, Sendable {
    var maxFiles = 20_000
    var maxFileBytes = 1_000_000
    var maxTotalBytes = 150_000_000
    var maxResults = 4
    var excerptCharacters = 1_800
  }

  /// Real path of the vault folder.
  let rootPath: String
  /// Real path of the folder meeting notes are exported to, when it is inside the vault.
  let meetingFolderPath: String?
  let limits: Limits

  init(rootPath: String, meetingFolderPath: String? = nil, limits: Limits = Limits()) throws {
    guard let real = Self.realPath(rootPath), Self.isDirectory(real),
          FileManager.default.isReadableFile(atPath: real) else {
      throw MeetingAskVaultError.unavailable
    }
    self.rootPath = real
    self.meetingFolderPath = meetingFolderPath
      .flatMap(Self.realPath)
      .flatMap { Self.isInside($0, root: real) && $0 != real ? $0 : nil }
    self.limits = limits
  }

  // MARK: - Confinement

  /// Resolves a vault-relative path to a real file path inside the vault, or throws.
  func resolve(relativePath: String) throws -> String {
    guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.hasPrefix("~"),
          !relativePath.contains("\0") else {
      throw MeetingAskVaultError.outsideVault
    }
    let joined = (rootPath as NSString).appendingPathComponent(relativePath)
    guard let real = Self.realPath(joined) else { throw MeetingAskVaultError.notANote }
    guard Self.isInside(real, root: rootPath) else { throw MeetingAskVaultError.outsideVault }
    guard (real as NSString).pathExtension.lowercased() == "md", Self.isRegularFile(real) else {
      throw MeetingAskVaultError.notANote
    }
    return real
  }

  /// Reads one note by its vault-relative path, refusing anything outside the vault.
  func read(relativePath: String) throws -> String {
    let path = try resolve(relativePath: relativePath)
    return try readFile(atRealPath: path)
  }

  private func readFile(atRealPath path: String) throws -> String {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    if let size = attributes[.size] as? Int, size > limits.maxFileBytes {
      throw MeetingAskVaultError.notANote
    }
    return try String(contentsOfFile: path, encoding: .utf8)
  }

  // MARK: - Listing

  struct Note: Sendable {
    let title: String
    let relativePath: String
    let text: String
    let modifiedAt: Date
    let isMeetingNote: Bool
  }

  /// Every readable Markdown note inside the vault, within the limits.
  func notes() -> [Note] {
    let root = URL(fileURLWithPath: rootPath, isDirectory: true)
    guard let enumerator = FileManager.default.enumerator(
      at: root,
      includingPropertiesForKeys: [.isRegularFileKey],
      options: [.skipsHiddenFiles, .skipsPackageDescendants]
    ) else { return [] }

    var result: [Note] = []
    var totalBytes = 0
    var seen: Set<String> = []
    for case let url as URL in enumerator {
      if result.count >= limits.maxFiles || totalBytes >= limits.maxTotalBytes { break }
      // Every candidate is checked by its real path, so a symlinked file or folder that
      // points outside the vault is never read.
      guard url.pathExtension.lowercased() == "md",
            let real = Self.realPath(url.path),
            Self.isInside(real, root: rootPath),
            Self.isRegularFile(real),
            seen.insert(real).inserted,
            let text = try? readFile(atRealPath: real) else { continue }
      totalBytes += text.utf8.count
      let relative = Self.relativePath(of: url.path, rootURL: root)
      let modified = (try? FileManager.default.attributesOfItem(atPath: real))?[.modificationDate]
        as? Date ?? .distantPast
      result.append(Note(
        title: url.deletingPathExtension().lastPathComponent,
        relativePath: relative,
        text: text,
        modifiedAt: modified,
        isMeetingNote: isMeetingNote(realPath: real, relativePath: relative, text: text)
      ))
    }
    return result
  }

  func isMeetingNote(realPath: String, relativePath: String, text: String) -> Bool {
    if let meetingFolderPath, Self.isInside(realPath, root: meetingFolderPath) { return true }
    let folders = relativePath.lowercased().split(separator: "/").dropLast()
    if folders.contains(where: { $0 == "meetings" || $0 == "meeting notes" || $0 == "meeting" }) {
      return true
    }
    return Self.frontMatterSaysMeeting(text)
  }

  static func frontMatterSaysMeeting(_ text: String) -> Bool {
    guard text.hasPrefix("---") else { return false }
    let body = text.dropFirst(3)
    guard let end = body.range(of: "\n---") else { return false }
    let front = body[..<end.lowerBound].lowercased()
    let patterns = [
      #"(?m)^\s*-\s*["']?#?meetings?["']?\s*$"#,
      #"(?m)^\s*tags\s*:.*\bmeetings?\b"#,
      #"(?m)^\s*type\s*:\s*["']?meeting"#
    ]
    return patterns.contains { front.range(of: $0, options: .regularExpression) != nil }
  }

  // MARK: - Search

  func search(
    question: String,
    followUpTo previousQuestion: String? = nil,
    contextTerms: [String] = []
  ) throws -> [MeetingAskNoteExcerpt] {
    let questionTerms = Self.terms(in: question)
    let followUpTerms = previousQuestion.map(Self.terms(in:))?.filter {
      !questionTerms.contains($0)
    } ?? []
    let backgroundTerms = contextTerms.flatMap(Self.terms(in:)).filter {
      !questionTerms.contains($0) && !followUpTerms.contains($0)
    }
    let pastIntent = Self.asksAboutPast(question)
    // A question with no searchable words ("what did we agree last time?") leans on the
    // meeting's title and attendees, and only ever matches meeting notes.
    let leaningOnContext = questionTerms.isEmpty && followUpTerms.isEmpty
    guard !(leaningOnContext && backgroundTerms.isEmpty) else { return [] }

    let now = Date()
    let ranked: [(note: Note, score: Int, terms: [String])] = notes().compactMap { note in
      let title = note.title.lowercased()
      let content = note.text.lowercased()
      var score = 0
      var primaryHits = 0
      var matched: [String] = []

      for term in questionTerms {
        if title.contains(term) {
          score += 14; primaryHits += 1; matched.append(term)
        } else if content.contains(term) {
          score += 4 + Self.occurrences(of: term, in: content, cap: 4); primaryHits += 1
          matched.append(term)
        }
      }
      for term in followUpTerms {
        if title.contains(term) || content.contains(term) {
          score += 3; primaryHits += 1; matched.append(term)
        }
      }
      var backgroundHits = 0
      for term in backgroundTerms where title.contains(term) || content.contains(term) {
        score += 2; backgroundHits += 1; matched.append(term)
      }

      if leaningOnContext {
        guard note.isMeetingNote, backgroundHits > 0 else { return nil }
      } else {
        let needed = questionTerms.count >= 3 ? 2 : 1
        guard primaryHits >= min(needed, questionTerms.count + followUpTerms.count) else {
          return nil
        }
      }

      if note.isMeetingNote { score += pastIntent ? 24 : 10 }
      let age = now.timeIntervalSince(note.modifiedAt)
      if age < 14 * 86_400 { score += pastIntent ? 8 : 4 } else if age < 90 * 86_400 { score += 2 }
      return (note, score, matched)
    }
    .sorted {
      if $0.score != $1.score { return $0.score > $1.score }
      if $0.note.isMeetingNote != $1.note.isMeetingNote { return $0.note.isMeetingNote }
      return $0.note.modifiedAt > $1.note.modifiedAt
    }

    // Meeting notes first, then the rest, each by score.
    let top = Array(ranked.prefix(limits.maxResults))
    let ordered = top.filter { $0.note.isMeetingNote } + top.filter { !$0.note.isMeetingNote }
    return ordered.map { item in
      MeetingAskNoteExcerpt(
        title: item.note.title,
        relativePath: item.note.relativePath,
        excerpt: Self.excerpt(item.note.text, terms: item.terms, limit: limits.excerptCharacters),
        isMeetingNote: item.note.isMeetingNote,
        modifiedAt: item.note.modifiedAt
      )
    }
  }

  static let stopWords: Set<String> = [
    "about", "after", "again", "all", "also", "and", "any", "are", "been", "before", "being",
    "but", "can", "could", "did", "does", "doing", "done", "for", "from", "get", "got", "had",
    "has", "have", "how", "into", "its", "just", "last", "let", "like", "made", "make", "meeting",
    "meetings", "more", "most", "need", "not", "now", "one", "our", "out", "over", "previous",
    "really", "said", "say", "says", "she", "should", "some", "than", "that", "the", "their",
    "them", "then", "there", "these", "they", "this", "those", "time", "times", "today", "too",
    "talk", "talked", "tell", "told", "us", "was", "way", "week", "were", "what", "whats",
    "when", "where", "which", "who", "why", "will", "with", "would", "you", "your", "yours",
    "summarise", "summarize", "summary", "discuss", "discussed", "decide", "decided", "agree",
    "agreed", "mention", "mentioned", "remind", "earlier", "already", "notes", "note", "call"
  ]

  static func terms(in text: String) -> [String] {
    var seen: Set<String> = []
    return text.lowercased()
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { term in
        let isIdentifier = term.contains(where: \.isNumber) && term.count >= 2
        return (term.count >= 3 || isIdentifier) && !stopWords.contains(term)
          && seen.insert(term).inserted
      }
  }

  static func asksAboutPast(_ question: String) -> Bool {
    let lower = question.lowercased()
    return ["last time", "last meeting", "last week", "previous", "before", "earlier meeting",
            "past meeting", "last call", "last catch", "last sync", "remind me", "history",
            "notes"].contains { lower.contains($0) }
  }

  static func excerpt(_ text: String, terms: [String], limit: Int) -> String {
    let compact = text.replacingOccurrences(of: "\r", with: "")
    guard compact.count > limit else {
      return compact.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let lower = compact.lowercased()
    // Keep the front matter's date line when there is one: it dates the note.
    var lead = ""
    if compact.hasPrefix("---"),
       let dateLine = compact.split(separator: "\n").prefix(12).first(where: {
         $0.lowercased().hasPrefix("date:")
       }) {
      lead = String(dateLine) + "\n…\n"
    }
    guard let first = terms.lazy.compactMap({ lower.range(of: $0) }).first else {
      return lead + String(compact.prefix(limit - lead.count))
        .trimmingCharacters(in: .whitespacesAndNewlines) + "\n…"
    }
    let offset = lower.distance(from: lower.startIndex, to: first.lowerBound)
    let room = limit - lead.count
    let startOffset = max(0, min(offset - room / 4, compact.count - room))
    let start = compact.index(compact.startIndex, offsetBy: startOffset)
    let end = compact.index(start, offsetBy: min(room, compact.count - startOffset))
    let slice = String(compact[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    return lead + (startOffset > 0 ? "…" : "") + slice + (end < compact.endIndex ? "…" : "")
  }

  private static func occurrences(of term: String, in text: String, cap: Int) -> Int {
    var count = 0
    var range = text.startIndex..<text.endIndex
    while count < cap, let found = text.range(of: term, range: range) {
      count += 1
      range = found.upperBound..<text.endIndex
    }
    return count
  }

  // MARK: - Paths

  static func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  static func isInside(_ path: String, root: String) -> Bool {
    path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
  }

  private static func isDirectory(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
      && isDirectory.boolValue
  }

  private static func isRegularFile(_ path: String) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
      == .typeRegular
  }

  private static func relativePath(of path: String, rootURL: URL) -> String {
    let rootComponents = rootURL.standardizedFileURL.pathComponents
    let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    guard components.starts(with: rootComponents) else {
      return URL(fileURLWithPath: path).lastPathComponent
    }
    return components.dropFirst(rootComponents.count).joined(separator: "/")
  }
}
