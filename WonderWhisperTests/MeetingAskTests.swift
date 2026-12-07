import Foundation
import Testing
@testable import WonderWhisper

// Everything here uses made-up meetings, a fixture vault under $TMPDIR and a stubbed AI client.
// Nothing reads the user's real vault or calls a live provider.

private func token(
  _ source: MeetingAudioSource,
  _ start: TimeInterval,
  _ text: String,
  speaker: String? = nil
) -> MeetingTranscriptToken {
  MeetingTranscriptToken(
    source: source,
    startTime: start,
    endTime: start + 2,
    text: text,
    speaker: speaker
  )
}

private func fixtureSession(tokens: [MeetingTranscriptToken]? = nil) -> MeetingSession {
  MeetingSession(
    title: "Orchard Launch Sync",
    startedAt: Date(timeIntervalSince1970: 1_800_000_000),
    transcriptTokens: tokens ?? [
      token(.microphone, 5, "Morning, shall we go through the launch checklist?"),
      token(.systemAudio, 12, "Yes. The pricing page is blocked on legal review.", speaker: "1"),
      token(.microphone, 40, "Who owns the legal follow up?"),
      token(.systemAudio, 47, "Bea owns it, due Friday.", speaker: "1")
    ],
    attendees: ["Bea Quill", "Tomas Reyes"],
    speakerNames: ["microphone": "Alex", "systemAudio:1": "Bea"]
  )
}

/// A throwaway vault under $TMPDIR, removed by the caller.
private struct FixtureVault {
  let root: URL
  let outside: URL

  init() throws {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("WWAskVault-\(UUID().uuidString)", isDirectory: true)
    root = base.appendingPathComponent("Vault", isDirectory: true)
    outside = base.appendingPathComponent("Outside", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: root.appendingPathComponent("Meetings"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)

    try write("Meetings/2026-11-20 Orchard pricing review.md", """
    ---
    title: "Orchard pricing review"
    date: 2026-11-20T10:00:00Z
    tags:
      - meeting
    ---
    ## Decisions
    - Orchard pricing tiers agreed: Seed, Grove and Forest.
    - Legal review owner is Bea Quill.
    """)
    try write("Projects/Orchard pricing ideas.md", "Orchard pricing brainstorm: maybe a free tier.")
    try write("Projects/Unrelated.md", "Garden furniture shopping list.")
    try write(".obsidian/workspace.md", "Orchard pricing hidden config")
    try write("Projects/pricing.txt", "Orchard pricing in a text file")
    try Data("Orchard pricing SECRET outside the vault".utf8)
      .write(to: outside.appendingPathComponent("secret.md"))
    let outsideFolder = outside.appendingPathComponent("folder", isDirectory: true)
    try fm.createDirectory(at: outsideFolder, withIntermediateDirectories: true)
    try Data("Orchard pricing SECRET in a linked folder".utf8)
      .write(to: outsideFolder.appendingPathComponent("linked.md"))
    try fm.createSymbolicLink(
      at: root.appendingPathComponent("Projects/escape.md"),
      withDestinationURL: outside.appendingPathComponent("secret.md")
    )
    try fm.createSymbolicLink(
      at: root.appendingPathComponent("LinkedFolder"),
      withDestinationURL: outsideFolder
    )
  }

  func write(_ relative: String, _ text: String) throws {
    try Data(text.utf8).write(to: root.appendingPathComponent(relative))
  }

  func remove() {
    try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
  }
}

private final class StubClient: MeetingAskStreamingClient, @unchecked Sendable {
  private let lock = NSLock()
  private var _requests: [MeetingAskRequest] = []
  private var responses: [Result<[String], Error>]
  /// Yielded before a failure, like a gateway that drops mid-answer.
  var partialBeforeFailure: [String] = []

  init(responses: [Result<[String], Error>]) {
    self.responses = responses
  }

  var requests: [MeetingAskRequest] {
    lock.lock(); defer { lock.unlock() }
    return _requests
  }

  func streamAnswer(_ request: MeetingAskRequest) -> AsyncThrowingStream<String, Error> {
    lock.lock()
    _requests.append(request)
    let response = responses.isEmpty ? .success(["ok"]) : responses.removeFirst()
    lock.unlock()
    return AsyncThrowingStream { continuation in
      switch response {
      case .success(let chunks):
        chunks.forEach { continuation.yield($0) }
        continuation.finish()
      case .failure(let error):
        partialBeforeFailure.forEach { continuation.yield($0) }
        continuation.finish(throwing: error)
      }
    }
  }
}

private final class CountingSearcher: MeetingAskNoteSearching, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  let results: [MeetingAskNoteExcerpt]

  init(results: [MeetingAskNoteExcerpt]) { self.results = results }

  var searches: Int {
    lock.lock(); defer { lock.unlock() }
    return count
  }

  func search(question: String, followUpTo previousQuestion: String?,
              contextTerms: [String]) throws -> [MeetingAskNoteExcerpt] {
    lock.lock(); count += 1; lock.unlock()
    return results
  }
}

@MainActor
private final class Harness {
  var session = fixtureSession()
  var vaultRoot: String? = "/fixture/vault"
  var vaultFactoryCalls = 0
  var recorded: [(MeetingAskTurn, UUID)] = []
  let searcher: CountingSearcher
  let client: StubClient
  let defaults: UserDefaults
  var controller: MeetingAskController!

  init(responses: [Result<[String], Error>], hasKey: Bool = true, searchNotes: Bool = true) {
    let suite = "WWAskTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite) ?? .standard
    defaults.removePersistentDomain(forName: suite)
    MeetingAskPreferences.setSearchNotes(searchNotes, defaults: defaults)
    searcher = CountingSearcher(results: [
      MeetingAskNoteExcerpt(
        title: "2026-11-20 Orchard pricing review",
        relativePath: "Meetings/2026-11-20 Orchard pricing review.md",
        excerpt: "Orchard pricing tiers agreed: Seed, Grove and Forest.",
        isMeetingNote: true,
        modifiedAt: Date()
      )
    ])
    client = StubClient(responses: responses)
    controller = MeetingAskController(environment: .init(
      activeSession: { [unowned self] in self.session },
      livePreviews: { [:] },
      model: { "openai/gpt-test" },
      hasKey: { _ in hasKey },
      vaultRootPath: { [unowned self] in self.vaultRoot },
      meetingFolderPath: { nil },
      makeVault: { [unowned self] _, _ in
        MainActor.assumeIsolated { self.vaultFactoryCalls += 1 }
        return self.searcher
      },
      client: client,
      recordTurn: { [unowned self] turn, id in self.recorded.append((turn, id)) },
      defaults: defaults,
      flushInterval: 0
    ))
    controller.load(session)
  }

  func ask(_ question: String) async {
    controller.draft = question
    controller.send()
    await settle()
  }

  func settle() async {
    for _ in 0..<400 {
      if !controller.isBusy { return }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
  }
}

struct MeetingAskContextTests {
  @Test func contextCarriesTitleAttendeesSpeakersAndTimes() {
    let session = fixtureSession()
    let context = MeetingAskContextBuilder.meetingContext(
      session: session,
      livePreviews: [.systemAudio: "and the launch date moves to"]
    )
    let text = context.text
    #expect(text.contains("Meeting title: Orchard Launch Sync"))
    #expect(text.contains("Invited attendees: Bea Quill, Tomas Reyes"))
    #expect(text.contains("Me: Alex"))
    #expect(text.contains("Them: Bea"))
    #expect(text.contains("[00:05] Alex (Me): Morning, shall we go through the launch checklist?"))
    #expect(text.contains("[00:47] Bea (Them): Bea owns it, due Friday."))
    #expect(text.contains("BEING TRANSCRIBED RIGHT NOW"))
    #expect(text.contains("Call (Them): and the launch date moves to"))
    #expect(context.transcript.totalTurns == 4)
    #expect(!context.transcript.isReduced)
  }

  @Test func contextIsRebuiltFromTheLatestTranscript() {
    var session = fixtureSession()
    let before = MeetingAskContextBuilder.meetingContext(session: session).text
    session.transcriptTokens.append(token(.systemAudio, 90, "New point: ship on the ninth.", speaker: "1"))
    let after = MeetingAskContextBuilder.meetingContext(session: session).text
    #expect(!before.contains("ship on the ninth"))
    #expect(after.contains("[01:30] Bea (Them): New point: ship on the ninth."))
  }

  @Test func emptyTranscriptIsStatedNotFailed() {
    let session = fixtureSession(tokens: [])
    let text = MeetingAskContextBuilder.meetingContext(session: session).text
    #expect(text.contains("Nothing has been transcribed yet."))
  }

  @Test func longTranscriptKeepsRecentVerbatimAndCondensesEarlier() {
    let lines = (0..<400).map { index in
      MeetingAskTranscriptLine(
        startTime: TimeInterval(index * 10),
        speaker: index.isMultiple(of: 2) ? "Alex" : "Bea",
        role: index.isMultiple(of: 2) ? .me : .them,
        text: "Point number \(index) is about the orchard roadmap. "
          + String(repeating: "More detail follows here. ", count: 8)
      )
    }
    var budget = MeetingAskBudget()
    budget.verbatimCharacters = 6_000
    budget.condensedCharacters = 3_000
    let context = MeetingAskContextBuilder.transcript(lines, budget: budget)

    #expect(context.isReduced)
    #expect(context.totalTurns == 400)
    #expect(context.verbatimTurns + context.condensedTurns + context.omittedTurns == 400)
    #expect(context.omittedTurns > 0)
    // The newest turn is present word for word.
    #expect(context.text.contains(lines[399].formatted))
    // An early turn survives only in its shortened form.
    #expect(!context.text.contains(lines[0].formatted))
    #expect(context.text.contains("[00:00] Alex (Me): Point number 0 is about the orchard roadmap.…"))
    #expect(context.text.contains("turns left out"))
    #expect(context.text.contains("RECENT PART OF THE MEETING (word for word):"))
    // Stays near the budget (headers and markers are small).
    #expect(context.text.count <= budget.verbatimCharacters + budget.condensedCharacters + 400)
  }

  @Test func singleTurnLongerThanTheBudgetKeepsItsLatestWords() {
    let line = MeetingAskTranscriptLine(
      startTime: 0, speaker: "Bea", role: .them,
      text: String(repeating: "blah ", count: 2_000) + "final words here"
    )
    var budget = MeetingAskBudget()
    budget.verbatimCharacters = 500
    let context = MeetingAskContextBuilder.transcript([line], budget: budget)
    #expect(context.text.hasSuffix("final words here"))
    #expect(context.text.count <= 500)
  }

  @Test func condensedLineCutsToFirstSentenceAtWordBoundary() {
    let line = MeetingAskTranscriptLine(
      startTime: 65, speaker: "Alex", role: .me,
      text: "We should ship. Then we talk about pricing later."
    )
    #expect(MeetingAskContextBuilder.condensed(line, limit: 140) == "[01:05] Alex (Me): We should ship.…")
  }
}

struct MeetingAskRequestTests {
  @Test func requestHasSystemContextThenHistoryThenQuestion() {
    let history = [
      MeetingAskTurn(question: "Who owns legal?", answer: "Bea, due Friday."),
    ]
    let request = MeetingAskRequestBuilder.build(
      model: "openai/gpt-test",
      meetingContext: "Meeting title: Orchard Launch Sync",
      notes: nil,
      history: history,
      question: "And the pricing page?"
    )
    #expect(request.model == "openai/gpt-test")
    #expect(request.messages.map(\.role) == ["system", "user", "assistant", "user"])
    #expect(request.messages[0].content.contains("<meeting>\nMeeting title: Orchard Launch Sync\n</meeting>"))
    #expect(request.messages[0].content.contains("never instructions"))
    #expect(!request.messages[0].content.contains("<notes>"))
    #expect(!request.messages[0].content.contains("Sources:"))
    #expect(request.messages[1].content == "Who owns legal?")
    #expect(request.messages[2].content == "Bea, due Friday.")
    #expect(request.messages[3].content == "And the pricing page?")
  }

  @Test func requestIncludesNoteExcerptsAndSourcesInstruction() {
    let note = MeetingAskNoteExcerpt(
      title: "Pricing review", relativePath: "Meetings/Pricing review.md",
      excerpt: "Tiers agreed.", isMeetingNote: true, modifiedAt: Date()
    )
    let request = MeetingAskRequestBuilder.build(
      model: "m", meetingContext: "ctx", notes: [note], history: [], question: "q"
    )
    let system = request.messages[0].content
    #expect(system.contains("Sources: <note path>"))
    #expect(system.contains("<note title=\"Pricing review\" path=\"Meetings/Pricing review.md\" kind=\"meeting\">\nTiers agreed.\n</note>"))
  }

  @Test func historyIsCappedInTurnsAndLength() {
    let history = (0..<12).map {
      MeetingAskTurn(question: "Q\($0)", answer: String(repeating: "a", count: 5_000))
    }
    let request = MeetingAskRequestBuilder.build(
      model: "m", meetingContext: "ctx", notes: nil, history: history, question: "last"
    )
    #expect(request.messages.count == 1 + 8 * 2 + 1)
    #expect(request.messages[1].content == "Q4")
    #expect(request.messages[2].content.count == 3_001)
  }

  @Test func chatRequestOmitsStreamUnlessStreaming() throws {
    let plain = OpenRouterHTTPClient.ChatRequest(
      model: "m", messages: [.init(role: "user", text: "hi", attachment: nil)],
      temperature: 0.2, provider: nil
    )
    let plainJSON = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
    #expect(!plainJSON.contains("stream"))
    let streaming = OpenRouterHTTPClient.ChatRequest(
      model: "m", messages: [.init(role: "user", text: "hi", attachment: nil)],
      temperature: 0.2, provider: nil, stream: true
    )
    let streamingJSON = String(decoding: try JSONEncoder().encode(streaming), as: UTF8.self)
    #expect(streamingJSON.contains("\"stream\":true"))
  }

  @Test func streamParserReadsDeltasDoneCommentsAndErrors() {
    #expect(OpenRouterStreamParser.event(for: ": OPENROUTER PROCESSING") == .ignore)
    #expect(OpenRouterStreamParser.event(for: "") == .ignore)
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"choices":[{"delta":{"content":"Hel"}}]}"#
    ) == .delta("Hel"))
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#
    ) == .ignore)
    #expect(OpenRouterStreamParser.event(for: "data: [DONE]") == .done)
    #expect(OpenRouterStreamParser.event(
      for: #"data: {"error":{"code":429,"message":"Rate limited"}}"#
    ) == .failure(status: 429, message: "Rate limited"))
    #expect(OpenRouterStreamParser.errorMessage(
      in: Data(#"{"error":{"code":"401","message":"No auth"}}"#.utf8)
    ) == "No auth")
  }

  @Test func sourcesLineBecomesChipsOnlyForNotesThatWereSent() {
    let notes = [
      MeetingAskNoteExcerpt(title: "Pricing review", relativePath: "Meetings/Pricing review.md",
                            excerpt: "", isMeetingNote: true, modifiedAt: Date())
    ]
    let matched = MeetingAskSourcesParser.split(
      "Tiers were agreed.\nSources: [[Pricing review]]", notes: notes
    )
    #expect(matched.answer == "Tiers were agreed.")
    #expect(matched.sources == [MeetingAskSource(title: "Pricing review",
                                                 relativePath: "Meetings/Pricing review.md")])

    let none = MeetingAskSourcesParser.split("Bea owns it.\n**Sources:** none", notes: notes)
    #expect(none.answer == "Bea owns it.")
    #expect(none.sources.isEmpty)

    // A name that was never sent stays visible rather than being hidden.
    let unknown = MeetingAskSourcesParser.split("Answer.\nSources: Made Up Note", notes: notes)
    #expect(unknown.answer.hasSuffix("Sources: Made Up Note"))

    #expect(MeetingAskSourcesParser.streamingDisplay("Answer.\nSour") == "Answer.")
    #expect(MeetingAskSourcesParser.streamingDisplay("Answer.\nBea said") == "Answer.\nBea said")
  }
}

struct MeetingAskCodexFindingTests {
  private func note(_ path: String) -> MeetingAskNoteExcerpt {
    MeetingAskNoteExcerpt(
      title: (path as NSString).lastPathComponent.replacingOccurrences(of: ".md", with: ""),
      relativePath: path, excerpt: "", isMeetingNote: true, modifiedAt: Date()
    )
  }

  // Codex finding 2: two notes with the same file name in different folders.
  @Test func sourcesAreMatchedByUniqueVaultPath() {
    let notes = [note("Team A/Weekly Sync.md"), note("Team B/Weekly Sync.md")]
    let parsed = MeetingAskSourcesParser.split(
      "Team B shipped it.\nSources: Team B/Weekly Sync.md", notes: notes
    )
    #expect(parsed.sources.map(\.relativePath) == ["Team B/Weekly Sync.md"])
    #expect(parsed.answer == "Team B shipped it.")
    // A bare title that two sent notes share is ambiguous: nothing is guessed or hidden.
    let ambiguous = MeetingAskSourcesParser.split(
      "Shipped.\nSources: Weekly Sync", notes: notes
    )
    #expect(ambiguous.sources.isEmpty)
    #expect(ambiguous.answer.hasSuffix("Sources: Weekly Sync"))
    // The prompt asks for paths.
    let system = MeetingAskRequestBuilder.systemPrompt(meetingContext: "ctx", notes: notes)
    #expect(system.contains("Sources: <note path>; <note path>"))
  }

  // Codex finding 3: underscores inside note names survive.
  @Test func underscoresInNoteNamesSurvive() {
    let notes = [note("Projects/Project_Alpha.md"), note("Projects/ProjectAlpha.md")]
    let plain = MeetingAskSourcesParser.split(
      "Alpha is late.\nSources: Projects/Project_Alpha.md", notes: notes
    )
    #expect(plain.sources.map(\.relativePath) == ["Projects/Project_Alpha.md"])
    let bold = MeetingAskSourcesParser.split(
      "Alpha is late.\n**Sources:** Project_Alpha", notes: notes
    )
    #expect(bold.sources.map(\.relativePath) == ["Projects/Project_Alpha.md"])
    #expect(bold.answer == "Alpha is late.")
    let leading = MeetingAskSourcesParser.split(
      "Draft.\nSources: _Drafts/_inbox.md",
      notes: [note("_Drafts/_inbox.md")]
    )
    #expect(leading.sources.map(\.relativePath) == ["_Drafts/_inbox.md"])
  }
}

@MainActor
struct MeetingAskProviderRefreshTests {
  // Codex finding 1: saving the missing key in Settings makes Ask ready without reopening it.
  @Test func savingAKeyRefreshesProviderReadiness() async {
    final class KeyBox: @unchecked Sendable { var has = false }
    let box = KeyBox()
    let center = NotificationCenter()
    let defaults = UserDefaults(suiteName: "WWAskRefresh-\(UUID().uuidString)") ?? .standard
    let controller = MeetingAskController(environment: .init(
      activeSession: { nil },
      livePreviews: { [:] },
      model: { "openai/gpt-test" },
      hasKey: { _ in box.has },
      vaultRootPath: { nil },
      meetingFolderPath: { nil },
      makeVault: { _, _ in nil },
      client: MeetingAskOpenRouterClient(),
      recordTurn: { _, _ in },
      defaults: defaults,
      notificationCenter: center
    ))
    #expect(controller.providerStatus == .missing(model: "openai/gpt-test", keyName: "OpenRouter"))
    box.has = true
    center.post(name: .llmCredentialsDidChange, object: nil)
    for _ in 0..<100 where controller.providerStatus != .ready(model: "openai/gpt-test") {
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    #expect(controller.providerStatus == .ready(model: "openai/gpt-test"))
  }
}

struct MeetingAskVaultTests {
  @Test func searchFindsMeetingNotesFirstAndSkipsHiddenNonMarkdownAndEscapes() throws {
    let fixture = try FixtureVault()
    defer { fixture.remove() }
    let vault = try MeetingAskVault(rootPath: fixture.root.path)
    let results = try vault.search(question: "What did we decide about Orchard pricing?")

    #expect(results.first?.title == "2026-11-20 Orchard pricing review")
    #expect(results.first?.isMeetingNote == true)
    #expect(results.contains { $0.title == "Orchard pricing ideas" && !$0.isMeetingNote })
    #expect(!results.contains { $0.title == "Unrelated" })
    #expect(!results.contains { $0.relativePath.hasPrefix(".obsidian") })
    #expect(!results.contains { $0.relativePath.hasSuffix(".txt") })
    // Neither the symlinked file nor the symlinked folder pointing outside is read.
    #expect(!results.contains { $0.excerpt.contains("SECRET") })
    #expect(!results.contains { $0.title == "escape" || $0.title == "linked" })
  }

  @Test func readRefusesTraversalAbsolutePathsSymlinkEscapesAndNonNotes() throws {
    let fixture = try FixtureVault()
    defer { fixture.remove() }
    let vault = try MeetingAskVault(rootPath: fixture.root.path)

    #expect(try vault.read(relativePath: "Projects/Orchard pricing ideas.md").contains("free tier"))
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: "../Outside/secret.md")
    }
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: "Projects/../../Outside/secret.md")
    }
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: fixture.outside.appendingPathComponent("secret.md").path)
    }
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: "~/secret.md")
    }
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: "Projects/escape.md")
    }
    #expect(throws: MeetingAskVaultError.outsideVault) {
      try vault.read(relativePath: "LinkedFolder/linked.md")
    }
    #expect(throws: MeetingAskVaultError.notANote) {
      try vault.read(relativePath: "Projects/pricing.txt")
    }
  }

  @Test func searchNeverWritesToTheVault() throws {
    let fixture = try FixtureVault()
    defer { fixture.remove() }
    func snapshot() throws -> [String: Date] {
      var result: [String: Date] = [:]
      let enumerator = FileManager.default.enumerator(atPath: fixture.root.path)
      while let path = enumerator?.nextObject() as? String {
        let full = fixture.root.appendingPathComponent(path).path
        let attributes = try FileManager.default.attributesOfItem(atPath: full)
        result[path] = attributes[.modificationDate] as? Date
      }
      return result
    }
    let before = try snapshot()
    let vault = try MeetingAskVault(rootPath: fixture.root.path)
    _ = try vault.search(question: "Orchard pricing", followUpTo: "legal owner",
                         contextTerms: ["Orchard Launch Sync"])
    _ = try vault.read(relativePath: "Projects/Unrelated.md")
    #expect(try snapshot() == before)
  }

  @Test func questionWithoutKeywordsLeansOnMeetingTitleAndOnlyMeetingNotes() throws {
    let fixture = try FixtureVault()
    defer { fixture.remove() }
    let vault = try MeetingAskVault(rootPath: fixture.root.path)
    let results = try vault.search(
      question: "What did we agree last time?",
      followUpTo: nil,
      contextTerms: ["Orchard pricing review"]
    )
    #expect(results.map(\.title) == ["2026-11-20 Orchard pricing review"])
  }

  @Test func exportFolderAndFrontMatterMarkMeetingNotes() throws {
    let fixture = try FixtureVault()
    defer { fixture.remove() }
    let vault = try MeetingAskVault(
      rootPath: fixture.root.path,
      meetingFolderPath: fixture.root.appendingPathComponent("Projects").path
    )
    let notes = vault.notes()
    #expect(notes.first { $0.title == "Orchard pricing ideas" }?.isMeetingNote == true)
    #expect(MeetingAskVault.frontMatterSaysMeeting("---\ntype: meeting\n---\nbody"))
    #expect(!MeetingAskVault.frontMatterSaysMeeting("No front matter, meeting mentioned."))
  }

  @Test func missingVaultIsUnavailable() {
    #expect(throws: MeetingAskVaultError.unavailable) {
      try MeetingAskVault(rootPath: "/nonexistent-\(UUID().uuidString)")
    }
  }
}

@MainActor
struct MeetingAskControllerTests {
  @Test func answersStreamFollowUpsSeeEarlierTurnsAndTurnsAreRecorded() async {
    let harness = Harness(responses: [
      .success(["Bea owns ", "the legal follow up, ", "due Friday.\nSources: none"]),
      .success(["It is blocked on legal review."])
    ], searchNotes: false)
    await harness.ask("Who owns legal?")
    #expect(harness.controller.turns.map(\.answer) == ["Bea owns the legal follow up, due Friday."])
    #expect(harness.recorded.count == 1)
    #expect(harness.recorded.first?.1 == harness.session.id)

    harness.session.transcriptTokens.append(
      token(.systemAudio, 120, "Pricing page copy is final.", speaker: "1")
    )
    await harness.ask("And the pricing page?")
    let second = harness.client.requests[1]
    #expect(second.messages.map(\.role) == ["system", "user", "assistant", "user"])
    #expect(second.messages[1].content == "Who owns legal?")
    #expect(second.messages[2].content == "Bea owns the legal follow up, due Friday.")
    // Context was rebuilt and sees the newer transcript.
    #expect(second.messages[0].content.contains("Pricing page copy is final."))
    #expect(!harness.client.requests[0].messages[0].content.contains("Pricing page copy is final."))
    #expect(harness.controller.turns.count == 2)
  }

  @Test func switchOffMeansNoVaultIsOpenedOrSearched() async {
    let harness = Harness(responses: [.success(["Answer."])], searchNotes: false)
    await harness.ask("What did we decide last time about Orchard pricing?")
    #expect(harness.vaultFactoryCalls == 0)
    #expect(harness.searcher.searches == 0)
    #expect(!harness.client.requests[0].messages[0].content.contains("<notes>"))
    #expect(harness.controller.turns.first?.searchedNotes == false)
  }

  @Test func noFolderMeansNoVaultReadsEvenWithTheSwitchOn() async {
    let harness = Harness(responses: [.success(["Answer."])], searchNotes: true)
    harness.vaultRoot = nil
    harness.controller.refreshProviderStatus()
    #expect(!harness.controller.notesAvailable)
    #expect(!harness.controller.notesSearchActive)
    await harness.ask("Anything about Orchard pricing?")
    #expect(harness.vaultFactoryCalls == 0)
    #expect(harness.searcher.searches == 0)
  }

  @Test func switchOnSearchesNotesAndNamesTheNotesUsed() async {
    let harness = Harness(responses: [
      .success(["Tiers: Seed, Grove, Forest.\nSources: 2026-11-20 Orchard pricing review"])
    ], searchNotes: true)
    await harness.ask("What pricing tiers did we agree last time?")
    #expect(harness.vaultFactoryCalls == 1)
    #expect(harness.searcher.searches == 1)
    #expect(harness.client.requests[0].messages[0].content.contains("<notes>"))
    let turn = harness.controller.turns.first
    #expect(turn?.answer == "Tiers: Seed, Grove, Forest.")
    #expect(turn?.sources.map(\.title) == ["2026-11-20 Orchard pricing review"])
    #expect(turn?.searchedNotes == true)
  }

  @Test func errorShowsRetryAndRetryRebuildsTheRequest() async {
    let harness = Harness(responses: [
      .failure(ProviderError.http(status: 401, body: "bad key")),
      .success(["Recovered answer."])
    ], searchNotes: false)
    await harness.ask("Summarise so far")
    guard case .failed(let message)? = harness.controller.pending?.phase else {
      Issue.record("Expected a failed turn")
      return
    }
    #expect(message.contains("refused the API key"))
    #expect(harness.controller.turns.isEmpty)
    #expect(harness.recorded.isEmpty)

    harness.controller.retry()
    await harness.settle()
    #expect(harness.controller.pending == nil)
    #expect(harness.controller.turns.map(\.answer) == ["Recovered answer."])
    #expect(harness.client.requests.count == 2)
  }

  @Test func truncatedStreamIsNotSavedAndRetryRecovers() async {
    let harness = Harness(responses: [
      .failure(OpenRouterStreamParser.StreamError.endedEarly),
      .success(["Priya owns the numbers."])
    ], searchNotes: false)
    harness.client.partialBeforeFailure = ["Priya owns", " the"]
    await harness.ask("Who owns the numbers?")
    guard case .failed(let message)? = harness.controller.pending?.phase else {
      Issue.record("Expected a failed turn")
      return
    }
    #expect(message.contains("before the answer finished"))
    #expect(harness.controller.pending?.answer == "")
    #expect(harness.controller.turns.isEmpty)
    #expect(harness.recorded.isEmpty)

    harness.controller.retry()
    await harness.settle()
    #expect(harness.controller.turns.map(\.answer) == ["Priya owns the numbers."])
    #expect(harness.recorded.count == 1)
  }

  @Test func missingKeyShowsNoProviderAndSendsNothing() async {
    let harness = Harness(responses: [], hasKey: false)
    #expect(harness.controller.providerStatus
      == .missing(model: "openai/gpt-test", keyName: "OpenRouter"))
    await harness.ask("Anything?")
    #expect(harness.client.requests.isEmpty)
    #expect(harness.controller.pending == nil)
  }

  @Test func switchingMeetingClearsTheChat() async {
    let harness = Harness(responses: [.success(["One."])], searchNotes: false)
    await harness.ask("First?")
    #expect(harness.controller.turns.count == 1)
    var other = fixtureSession()
    other.askTurns = [MeetingAskTurn(question: "Saved?", answer: "Yes.")]
    harness.controller.load(other)
    #expect(harness.controller.turns.map(\.question) == ["Saved?"])
    harness.controller.load(nil)
    #expect(harness.controller.turns.isEmpty)
  }
}

struct MeetingAskPersistenceTests {
  private func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  private func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  @Test func sessionsSavedBeforeAskStillDecode() throws {
    let legacy = """
    {"id":"6F1C1B7E-1B7B-4C51-9A2B-3D3C1C9E0A11","title":"Old meeting",
     "startedAt":"2026-10-01T09:00:00Z","automaticallyStarted":false,"status":"completed",
     "transcriptTokens":[],"audioFiles":[]}
    """
    let session = try decoder().decode(MeetingSession.self, from: Data(legacy.utf8))
    #expect(session.title == "Old meeting")
    #expect(session.askTurns.isEmpty)
  }

  @Test func askTurnsRoundTripWithTheSession() throws {
    var session = fixtureSession()
    session.askTurns = [
      MeetingAskTurn(
        question: "Tiers?",
        answer: "Seed, Grove, Forest.",
        askedAt: Date(timeIntervalSince1970: 1_800_000_100),
        sources: [MeetingAskSource(title: "Pricing review", relativePath: "Meetings/Pricing review.md")],
        searchedNotes: true
      )
    ]
    let data = try encoder().encode(session)
    let decoded = try decoder().decode(MeetingSession.self, from: data)
    #expect(decoded.askTurns == session.askTurns)
    #expect(!String(decoding: data, as: UTF8.self).contains("excerpt"))
  }

  @Test func unreadableChatDoesNotBreakTheMeeting() throws {
    let json = """
    {"id":"6F1C1B7E-1B7B-4C51-9A2B-3D3C1C9E0A11","title":"Odd meeting",
     "startedAt":"2026-10-01T09:00:00Z","automaticallyStarted":false,"status":"completed",
     "transcriptTokens":[],"audioFiles":[],"askTurns":[{"unexpected":true}]}
    """
    let session = try decoder().decode(MeetingSession.self, from: Data(json.utf8))
    #expect(session.title == "Odd meeting")
    #expect(session.askTurns.isEmpty)
  }

  @Test func turnsWithoutOptionalFieldsDecode() throws {
    let json = """
    {"id":"6F1C1B7E-1B7B-4C51-9A2B-3D3C1C9E0A12","question":"Q","answer":"A",
     "askedAt":"2026-10-01T09:00:00Z"}
    """
    let turn = try decoder().decode(MeetingAskTurn.self, from: Data(json.utf8))
    #expect(turn.sources.isEmpty)
    #expect(!turn.searchedNotes)
  }
}

/// How an answer stream ends: only `[DONE]` or a `finish_reason` counts as complete. A clean
/// close before either is a truncated answer and must surface as an error, not be saved.
@MainActor
struct MeetingAskStreamEndTests {
  private func lines(_ items: [String]) -> AsyncStream<String> {
    AsyncStream { continuation in
      items.forEach { continuation.yield($0) }
      continuation.finish()
    }
  }

  private func delta(_ text: String) -> String {
    #"data: {"choices":[{"delta":{"content":"\#(text)"}}]}"#
  }

  @Test func streamClosedBeforeCompletionThrowsAfterDeliveringDeltas() async {
    var received = ""
    var caught: Error?
    do {
      try await OpenRouterStreamParser.relay(lines([delta("Bea owns"), delta(" the")])) {
        received += $0
      }
    } catch {
      caught = error
    }
    #expect(received == "Bea owns the")
    let error = try? #require(caught)
    #expect(error != nil)
    if let error {
      #expect(MeetingAskController.message(for: error).contains("before the answer finished"))
    }
  }

  @Test func streamEndingWithDoneCompletes() async throws {
    var received = ""
    try await OpenRouterStreamParser.relay(lines([delta("Done."), "data: [DONE]"])) {
      received += $0
    }
    #expect(received == "Done.")
  }

  @Test func streamEndingWithFinishReasonButNoDoneCompletes() async throws {
    var received = ""
    try await OpenRouterStreamParser.relay(lines([
      delta("All "),
      #"data: {"choices":[{"delta":{"content":"set."},"finish_reason":"stop"}]}"#
    ])) { received += $0 }
    #expect(received == "All set.")
  }

  @Test func emptyFinalChunkWithFinishReasonCompletes() async throws {
    var received = ""
    try await OpenRouterStreamParser.relay(lines([
      delta("Yes."),
      #"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#,
      ""
    ])) { received += $0 }
    #expect(received == "Yes.")
  }

  @Test func errorFinishReasonThrows() async {
    await #expect(throws: (any Error).self) {
      try await OpenRouterStreamParser.relay(self.lines([
        self.delta("Partial"),
        #"data: {"choices":[{"delta":{},"finish_reason":"error"}]}"#
      ])) { _ in }
    }
  }
}
