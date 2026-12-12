import Foundation

/// What `list_meetings` shows for one meeting.
struct MCPMeetingSummary: Equatable, Sendable {
  let id: UUID
  let title: String
  let startedAt: Date
  let endedAt: Date?
  let durationSeconds: Int
  let attendees: [String]
  let status: MeetingStatus
  let hasNotes: Bool
  let hasTranscript: Bool
}

/// Reads meetings from the app's meeting store for the MCP server, strictly read-only.
///
/// It deliberately does not use `MeetingSessionStore.loadAll()`, which rewrites the manifest of a
/// meeting that is still recording as interrupted. Paths are only ever built from a parsed UUID
/// in canonical form and must resolve to a direct child of the store, so a client id can never
/// reach a file outside it (no `..`, no symlinks out).
actor MCPMeetingReader {
  /// Manifests and transcripts larger than this are skipped rather than read into memory.
  static let maximumManifestBytes = 64 * 1024 * 1024
  static let maximumNotesBytes = 4 * 1024 * 1024

  private struct Stamp: Equatable {
    let manifestModified: Date?
    let manifestSize: Int?
    let notesModified: Date?
    let notesSize: Int?
  }

  private let rootDirectory: URL
  private let fileManager: FileManager
  private let decoder: JSONDecoder
  private var summaryCache: [UUID: (stamp: Stamp, summary: MCPMeetingSummary?)] = [:]

  init(rootDirectory: URL, fileManager: FileManager = .default) {
    self.rootDirectory = rootDirectory
    self.fileManager = fileManager
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    self.decoder = decoder
  }

  /// The app's meeting store (an isolated scratch folder under tests and QA builds).
  static var appMeetingsDirectory: URL {
    AppStoragePaths.appSupportRoot().appendingPathComponent("Meetings", isDirectory: true)
  }

  /// A client's meeting id as a UUID, or nil. Only this form is ever used to build a path.
  static func meetingID(from raw: String) -> UUID? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count == 36 else { return nil }
    return UUID(uuidString: trimmed)
  }

  /// Every readable meeting, newest first, from the manifests alone (no `transcript.json`).
  func summaries() -> [MCPMeetingSummary] {
    var seen: Set<UUID> = []
    var result: [MCPMeetingSummary] = []
    for id in meetingIDs() {
      seen.insert(id)
      guard let directory = meetingDirectory(for: id) else { continue }
      let stamp = stamp(for: directory)
      if let cached = summaryCache[id], cached.stamp == stamp {
        if let summary = cached.summary { result.append(summary) }
        continue
      }
      let summary = loadSession(in: directory).map(Self.summary)
      summaryCache[id] = (stamp, summary)
      if let summary { result.append(summary) }
    }
    summaryCache = summaryCache.filter { seen.contains($0.key) }
    return result.sorted { lhs, rhs in
      lhs.startedAt == rhs.startedAt
        ? lhs.id.uuidString < rhs.id.uuidString
        : lhs.startedAt.timeIntervalSince(rhs.startedAt) > 0
    }
  }

  /// One meeting with its whole transcript, or nil when there is no readable meeting with
  /// this id: `transcript.json` when there is one, else the tokens a legacy manifest holds.
  func session(id: UUID) -> MeetingSession? {
    guard let directory = meetingDirectory(for: id),
          var session = loadSession(in: directory) else { return nil }
    // Same precedence as `MeetingSessionStore.loadTranscript`: a valid `transcript.json` for
    // this meeting, else the manifest's inline tokens.
    if let transcriptURL = fileInside(directory, named: MeetingSessionStore.transcriptFilename),
       let data = readFile(transcriptURL, limit: Self.maximumManifestBytes),
       let file = try? decoder.decode(MeetingTranscriptFile.self, from: data),
       file.sessionID == id {
      session.attachTranscript(file.tokens)
      return session
    }
    if session.isTranscriptLoaded { return session }
    // A transcript the summary promises but that can't be read is not served as empty.
    guard session.transcriptSummary.tokenCount == 0 else { return nil }
    session.attachTranscript([])
    return session
  }

  // MARK: - Files

  /// Folder names that are canonical UUIDs, as the meeting store writes them.
  private func meetingIDs() -> [UUID] {
    guard let names = try? fileManager.contentsOfDirectory(atPath: rootDirectory.path) else {
      return []
    }
    return names.compactMap { name in
      guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
      return id
    }
  }

  /// The meeting's folder, only when it resolves to a real directory directly inside the store.
  func meetingDirectory(for id: UUID) -> URL? {
    let root = rootDirectory.resolvingSymlinksInPath().standardizedFileURL
    let candidate = rootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
    guard resolved.deletingLastPathComponent().standardizedFileURL.path == root.path,
          resolved.lastPathComponent == id.uuidString else { return nil }
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
          isDirectory.boolValue else { return nil }
    return resolved
  }

  /// A file directly inside the meeting folder, refusing symlinks that point elsewhere.
  private func fileInside(_ directory: URL, named name: String) -> URL? {
    let file = directory.appendingPathComponent(name)
    let resolved = file.resolvingSymlinksInPath().standardizedFileURL
    guard resolved.deletingLastPathComponent().standardizedFileURL.path
            == directory.standardizedFileURL.path else { return nil }
    return resolved
  }

  private func readFile(_ url: URL, limit: Int) -> Data? {
    guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
          (attributes[.type] as? FileAttributeType) == .typeRegular,
          let size = attributes[.size] as? Int, size <= limit else { return nil }
    return try? Data(contentsOf: url, options: .mappedIfSafe)
  }

  private func stamp(for directory: URL) -> Stamp {
    func values(_ name: String) -> (Date?, Int?) {
      guard let url = fileInside(directory, named: name),
            let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
        return (nil, nil)
      }
      return (attributes[.modificationDate] as? Date, attributes[.size] as? Int)
    }
    let manifest = values(MeetingSessionStore.manifestFilename)
    let notes = values("manual-notes.md")
    return Stamp(manifestModified: manifest.0, manifestSize: manifest.1,
                 notesModified: notes.0, notesSize: notes.1)
  }

  private func loadSession(in directory: URL) -> MeetingSession? {
    guard let manifestURL = fileInside(directory, named: MeetingSessionStore.manifestFilename),
          let data = readFile(manifestURL, limit: Self.maximumManifestBytes),
          var session = try? decoder.decode(MeetingSession.self, from: data),
          session.id.uuidString == directory.lastPathComponent,
          // A meeting being discarded is on its way out; never serve it.
          session.pendingDiscard == nil else { return nil }
    if let notesURL = fileInside(directory, named: "manual-notes.md"),
       let notesData = readFile(notesURL, limit: Self.maximumNotesBytes),
       let notes = String(data: notesData, encoding: .utf8) {
      session.manualNotesMarkdown = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        .isEmpty ? nil : notes
    }
    return session
  }

  private static func summary(_ session: MeetingSession) -> MCPMeetingSummary {
    MCPMeetingSummary(
      id: session.id,
      title: session.title,
      startedAt: session.startedAt,
      endedAt: session.endedAt,
      durationSeconds: Int(session.duration.rounded()),
      attendees: session.attendees,
      status: session.status,
      hasNotes: !(session.notesMarkdown ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        .isEmpty || session.manualNotesMarkdown != nil,
      hasTranscript: session.transcriptSummary.hasText
    )
  }
}
