import Foundation

/// `transcript.json`: a meeting's transcript, kept beside its `manifest.json` so listing
/// meetings never reads the tokens.
struct MeetingTranscriptFile: Codable, Sendable {
  let sessionID: UUID
  let tokens: [MeetingTranscriptToken]
}

/// A meeting written in the `manifest.json` form: everything but the transcript tokens.
private struct MeetingManifestRecord: Encodable {
  let session: MeetingSession

  func encode(to encoder: Encoder) throws {
    try session.encode(to: encoder, asManifest: true)
  }
}

/// Each meeting is a folder `Meetings/<uuid>/` holding `manifest.json` (metadata and a
/// transcript summary), `transcript.json` (the tokens), `manual-notes.md` and its audio.
/// Manifests written before the split carry the tokens inline and no `transcript.json`; they
/// are read as they are and moved to the split form by their next save, transcript first.
actor MeetingSessionStore {
  nonisolated static let manifestFilename = "manifest.json"
  nonisolated static let transcriptFilename = "transcript.json"

  nonisolated let rootDirectory: URL
  private let fileManager: FileManager
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder
  private var manualNotesRevisions: [UUID: Int] = [:]
  private var recordingRunIDs: [UUID: UUID] = [:]

  private struct ResumeCheckpoint: Codable {
    let manifest: Data
    let manualNotes: Data?
    /// `transcript.json` as it was; nil when the meeting kept its transcript in the manifest
    /// (or a checkpoint written before the split).
    let transcript: Data?
    let filenames: Set<String>
  }

  init(rootDirectory: URL? = nil, fileManager: FileManager = .default) {
    self.fileManager = fileManager
    self.rootDirectory = rootDirectory
      ?? AppStoragePaths.appSupportRoot(fileManager: fileManager)
        .appendingPathComponent("Meetings", isDirectory: true)

    let encoder = JSONEncoder()
    // Compact: the live meeting rewrites this every few seconds. Readers parse JSON, so older
    // pretty-printed manifests still load unchanged.
    encoder.outputFormatting = [.withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    self.encoder = encoder

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    self.decoder = decoder

    try? fileManager.createDirectory(
      at: self.rootDirectory,
      withIntermediateDirectories: true
    )
  }

  func directory(for sessionID: UUID) throws -> URL {
    let directory = rootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  /// Must succeed before capture or any resumed metadata is written.
  func beginRecording(_ session: MeetingSession, runID: UUID, resuming: Bool) throws {
    if !resuming {
      recordingRunIDs[session.id] = runID
      return
    }
    let directory = try directory(for: session.id)
    let notes = directory.appendingPathComponent("manual-notes.md")
    let transcript = directory.appendingPathComponent(Self.transcriptFilename)
    let manifest = try Data(contentsOf: directory.appendingPathComponent(Self.manifestFilename))
    guard try decoder.decode(MeetingSession.self, from: manifest).pendingDiscard == nil else {
      throw CocoaError(.fileWriteFileExists, userInfo: [
        NSLocalizedDescriptionKey: "Retry Discard before resuming this meeting."
      ])
    }
    let checkpoint = ResumeCheckpoint(
      manifest: manifest,
      manualNotes: fileManager.fileExists(atPath: notes.path) ? try Data(contentsOf: notes) : nil,
      transcript: fileManager.fileExists(atPath: transcript.path)
        ? try Data(contentsOf: transcript) : nil,
      filenames: Set(try fileManager.contentsOfDirectory(atPath: directory.path))
    )
    try encoder.encode(checkpoint).write(
      to: directory.appendingPathComponent(".resume-checkpoint.json"), options: .atomic
    )
    recordingRunIDs[session.id] = runID
  }

  func retireRecording(_ sessionID: UUID, runID: UUID) {
    if recordingRunIDs[sessionID] == runID {
      recordingRunIDs.removeValue(forKey: sessionID)
    }
  }

  /// Normal Stop has persisted its completed content; no rollback baseline is needed now.
  func finishRecording(_ session: MeetingSession) throws {
    defer { recordingRunIDs.removeValue(forKey: session.id) }
    guard session.pendingDiscard == nil else { return }
    let checkpoint = rootDirectory.appendingPathComponent(session.id.uuidString)
      .appendingPathComponent(".resume-checkpoint.json")
    if fileManager.fileExists(atPath: checkpoint.path) {
      try fileManager.removeItem(at: checkpoint)
    }
  }

  /// Serialized with saves, so neither an in-flight nor a late write can undo discard.
  func discardRecording(
    _ session: MeetingSession, runID: UUID, resuming: Bool
  ) throws -> MeetingSession? {
    retireRecording(session.id, runID: runID)
    // Persist the retry intent before any destructive work, including across app relaunch.
    var pending = session
    pending.pendingDiscard = .init(runID: runID, resuming: resuming)
    pending.status = .failed
    let endedAt = Date()
    if let startedAt = pending.recordingStartedAt {
      pending.recordedDuration = (pending.recordedDuration ?? 0)
        + max(0, endedAt.timeIntervalSince(startedAt))
    }
    pending.recordingStartedAt = nil
    pending.endedAt = pending.endedAt ?? endedAt
    pending.errorMessage = "Discard did not finish. Choose Retry Discard to finish cleanup."
    do {
      try save(pending)
    } catch where !pending.isTranscriptLoaded {
      // A retry after relaunch holds a summary, and the resumed run's `transcript.json` may be
      // damaged. Discard deletes this run's content (or the whole meeting) and the checkpoint
      // restores the earlier transcript and manifest, so record the intent without it.
      try encoder.encode(MeetingManifestRecord(session: pending)).write(
        to: try self.directory(for: session.id).appendingPathComponent(Self.manifestFilename),
        options: .atomic
      )
    }
    guard resuming else {
      // Keep the retry manifest discoverable until every audio/sidecar file is gone.
      let directory = rootDirectory.appendingPathComponent(session.id.uuidString, isDirectory: true)
      for file in try fileManager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ) where file.lastPathComponent != Self.manifestFilename {
        try fileManager.removeItem(at: file)
      }
      try delete(session)
      return nil
    }
    let directory = rootDirectory.appendingPathComponent(session.id.uuidString, isDirectory: true)
    let checkpointURL = directory.appendingPathComponent(".resume-checkpoint.json")
    let checkpoint = try decoder.decode(
      ResumeCheckpoint.self, from: Data(contentsOf: checkpointURL)
    )
    var restored = try decoder.decode(MeetingSession.self, from: checkpoint.manifest)
    // Capture never overwrites an earlier segment. Delete only this run's additions.
    for filename in try fileManager.contentsOfDirectory(atPath: directory.path)
      where filename != checkpointURL.lastPathComponent && !checkpoint.filenames.contains(filename) {
      try fileManager.removeItem(at: directory.appendingPathComponent(filename))
    }
    let notes = directory.appendingPathComponent("manual-notes.md")
    if let originalNotes = checkpoint.manualNotes {
      try originalNotes.write(to: notes, options: .atomic)
      let text = String(data: originalNotes, encoding: .utf8) ?? ""
      restored.manualNotesMarkdown = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? nil : text
    } else if fileManager.fileExists(atPath: notes.path) {
      try fileManager.removeItem(at: notes)
    }
    // The transcript goes back before the manifest that describes it. A `transcript.json`
    // this run created was removed above with the run's other additions.
    if let originalTranscript = checkpoint.transcript {
      try originalTranscript.write(
        to: directory.appendingPathComponent(Self.transcriptFilename), options: .atomic
      )
    }
    try checkpoint.manifest.write(
      to: directory.appendingPathComponent(Self.manifestFilename), options: .atomic
    )
    if !restored.isTranscriptLoaded, let tokens = try? loadTranscript(for: session.id) {
      restored.attachTranscript(tokens)
    }
    // Restoring the manifest commits rollback and clears its durable pending request.
    // Cleanup cannot turn that success back into a failed discard; a stale checkpoint
    // is safe to replace on the next resume now that the original state is restored.
    try? fileManager.removeItem(at: checkpointURL)
    manualNotesRevisions.removeValue(forKey: session.id)
    return restored
  }

  /// Writes `transcript.json`, then `manifest.json`, each atomically, so a crash never leaves
  /// a manifest without the transcript it describes. A meeting whose transcript is not
  /// loaded saves its metadata only: its `transcript.json` is never touched, and a legacy
  /// manifest's inline tokens are moved to `transcript.json` before the manifest that held
  /// them is replaced.
  @discardableResult
  func save(_ session: MeetingSession, runID: UUID? = nil) throws -> Bool {
    if let runID, recordingRunIDs[session.id] != runID { return false }
    let directory = try directory(for: session.id)
    let manifestURL = directory.appendingPathComponent(Self.manifestFilename)
    let transcriptURL = directory.appendingPathComponent(Self.transcriptFilename)
    if session.isTranscriptLoaded {
      try writeTranscript(session.transcriptTokens, for: session.id, to: transcriptURL)
    } else if validTranscript(at: transcriptURL, for: session.id) == nil,
              fileManager.fileExists(atPath: manifestURL.path) {
      // No usable `transcript.json` (absent, damaged or another meeting's): the manifest about
      // to be replaced may hold the only copy. Unreadable means unknown: refuse.
      let previous = try decoder.decode(MeetingSession.self, from: Data(contentsOf: manifestURL))
      if previous.isTranscriptLoaded {
        try writeTranscript(previous.transcriptTokens, for: session.id, to: transcriptURL)
      } else if previous.transcriptSummary.tokenCount > 0 || previous.transcriptSummary.hasText {
        // The manifest promises a transcript that is missing or damaged: keep it as it is.
        throw CocoaError(.fileReadCorruptFile, userInfo: [
          NSLocalizedDescriptionKey: "The meeting's transcript file is missing or can't be read."
        ])
      }
    }
    try encoder.encode(MeetingManifestRecord(session: session))
      .write(to: manifestURL, options: .atomic)
    return true
  }

  private func writeTranscript(
    _ tokens: [MeetingTranscriptToken], for sessionID: UUID, to url: URL
  ) throws {
    try encoder.encode(MeetingTranscriptFile(sessionID: sessionID, tokens: tokens))
      .write(to: url, options: .atomic)
  }

  /// The tokens of a `transcript.json` that decodes and belongs to this meeting; nil otherwise.
  private func validTranscript(at url: URL, for sessionID: UUID) -> [MeetingTranscriptToken]? {
    guard let data = try? Data(contentsOf: url),
          let file = try? decoder.decode(MeetingTranscriptFile.self, from: data),
          file.sessionID == sessionID else { return nil }
    return file.tokens
  }

  /// The meeting's transcript: `transcript.json`, or the tokens inline in a manifest written
  /// before the split. Reads only; a legacy meeting moves to the split form on its next save.
  /// Throws rather than answer empty when a transcript that should exist can't be read.
  func loadTranscript(for sessionID: UUID) throws -> [MeetingTranscriptToken] {
    let directory = rootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    let transcriptURL = directory.appendingPathComponent(Self.transcriptFilename)
    if let tokens = validTranscript(at: transcriptURL, for: sessionID) { return tokens }
    let manifest = try decoder.decode(
      MeetingSession.self,
      from: Data(contentsOf: directory.appendingPathComponent(Self.manifestFilename))
    )
    if manifest.isTranscriptLoaded { return manifest.transcriptTokens }
    if fileManager.fileExists(atPath: transcriptURL.path) {
      throw CocoaError(.fileReadCorruptFile, userInfo: [
        NSLocalizedDescriptionKey: "The meeting's transcript file can't be read."
      ])
    }
    guard manifest.transcriptSummary.tokenCount == 0 else {
      throw CocoaError(.fileReadNoSuchFile, userInfo: [
        NSLocalizedDescriptionKey: "The meeting's transcript file is missing."
      ])
    }
    return []
  }

  func audioFiles(for sessionID: UUID) -> [String] {
    let directory = rootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    return retainedAudioURLs(in: directory).map(\.lastPathComponent).sorted()
  }

  func saveManualNotes(
    _ notes: String?, for sessionID: UUID, revision: Int, runID: UUID? = nil
  ) throws {
    if let runID, recordingRunIDs[sessionID] != runID { return }
    let directory = rootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    guard fileManager.fileExists(atPath: directory.path),
          revision >= (manualNotesRevisions[sessionID] ?? 0) else { return }
    manualNotesRevisions[sessionID] = revision
    let file = directory.appendingPathComponent("manual-notes.md")
    try Data((notes ?? "").utf8).write(to: file, options: .atomic)
  }

  /// True when the last `loadAll` couldn't list the folder or read a manifest, so its result
  /// isn't the full set of meetings.
  private(set) var lastLoadIncomplete = false

  /// Every meeting as a summary (`isTranscriptLoaded` false), read from `manifest.json` alone;
  /// `loadTranscript(for:)` loads one transcript on demand. Never migrates a legacy folder;
  /// the only write is the existing crash recovery of a meeting left recording.
  func loadAll() -> [MeetingSession] {
    lastLoadIncomplete = false
    guard let directories = try? fileManager.contentsOfDirectory(
      at: rootDirectory,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) else {
      lastLoadIncomplete = fileManager.fileExists(atPath: rootDirectory.path)
      return []
    }

    var sessions: [MeetingSession] = []
    for directory in directories {
      let manifest = directory.appendingPathComponent(Self.manifestFilename)
      guard let data = try? Data(contentsOf: manifest),
            let decoded = try? decoder.decode(MeetingSession.self, from: data) else {
        // A folder without a manifest isn't a meeting; one that can't be read is a gap.
        if fileManager.fileExists(atPath: manifest.path) { lastLoadIncomplete = true }
        continue
      }
      // A legacy manifest's inline tokens are dropped from memory, not from disk.
      var session = decoded.summarized()
      let manualNotesFile = directory.appendingPathComponent("manual-notes.md")
      if let notesData = try? Data(contentsOf: manualNotesFile),
         let manualNotes = String(data: notesData, encoding: .utf8) {
        session.manualNotesMarkdown = manualNotes.trimmingCharacters(in: .whitespacesAndNewlines)
          .isEmpty ? nil : manualNotes
      }
      let retainedAudioURLs = retainedAudioURLs(in: directory)
      let recoveredAudioFiles = retainedAudioURLs.map(\.lastPathComponent).sorted()
      if !recoveredAudioFiles.isEmpty {
        session.audioFiles = recoveredAudioFiles
      }
      if session.status == .recording || session.status == .processing {
        if let recordingStartedAt = session.recordingStartedAt {
          let lastAudioWrite = retainedAudioURLs.compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey])
              .contentModificationDate
          }.max() ?? recordingStartedAt
          let interruptionDate = min(Date(), max(recordingStartedAt, lastAudioWrite))
          session.recordedDuration = (session.recordedDuration ?? 0)
            + max(0, interruptionDate.timeIntervalSince(recordingStartedAt))
          session.recordingStartedAt = nil
          session.endedAt = interruptionDate
        }
        session.status = .interrupted
        session.endedAt = session.endedAt ?? Date()
        session.errorMessage = "WonderWhisper stopped before this meeting was finalized."
        _ = try? save(session)
      }
      sessions.append(session)
    }
    return sessions.sorted { $0.startedAt > $1.startedAt }
  }

  private func retainedAudioURLs(in directory: URL) -> [URL] {
    (try? fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ))?.filter { url in
      url.pathExtension.lowercased() == "caf"
        && (url.lastPathComponent.hasPrefix("microphone-")
          || url.lastPathComponent.hasPrefix("system-"))
    } ?? []
  }

  /// Moves a meeting's folder (manifest, notes and audio) to the Bin: a delete made on another Mac.
  func trash(_ sessionID: UUID, if allowed: () -> Bool = { true }) throws {
    let directory = rootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    guard allowed() else { throw CocoaError(.userCancelled) }
    if fileManager.fileExists(atPath: directory.path) {
      try fileManager.trashItem(at: directory, resultingItemURL: nil)
    }
    manualNotesRevisions.removeValue(forKey: sessionID)
    recordingRunIDs.removeValue(forKey: sessionID)
  }

  func delete(_ session: MeetingSession) throws {
    let directory = rootDirectory.appendingPathComponent(session.id.uuidString, isDirectory: true)
    if fileManager.fileExists(atPath: directory.path) {
      try fileManager.removeItem(at: directory)
    }
    manualNotesRevisions.removeValue(forKey: session.id)
    recordingRunIDs.removeValue(forKey: session.id)
  }
}
