import Foundation
import Testing
@testable import WonderWhisper

/// The Soniox V6 `context` object: `general` facts for meetings and dictation, the user's own
/// vocabulary in place of fixed terms, and the 10,000-character budget.
@Suite(.serialized)
struct SonioxContextTests {
  private typealias Entry = SonioxContext.GeneralEntry
  private typealias FakeRecorder = DictationControllerSessionTests.FakeRecorder
  private typealias FakeInserter = DictationControllerSessionTests.FakeInserter
  private static let testKey = "test-soniox-context-key"

  private static func json(_ message: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(message.utf8))
    return try #require(object as? [String: Any])
  }

  private static func general(_ context: [String: Any]) -> [[String: String]]? {
    context["general"] as? [[String: String]]
  }

  private static func pairs(_ entries: [Entry]) -> [[String: String]] {
    entries.map { ["key": $0.key, "value": $0.value] }
  }

  // MARK: - Meetings

  @Test func meetingGeneralUsesTitlePeopleOrganisationsAndUserName() {
    let general = SonioxContext.meetingGeneral(
      title: "  Quarterly   roadmap ",
      titleIsPlaceholder: false,
      userName: "Dane",
      attendees: ["dane", "Priya Shah", "Ada <ada@Example.com>", "Priya Shah", " "],
      meetingApp: "Zoom"
    )
    let context = SonioxContext(general: general)
    #expect(context.general == [
      Entry(key: "topic", value: "Quarterly roadmap"),
      Entry(key: "speaker on the microphone", value: "Dane"),
      Entry(key: "people", value: "Priya Shah, Ada <ada@Example.com>"),
      Entry(key: "organisations", value: "example.com"),
      Entry(key: "meeting app", value: "Zoom")
    ])
  }

  @Test func meetingGeneralWithoutMetadataIsEmptyAndPlaceholderTitlesAreSkipped() {
    #expect(SonioxContext.meetingGeneral(
      title: "Meeting — Mon, 7 Dec • 9:00 am",
      titleIsPlaceholder: true,
      userName: nil,
      attendees: [],
      meetingApp: nil
    ).isEmpty)

    let session = MeetingSession(title: "Zoom — Mon, 7 Dec • 9:00 am", detectedApp: "Zoom")
    let entries = MeetingCoordinator.sonioxGeneralContext(for: session, userName: nil)
    #expect(entries == [Entry(key: "meeting app", value: "Zoom")])

    let named = MeetingSession(
      title: "Design review",
      detectedApp: "Zoom",
      attendees: ["Priya Shah"]
    )
    #expect(MeetingCoordinator.sonioxGeneralContext(for: named, userName: "Dane") == [
      Entry(key: "topic", value: "Design review"),
      Entry(key: "speaker on the microphone", value: "Dane"),
      Entry(key: "people", value: "Priya Shah"),
      Entry(key: "meeting app", value: "Zoom")
    ])
  }

  @Test func meetingStreamsSendGeneralAndTermsTogether() async throws {
    let general = SonioxContext.meetingGeneral(
      title: "Design review",
      titleIsPlaceholder: false,
      userName: "Dane",
      attendees: ["Priya Shah"],
      meetingApp: nil
    )
    let terms = MeetingTranscriptionService.vocabularyTerms(
      participantNames: ["Dane", "Priya Shah"],
      customVocabulary: "Kubernetes",
      spellingCorrections: ""
    )
    for source in MeetingAudioSource.captureSources {
      let provider = await MeetingTranscriptionService.sonioxStreamProvider(
        source: source,
        terms: terms,
        general: general,
        apiKeyProvider: { Self.testKey },
        languageProvider: { "en" }
      )
      let config = try Self.json(try await provider.startRequest(apiKey: Self.testKey).message)
      let context = try #require(config["context"] as? [String: Any])
      #expect(Set(context.keys) == ["general", "terms"], "\(source)")
      #expect(context["terms"] as? [String] == ["Dane", "Priya Shah", "Kubernetes"])
      #expect(Self.general(context) == Self.pairs(general))
    }
  }

  @Test func meetingStreamWithoutMetadataSendsTermsOnly() async throws {
    let provider = await MeetingTranscriptionService.sonioxStreamProvider(
      source: .systemAudio,
      terms: ["Kubernetes"],
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" }
    )
    let config = try Self.json(try await provider.startRequest(apiKey: Self.testKey).message)
    let context = try #require(config["context"] as? [String: Any])
    #expect(Set(context.keys) == ["terms"])
    #expect(context["terms"] as? [String] == ["Kubernetes"])
  }

  // MARK: - Hard-coded terms

  @Test func meetingTermsComeOnlyFromParticipantsAndTheUsersVocabulary() {
    #expect(MeetingTranscriptionService.vocabularyTerms(
      participantNames: [],
      customVocabulary: "",
      spellingCorrections: ""
    ).isEmpty)

    let terms = MeetingTranscriptionService.vocabularyTerms(
      participantNames: ["Priya Shah"],
      customVocabulary: "Acme Cloud, Zeta",
      spellingCorrections: "cube cuddle -> kubectl"
    )
    #expect(terms == ["Priya Shah", "Acme Cloud", "Zeta", "kubectl"])
    for workplaceTerm in ["Hapana", "CORE", "OC", "BC", "INT", "Jira", "Linear", "Obsidian"] {
      #expect(!terms.contains(workplaceTerm), "\(workplaceTerm)")
    }
  }

  // MARK: - Dictation

  @Test func dictationGeneralHasTheUserAndTheActiveAppAndSkipsMissingValues() {
    #expect(SonioxContext.dictationGeneral(userName: "Dane", activeApp: "Notes") == [
      Entry(key: "speaker", value: "Dane"),
      Entry(key: "active app", value: "Notes")
    ])
    #expect(SonioxContext.dictationGeneral(userName: nil, activeApp: "Notes") == [
      Entry(key: "active app", value: "Notes")
    ])
    #expect(SonioxContext.dictationGeneral(userName: nil, activeApp: nil).isEmpty)
    #expect(SonioxContext(general: [Entry(key: "active app", value: "   ")]).jsonObject == nil)
  }

  @Test func dictationStartMessageCarriesSessionGeneralNextToVocabulary() async throws {
    let provider = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      vocabularyProvider: { "WonderWhisper" },
      languageProvider: { "en" },
      realtimeOptions: .dictation
    )
    await provider.setSessionGeneralContext(
      SonioxContext.dictationGeneral(userName: "Dane", activeApp: "Notes")
    )
    let config = try Self.json(try await provider.startRequest(apiKey: Self.testKey).message)
    let context = try #require(config["context"] as? [String: Any])
    #expect(context["terms"] as? [String] == ["WonderWhisper"])
    #expect(Self.general(context) == [
      ["key": "speaker", "value": "Dane"],
      ["key": "active app", "value": "Notes"]
    ])

    // The next session replaces the facts; it never inherits the previous app.
    await provider.setSessionGeneralContext([])
    let next = try Self.json(try await provider.startRequest(apiKey: Self.testKey).message)
    let nextContext = try #require(next["context"] as? [String: Any])
    #expect(Set(nextContext.keys) == ["terms"])
  }

  /// The controller reads the facts synchronously, once, and they reach the very first start
  /// message: nothing waits for a screen capture, which only begins after the stream.
  @Test func dictationStartSendsFactsInTheFirstMessageWithoutWaitingOnCapture() async throws {
    let server = try SonioxScriptedWebSocketServer { frame, reply in
      guard case .text(let text) = frame, text.isEmpty else { return }
      reply.sendText(#"{"tokens":[{"text":"Hello","is_final":true}]}"#)
      reply.sendText(#"{"finished":true}"#)
    }
    let port = try await server.start()
    defer { server.stop() }
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/transcribe-websocket"))
    let soniox = SonioxStreamingProvider(
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" },
      realtimeOptions: .dictation,
      endpoint: url
    )
    let reads = FactReads()
    let recorder = FakeRecorder(samples: DictationAudioFixtures.sine(seconds: 0.5, rmsDBFS: -25))
    let inserter = FakeInserter()
    let controller = DictationController(
      recorder: recorder,
      transcriber: soniox,
      transcriberSettings: TranscriptionSettings(
        endpoint: try #require(URL(string: "wss://localhost")),
        model: "soniox-streaming"
      ),
      llm: OpenRouterLLMProvider(client: OpenRouterHTTPClient(apiKeyProvider: { nil })),
      llmSettings: LLMSettings(endpoint: AppConfig.openrouterChatCompletions, model: "test"),
      inserter: inserter,
      releaseTail: 0,
      sonioxSessionFacts: {
        reads.increment()
        return SonioxContext.dictationGeneral(userName: "Ada", activeApp: "Notes")
      }
    )
    await controller.updateLLMEnabled(false)
    await controller.updateScreenContextEnabled(false)
    await controller.updateClipboardContextEnabled(false)
    await controller.updateSelectedTextEnabled(false)
    await controller.updateActiveTextFieldEnabled(false)

    await controller.toggle(userPrompt: "")
    let backup = try #require(recorder.recordingURL)
    defer { try? FileManager.default.removeItem(at: backup) }
    #expect(await server.wait { !$0.textFrames.isEmpty })
    #expect(reads.value == 1)

    let start = try Self.json(try #require(server.textFrames.first))
    let context = try #require(start["context"] as? [String: Any])
    #expect(Self.general(context) == [
      ["key": "speaker", "value": "Ada"],
      ["key": "active app", "value": "Notes"]
    ])

    // The usual finish still works: the stream that started finalizes and inserts.
    await controller.finish(userPrompt: "", trigger: nil)
    #expect(inserter.inserted == ["Hello "])
  }

  // MARK: - Budget

  @Test func contextUnderBudgetIsUnchanged() {
    let context = SonioxContext(
      general: [Entry(key: "topic", value: "Roadmap")],
      terms: ["Kubernetes", "Ada Lovelace"]
    )
    #expect(context.withinBudget() == context)
    #expect(context.serializedCharacterCount < SonioxContext.maximumCharacters)
  }

  @Test func oversizedContextIsCutDeterministicallyToTheBudget() throws {
    // 400 fifty-character terms is about 21,000 characters before the cut.
    let terms = (0..<400).map { index in
      String(format: "term-%03d-", index) + String(repeating: "x", count: 41)
    }
    let general = (0..<12).map { index in
      Entry(key: "fact \(index)", value: String(repeating: "v", count: 500))
    }
    let context = SonioxContext(general: general, terms: terms)

    #expect(context.general.count == SonioxContext.maximumGeneralEntries)
    #expect(context.general.allSatisfy {
      $0.value.count == SonioxContext.maximumGeneralValueCharacters
    })

    let budgeted = context.withinBudget()
    #expect(budgeted == context.withinBudget())
    #expect(budgeted.general == context.general)
    #expect(!budgeted.terms.isEmpty)
    #expect(budgeted.terms.count < terms.count)
    // The most important terms (first) are kept; the tail is dropped.
    #expect(budgeted.terms == Array(terms.prefix(budgeted.terms.count)))
    #expect(context.serializedCharacterCount <= SonioxContext.maximumCharacters)
    // Nearly the whole budget is used, so the cut is not overly cautious.
    #expect(context.serializedCharacterCount > SonioxContext.maximumCharacters - 100)
  }

  @Test func escapedCharactersCountTowardsTheBudget() {
    let terms = (0..<1_000).map { "\"quoted\"/\\path\\ \($0)" }
    let context = SonioxContext(terms: terms)
    #expect(context.serializedCharacterCount <= SonioxContext.maximumCharacters)
    #expect(context.serializedCharacterCount > SonioxContext.maximumCharacters - 100)
  }

  @Test func startMessageContextNeverExceedsTheBudget() async throws {
    let terms = (0..<600).map { "Very long product name number \($0) here" }
    let provider = await MeetingTranscriptionService.sonioxStreamProvider(
      source: .microphone,
      terms: terms,
      general: [Entry(key: "people", value: String(repeating: "Name, ", count: 100))],
      apiKeyProvider: { Self.testKey },
      languageProvider: { "en" }
    )
    let config = try Self.json(try await provider.startRequest(apiKey: Self.testKey).message)
    let context = try #require(config["context"] as? [String: Any])
    let data = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
    #expect(String(decoding: data, as: UTF8.self).count <= SonioxContext.maximumCharacters)
    #expect(Self.general(context)?.count == 1)
    let sentTerms = try #require(context["terms"] as? [String])
    #expect(sentTerms == Array(terms.prefix(sentTerms.count)))
  }
}

private final class FactReads: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}
