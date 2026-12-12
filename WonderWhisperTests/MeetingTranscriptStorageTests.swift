import Foundation
import Testing
@testable import WonderWhisper

/// Meetings keep metadata in `manifest.json` and the tokens in `transcript.json`. Listing reads
/// manifests only, transcripts load on demand, legacy inline manifests read unchanged, and a
/// meeting whose transcript is not loaded can never truncate one.
struct MeetingTranscriptStorageTests {
  // MARK: - Split write and lazy load

  @Test func saveWritesALightManifestAndTheTokensToTranscriptJSON() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 300)

    try await store.save(session)

    let folder = root.appendingPathComponent(session.id.uuidString)
    let manifest = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
    let manifestText = String(decoding: manifest, as: UTF8.self)
    #expect(!manifestText.contains("\"transcriptTokens\""))
    #expect(!manifestText.contains("token 299"))
    let json = try #require(
      try JSONSerialization.jsonObject(with: manifest) as? [String: Any]
    )
    let summary = try #require(json["transcriptSummary"] as? [String: Any])
    #expect(summary["tokenCount"] as? Int == 300)
    #expect(summary["hasText"] as? Bool == true)
    let transcript = try Self.decoder.decode(
      MeetingTranscriptFile.self,
      from: Data(contentsOf: folder.appendingPathComponent("transcript.json"))
    )
    #expect(transcript.sessionID == session.id)
    #expect(transcript.tokens == session.transcriptTokens)
    #expect(manifest.count * 10 < (try Data(
      contentsOf: folder.appendingPathComponent("transcript.json")
    )).count)

    let listed = try #require(await store.loadAll().first)
    #expect(!listed.isTranscriptLoaded)
    #expect(listed.transcriptTokens.isEmpty)
    #expect(listed.transcriptSummary == MeetingTranscriptSummary(tokens: session.transcriptTokens))
    #expect(listed == session.summarized())

    var hydrated = listed
    hydrated.attachTranscript(try await store.loadTranscript(for: session.id))
    #expect(hydrated == session)
  }

  @Test func listingNeverReadsTranscriptJSON() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 20)
    try await store.save(session)
    // Garbage the transcript: listing still works, so it never opened the file.
    let transcriptURL = root.appendingPathComponent(session.id.uuidString)
      .appendingPathComponent("transcript.json")
    try Data("not json".utf8).write(to: transcriptURL)

    let listed = await store.loadAll()
    #expect(listed.map(\.id) == [session.id])
    #expect(!(await store.lastLoadIncomplete))
    #expect(listed.first?.transcriptSummary.tokenCount == 20)
    await #expect(throws: (any Error).self) { try await store.loadTranscript(for: session.id) }
    #expect(try Data(contentsOf: transcriptURL) == Data("not json".utf8))
  }

  // MARK: - Legacy inline manifests

  @Test func legacyInlineManifestReadsWithoutMutationAndMigratesOnSave() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let session = Self.meeting(tokenCount: 40)
    let folder = try Self.writeLegacy(session, in: root)
    let before = try Self.snapshot(root)

    let store = MeetingSessionStore(rootDirectory: root)
    let listed = try #require(await store.loadAll().first)
    #expect(!listed.isTranscriptLoaded)
    #expect(listed.transcriptTokens.isEmpty)
    #expect(listed.transcriptSummary.tokenCount == 40)
    #expect(try await store.loadTranscript(for: session.id) == session.transcriptTokens)
    #expect(try Self.snapshot(root) == before, "reading changed the meeting folder")

    // A metadata-only save of the summary keeps every inline token: they move first.
    var renamed = listed
    renamed.title = "Renamed before its transcript was ever opened"
    try await store.save(renamed)
    let transcriptURL = folder.appendingPathComponent("transcript.json")
    #expect(FileManager.default.fileExists(atPath: transcriptURL.path))
    let manifest = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
    #expect(!String(decoding: manifest, as: UTF8.self).contains("\"transcriptTokens\""))
    #expect(try await store.loadTranscript(for: session.id) == session.transcriptTokens)
    let relisted = try #require(await MeetingSessionStore(rootDirectory: root).loadAll().first)
    #expect(relisted.title == renamed.title)
    #expect(relisted.transcriptSummary.tokenCount == 40)
  }

  @Test func legacyManifestThatCannotBeReadIsNeverReplacedByASummarySave() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let session = Self.meeting(tokenCount: 5)
    let folder = try Self.writeLegacy(session, in: root)
    let store = MeetingSessionStore(rootDirectory: root)
    let summary = try #require(await store.loadAll().first)
    let manifestURL = folder.appendingPathComponent("manifest.json")
    let damaged = Data("{ truncated".utf8)
    try damaged.write(to: manifestURL)

    await #expect(throws: (any Error).self) { try await store.save(summary) }
    #expect(try Data(contentsOf: manifestURL) == damaged)
    #expect(!FileManager.default.fileExists(
      atPath: folder.appendingPathComponent("transcript.json").path
    ))
  }

  /// A legacy manifest beside a `transcript.json` that is damaged or belongs to another
  /// meeting: the inline tokens are the only good copy, so a summary save moves them first.
  @Test(arguments: [false, true])
  func summarySaveMigratesInlineTokensOverAnUnusableTranscript(wrongMeeting: Bool) async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let session = Self.meeting(tokenCount: 12)
    let folder = try Self.writeLegacy(session, in: root)
    let transcriptURL = folder.appendingPathComponent("transcript.json")
    let unusable = wrongMeeting
      ? try Self.encoder.encode(MeetingTranscriptFile(sessionID: UUID(), tokens: Self.tokens(2)))
      : Data("{ not a transcript".utf8)
    try unusable.write(to: transcriptURL)
    let store = MeetingSessionStore(rootDirectory: root)
    #expect(try await store.loadTranscript(for: session.id) == session.transcriptTokens)

    var summary = try #require(await store.loadAll().first)
    summary.title = "Renamed"
    try await store.save(summary)

    let migrated = try Self.decoder.decode(
      MeetingTranscriptFile.self, from: Data(contentsOf: transcriptURL)
    )
    #expect(migrated.sessionID == session.id)
    #expect(migrated.tokens == session.transcriptTokens)
    #expect(try await store.loadTranscript(for: session.id) == session.transcriptTokens)
    #expect(try #require(await store.loadAll().first).title == "Renamed")
  }

  /// A split manifest that promises tokens, with its `transcript.json` damaged or missing.
  @Test(arguments: [false, true])
  func summarySaveRefusesWhenNoGoodTranscriptCanBeFound(missing: Bool) async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 7)
    try await store.save(session)
    let folder = root.appendingPathComponent(session.id.uuidString)
    let transcriptURL = folder.appendingPathComponent("transcript.json")
    let manifestURL = folder.appendingPathComponent("manifest.json")
    if missing {
      try FileManager.default.removeItem(at: transcriptURL)
    } else {
      try Data("damaged".utf8).write(to: transcriptURL)
    }
    let manifestBytes = try Data(contentsOf: manifestURL)

    var summary = try #require(await store.loadAll().first)
    summary.title = "Renamed"
    await #expect(throws: (any Error).self) { try await store.save(summary) }
    #expect(try Data(contentsOf: manifestURL) == manifestBytes)
    if missing {
      #expect(!FileManager.default.fileExists(atPath: transcriptURL.path))
    } else {
      #expect(try Data(contentsOf: transcriptURL) == Data("damaged".utf8))
    }
  }

  /// Retry Discard after relaunch holds a summary and the resumed run left a damaged
  /// `transcript.json`: the intact checkpoint still restores the earlier meeting.
  @Test func retryDiscardRestoresTheCheckpointOverADamagedResumedTranscript() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let original = Self.meeting(tokenCount: 9)
    try await store.save(original)
    let folder = root.appendingPathComponent(original.id.uuidString)
    let transcriptURL = folder.appendingPathComponent("transcript.json")
    let manifestURL = folder.appendingPathComponent("manifest.json")
    let earlierTranscript = try Data(contentsOf: transcriptURL)
    let earlierManifest = try Data(contentsOf: manifestURL)

    let runID = UUID()
    try await store.beginRecording(original, runID: runID, resuming: true)
    var resumed = original
    resumed.status = .recording
    resumed.transcriptTokens.append(contentsOf: Self.tokens(3, offset: 200))
    try await store.save(resumed, runID: runID)
    try Data("damaged by a crash".utf8).write(to: transcriptURL)

    let relaunched = MeetingSessionStore(rootDirectory: root)
    let summary = try #require(await relaunched.loadAll().first)
    #expect(!summary.isTranscriptLoaded)
    let restored = try #require(
      await relaunched.discardRecording(summary, runID: runID, resuming: true)
    )
    #expect(restored == original)
    #expect(try Data(contentsOf: transcriptURL) == earlierTranscript)
    #expect(try Data(contentsOf: manifestURL) == earlierManifest)
    #expect(try await relaunched.loadTranscript(for: original.id) == original.transcriptTokens)
    #expect(!FileManager.default.fileExists(
      atPath: folder.appendingPathComponent(".resume-checkpoint.json").path
    ))
  }

  @Test func mcpReaderPrefersAValidTranscriptAndFallsBackToInlineTokens() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let withValid = Self.meeting(tokenCount: 4)
    let withDamaged = Self.meeting(tokenCount: 6, startedAt: Date(timeIntervalSince1970: 1_000))
    let validFolder = try Self.writeLegacy(withValid, in: root)
    let damagedFolder = try Self.writeLegacy(withDamaged, in: root)
    let newer = Self.tokens(9, offset: 40)
    try Self.encoder.encode(MeetingTranscriptFile(sessionID: withValid.id, tokens: newer))
      .write(to: validFolder.appendingPathComponent("transcript.json"))
    try Data("damaged".utf8).write(to: damagedFolder.appendingPathComponent("transcript.json"))

    let reader = MCPMeetingReader(rootDirectory: root)
    #expect(await reader.session(id: withValid.id)?.transcriptTokens == newer)
    #expect(await reader.session(id: withDamaged.id)?.transcriptTokens
      == withDamaged.transcriptTokens)
    let store = MeetingSessionStore(rootDirectory: root)
    #expect(try await store.loadTranscript(for: withValid.id) == newer)
    #expect(try await store.loadTranscript(for: withDamaged.id) == withDamaged.transcriptTokens)
  }

  // MARK: - Truncation guard

  @Test func savingAnUnloadedMeetingNeverTouchesItsTranscript() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 25)
    try await store.save(session)
    let transcriptURL = root.appendingPathComponent(session.id.uuidString)
      .appendingPathComponent("transcript.json")
    let transcriptBytes = try Data(contentsOf: transcriptURL)

    var summary = try #require(await store.loadAll().first)
    summary.title = "Edited from the Timeline"
    summary.attendees = ["Alex"]
    try await store.save(summary)
    // Even tokens put on a summary by mistake are not written without a real load.
    summary.transcriptTokens = Self.tokens(1, offset: 900)
    try await store.save(summary)

    #expect(try Data(contentsOf: transcriptURL) == transcriptBytes)
    #expect(try await store.loadTranscript(for: session.id) == session.transcriptTokens)
    let relisted = try #require(await store.loadAll().first)
    #expect(relisted.title == "Edited from the Timeline")
    #expect(relisted.transcriptSummary.tokenCount == 25)
  }

  @Test func anUnloadedMeetingCannotBeEncodedAsAFullRecord() throws {
    let summary = Self.meeting(tokenCount: 3).summarized()
    #expect(throws: EncodingError.self) { try JSONEncoder().encode(summary) }
    let full = try Self.decoder.decode(
      MeetingSession.self, from: Self.encoder.encode(Self.meeting(tokenCount: 3))
    )
    #expect(full.isTranscriptLoaded)
  }

  @Test func aMissingTranscriptIsAnErrorNotAnEmptyTranscript() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 4)
    let empty = Self.meeting(tokenCount: 0)
    try await store.save(session)
    try await store.save(empty)
    for id in [session.id, empty.id] {
      try FileManager.default.removeItem(
        at: root.appendingPathComponent(id.uuidString).appendingPathComponent("transcript.json")
      )
    }
    await #expect(throws: (any Error).self) { try await store.loadTranscript(for: session.id) }
    #expect(try await store.loadTranscript(for: empty.id).isEmpty)
    #expect(await MCPMeetingReader(rootDirectory: root).session(id: session.id) == nil)
  }

  // MARK: - Coordinator

  @Test @MainActor func coordinatorKeepsSummariesAndLoadsATranscriptOnDemand() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let split = Self.meeting(tokenCount: 30)
    let legacy = Self.meeting(tokenCount: 12, startedAt: Date(timeIntervalSince1970: 1_000))
    try await store.save(split)
    try Self.writeLegacy(legacy, in: root)
    let prompts = AsyncStream<String>.makeStream()
    let coordinator = try await Self.loadedCoordinator(store: store) { input, _, _ in
      prompts.continuation.yield(input.transcriptPlainText)
      return MeetingGeneratedNotes(title: nil, markdown: "## Summary")
    }
    #expect(coordinator.sessions.count == 2)
    #expect(coordinator.sessions.allSatisfy { !$0.isTranscriptLoaded })
    #expect(coordinator.sessions.allSatisfy { $0.transcriptTokens.isEmpty })

    let loaded = try #require(await coordinator.loadTranscript(for: legacy.id))
    #expect(loaded.transcriptTokens == legacy.transcriptTokens)
    #expect(coordinator.sessions.first { $0.id == legacy.id }?.isTranscriptLoaded == true)
    #expect(coordinator.sessions.first { $0.id == split.id }?.isTranscriptLoaded == false)

    // Regenerating notes (the Ask / AI notes path) reads the whole transcript first.
    await coordinator.regenerateNotes(for: split)
    var iterator = prompts.stream.makeAsyncIterator()
    #expect(await iterator.next() == split.transcriptPlainText)
    let saved = try await store.loadTranscript(for: split.id)
    #expect(saved == split.transcriptTokens)
  }

  // MARK: - MCP reader

  @Test func mcpReaderServesSplitAndLegacyMeetingsReadOnly() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let split = Self.meeting(tokenCount: 15)
    let legacy = Self.meeting(tokenCount: 9, startedAt: Date(timeIntervalSince1970: 1_000))
    try await MeetingSessionStore(rootDirectory: root).save(split)
    try Self.writeLegacy(legacy, in: root)
    let before = try Self.snapshot(root)

    let reader = MCPMeetingReader(rootDirectory: root)
    let summaries = await reader.summaries()
    #expect(summaries.map(\.id) == [split.id, legacy.id])
    #expect(summaries.allSatisfy { $0.hasTranscript })
    let servedSplit = try #require(await reader.session(id: split.id))
    let servedLegacy = try #require(await reader.session(id: legacy.id))
    #expect(servedSplit.transcriptTokens == split.transcriptTokens)
    #expect(servedLegacy.transcriptTokens == legacy.transcriptTokens)
    #expect(try Self.snapshot(root) == before, "the MCP reader changed a meeting folder")
  }

  // MARK: - Record sync

  @Test @MainActor func syncedRecordCarriesTheWholeTranscriptWithoutKeepingIt() async throws {
    let base = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appendingPathComponent("Meetings", isDirectory: true)
    let store = MeetingSessionStore(rootDirectory: root)
    let session = Self.meeting(tokenCount: 50)
    try await store.save(session)
    let coordinator = try await Self.loadedCoordinator(store: store)
    let local = MeetingSyncLocal(meetingsDirectory: root, coordinator: { coordinator })

    let listed = try #require(await local.list())
    #expect(listed.keys.sorted() == [session.id])
    let read = try #require(await local.read(session.id))
    #expect(read.record.transcriptTokens == session.transcriptTokens)
    #expect(read.record.isTranscriptLoaded)
    #expect(coordinator.sessions.first?.isTranscriptLoaded == false, "sync kept the transcript")
    #expect(coordinator.syncableSession(session.id, storedTranscript: nil) == nil)

    // The record another Mac (newer or older build) decodes: the full meeting, tokens inline.
    let envelope = try Self.encoder.encode(read.record)
    #expect(String(decoding: envelope, as: UTF8.self).contains("\"transcriptTokens\""))
    let decoded = try Self.decoder.decode(MeetingSession.self, from: envelope)
    var expected = session
    expected.audioFiles = []
    expected.exportedMarkdownPath = nil
    #expect(decoded == expected)
  }

  // MARK: - Recording, crash recovery and resume rollback

  @Test func liveSavesWriteBothFilesAndCrashRecoveryKeepsTheTranscript() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    var live = MeetingSession(title: "Live", recordingStartedAt: Date(), status: .recording)
    let runID = UUID()
    try await store.beginRecording(live, runID: runID, resuming: false)
    for batch in 0..<3 {
      live.transcriptTokens.append(contentsOf: Self.tokens(10, offset: batch * 10))
      #expect(try await store.save(live, runID: runID))
    }
    #expect(try await !store.save(live, runID: UUID()), "a stale run wrote")

    // The app stops here; the next launch marks it interrupted.
    let relaunched = MeetingSessionStore(rootDirectory: root)
    let recovered = try #require(await relaunched.loadAll().first)
    #expect(recovered.status == .interrupted)
    #expect(recovered.transcriptSummary.tokenCount == 30)
    #expect(try await relaunched.loadTranscript(for: live.id) == live.transcriptTokens)
  }

  @Test func discardedResumeOfASplitMeetingRestoresItsTranscript() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingSessionStore(rootDirectory: root)
    let original = Self.meeting(tokenCount: 8)
    try await store.save(original)
    let folder = root.appendingPathComponent(original.id.uuidString)
    let transcriptURL = folder.appendingPathComponent("transcript.json")
    let earlierTranscript = try Data(contentsOf: transcriptURL)

    let runID = UUID()
    try await store.beginRecording(original, runID: runID, resuming: true)
    var resumed = original
    resumed.status = .recording
    resumed.transcriptTokens.append(contentsOf: Self.tokens(5, offset: 100))
    try await store.save(resumed, runID: runID)
    #expect(try Data(contentsOf: transcriptURL) != earlierTranscript)

    let restored = try #require(
      await store.discardRecording(resumed, runID: runID, resuming: true)
    )
    #expect(restored == original)
    #expect(try Data(contentsOf: transcriptURL) == earlierTranscript)
    #expect(try await store.loadTranscript(for: original.id) == original.transcriptTokens)
  }

  @Test func discardedResumeOfALegacyMeetingRestoresTheInlineManifest() async throws {
    let root = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = Self.meeting(tokenCount: 6)
    let folder = try Self.writeLegacy(original, in: root)
    let legacyManifest = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
    let store = MeetingSessionStore(rootDirectory: root)

    let runID = UUID()
    try await store.beginRecording(original, runID: runID, resuming: true)
    var resumed = original
    resumed.status = .recording
    resumed.transcriptTokens.append(contentsOf: Self.tokens(4, offset: 50))
    try await store.save(resumed, runID: runID)
    #expect(FileManager.default.fileExists(
      atPath: folder.appendingPathComponent("transcript.json").path
    ))

    let restored = try #require(
      await store.discardRecording(resumed, runID: runID, resuming: true)
    )
    #expect(restored == original)
    #expect(!FileManager.default.fileExists(
      atPath: folder.appendingPathComponent("transcript.json").path
    ))
    #expect(try Data(contentsOf: folder.appendingPathComponent("manifest.json")) == legacyManifest)
    #expect(try await store.loadTranscript(for: original.id) == original.transcriptTokens)
  }

  // MARK: - Startup cost

  /// Deterministic: compares the bytes startup must read and the tokens it keeps, not time.
  /// The wall-clock figures are printed for the PR, never asserted.
  @Test func startupListingReadsAFractionOfTheBytesAndKeepsNoTokens() async throws {
    let base = try Self.makeRoot()
    defer { try? FileManager.default.removeItem(at: base) }
    let splitRoot = base.appendingPathComponent("split", isDirectory: true)
    let legacyRoot = base.appendingPathComponent("legacy", isDirectory: true)
    let meetingCount = 80
    let tokensPerMeeting = 1_500
    let splitStore = MeetingSessionStore(rootDirectory: splitRoot)
    for index in 0..<meetingCount {
      let meeting = Self.meeting(
        tokenCount: tokensPerMeeting,
        startedAt: Date(timeIntervalSince1970: 1_000_000 + Double(index) * 3_600)
      )
      try await splitStore.save(meeting)
      try Self.writeLegacy(meeting, in: legacyRoot)
    }

    let clock = ContinuousClock()
    let legacyStore = MeetingSessionStore(rootDirectory: legacyRoot)
    var legacyListed: [MeetingSession] = []
    let legacyTime = await clock.measure { legacyListed = await legacyStore.loadAll() }
    let freshSplitStore = MeetingSessionStore(rootDirectory: splitRoot)
    var splitListed: [MeetingSession] = []
    let splitTime = await clock.measure { splitListed = await freshSplitStore.loadAll() }

    #expect(splitListed.count == meetingCount)
    #expect(legacyListed.count == meetingCount)
    #expect(splitListed.map(\.transcriptTokens.count).reduce(0, +) == 0)
    #expect(splitListed.allSatisfy { $0.transcriptSummary.tokenCount == tokensPerMeeting })
    let splitBytes = try Self.manifestBytes(splitRoot)
    let legacyBytes = try Self.manifestBytes(legacyRoot)
    #expect(splitBytes * 20 < legacyBytes, "split \(splitBytes) B vs legacy \(legacyBytes) B")
    print("""
      MeetingStartupBenchmark meetings=\(meetingCount) tokensEach=\(tokensPerMeeting) \
      manifestBytes split=\(splitBytes) legacy=\(legacyBytes) \
      loadAll split=\(splitTime) legacy=\(legacyTime)
      """)
  }

  // MARK: - Helpers

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  private static func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MeetingTranscriptStorageTests-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private static func tokens(_ count: Int, offset: Int = 0) -> [MeetingTranscriptToken] {
    (0..<count).map { index in
      let position = offset + index
      return MeetingTranscriptToken(
        source: position.isMultiple(of: 3) ? .microphone : .systemAudio,
        startTime: Double(position),
        endTime: Double(position) + 0.8,
        text: " token \(position)",
        speaker: position.isMultiple(of: 3) ? nil : "\(position % 2 + 1)"
      )
    }
  }

  /// Whole seconds, since ISO 8601 dates drop fractions.
  private static func meeting(
    tokenCount: Int,
    startedAt: Date = Date(timeIntervalSince1970: 2_000)
  ) -> MeetingSession {
    MeetingSession(
      title: "Synthetic meeting",
      startedAt: startedAt,
      endedAt: startedAt.addingTimeInterval(1_800),
      recordedDuration: 1_800,
      status: .completed,
      transcriptTokens: tokens(tokenCount),
      notesMarkdown: "## Summary\n- Made-up decision",
      audioFiles: [],
      attendees: ["Alex", "Jamie"],
      speakerNames: ["system:1": "Alex"]
    )
  }

  /// A folder as builds before the split wrote it: tokens inline, no `transcript.json`.
  @discardableResult
  private static func writeLegacy(_ session: MeetingSession, in root: URL) throws -> URL {
    let folder = root.appendingPathComponent(session.id.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try encoder.encode(session).write(to: folder.appendingPathComponent("manifest.json"))
    return folder
  }

  private static func snapshot(_ root: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    while let url = enumerator?.nextObject() as? URL {
      var isDirectory: ObjCBool = false
      FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
      if !isDirectory.boolValue { result[url.path] = try Data(contentsOf: url) }
    }
    return result
  }

  private static func manifestBytes(_ root: URL) throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: root.path).reduce(0) { total, name in
      let url = root.appendingPathComponent(name).appendingPathComponent("manifest.json")
      return total + (try Data(contentsOf: url)).count
    }
  }

  @MainActor
  private static func loadedCoordinator(
    store: MeetingSessionStore,
    noteGenerator: ((MeetingSession, String, String) async throws -> MeetingGeneratedNotes)? = nil
  ) async throws -> MeetingCoordinator {
    let coordinator = noteGenerator.map { MeetingCoordinator(store: store, noteGenerator: $0) }
      ?? MeetingCoordinator(store: store)
    for _ in 0..<500 {
      if !coordinator.isLoadingSessions { return coordinator }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try #require(!coordinator.isLoadingSessions)
    return coordinator
  }
}
