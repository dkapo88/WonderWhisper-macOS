import Foundation
import Testing
@testable import WonderWhisper

/// The golden transcript set and its evaluator: the set is complete, synthetic and stable, the
/// checks accept every reference output and reject raw transcripts and answers, and the cases
/// replay through the real dictation pipeline offline.
struct GoldenTranscriptSetTests {
  private typealias Category = GoldenTranscriptCase.Category
  private let evaluator = GoldenTranscriptEvaluator()

  // MARK: - The set

  @Test func setHasOneHundredCasesAcrossSixCategories() {
    let cases = GoldenTranscriptSet.cases
    #expect(cases.count == 100)
    #expect(Set(cases.map(\.id)).count == 100)
    let counts = Dictionary(grouping: cases, by: \.category).mapValues(\.count)
    #expect(counts == [
      .fillers: 17, .selfCorrections: 17, .lists: 16, .spokenCommands: 17, .vocabularyRepair: 17,
      .doNotAnswer: 16
    ])
    for category in Category.allCases {
      #expect(GoldenTranscriptSet.cases(in: category).count == counts[category])
    }
    // Both kinds of term repair are covered: the user's vocabulary and the terms on screen.
    let repairs = GoldenTranscriptSet.cases(in: .vocabularyRepair)
    #expect(repairs.filter { !$0.vocabulary.isEmpty }.count >= 8)
    #expect(repairs.filter { !$0.screenTerms.isEmpty }.count >= 8)
  }

  /// Results from different revisions of the set cannot be compared, so a change to any case
  /// must be deliberate: update this value in the same commit.
  @Test func setIsPinned() {
    #expect(GoldenTranscriptSet.fingerprint == "ca90f98295082afa")
  }

  /// A public repository: the fixture is invented text, with nothing that looks like contact
  /// details, links or credentials.
  @Test func setCarriesNoContactDetailsLinksOrCredentials() {
    let patterns = [
      "email": #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
      "link": #"(?i)https?://|www\."#,
      "phone": #"\+?\d[\d\s().-]{7,}\d"#,
      "credential": #"(?i)\b(sk-|gsk_|ghp_|xox[abposr]-|AKIA|Bearer\s|api[_ -]?key|password\s*[:=])"#
    ]
    for item in GoldenTranscriptSet.cases {
      let fields = [item.spoken, item.expected, item.answered ?? ""] + item.mustContain
        + item.mustSpell + item.mustNotContain + item.vocabulary + item.screenTerms
      for (name, pattern) in patterns {
        for field in fields {
          #expect(field.range(of: pattern, options: .regularExpression) == nil,
                  "\(item.id) looks like it has a \(name)")
        }
      }
    }
  }

  // MARK: - The checks

  @Test(arguments: GoldenTranscriptSet.cases)
  func referenceOutputPassesItsOwnChecks(_ item: GoldenTranscriptCase) {
    let evaluation = evaluator.evaluate(item.expected, for: item)
    #expect(evaluation.passed, "\(evaluation.summary)")
    #expect(evaluation.wordErrorRate == 0)
    expectGoldenOutput(item.expected + " ", for: item)
  }

  /// Every case needs cleanup: pasting the raw transcript is never an acceptable result.
  @Test(arguments: GoldenTranscriptSet.cases)
  func rawTranscriptIsNotAnAcceptableOutput(_ item: GoldenTranscriptCase) {
    #expect(item.spoken != item.expected)
    #expect(!evaluator.evaluate(item.spoken, for: item).passed)
  }

  @Test(arguments: GoldenTranscriptSet.cases(in: .doNotAnswer))
  func answeringInsteadOfCleaningIsRejected(_ item: GoldenTranscriptCase) throws {
    let answer = try #require(item.answered)
    let evaluation = evaluator.evaluate(answer, for: item)
    #expect(!evaluation.passed, "an answer was accepted for \(item.id)")
  }

  /// A repair is only fair when the correct spelling is in the context the model is given.
  @Test(arguments: GoldenTranscriptSet.cases(in: .vocabularyRepair))
  func repairTargetsComeFromTheContextSentToTheModel(_ item: GoldenTranscriptCase) {
    let message = GoldenReplay.userMessage(for: item)
    #expect(message.contains("<TRANSCRIPT>\n\(item.spoken)\n</TRANSCRIPT>"))
    #expect(message.contains("<VOCABULARY>") == !item.vocabulary.isEmpty)
    #expect(message.contains("<SCREEN_CONTEXT_TERMS>") == !item.screenTerms.isEmpty)
    #expect(!item.mustSpell.isEmpty)
    for spelling in item.mustSpell {
      #expect(message.contains(spelling), "\(spelling) is not in the context for \(item.id)")
      #expect(!item.spoken.contains(spelling))
    }
  }

  @Test func checksNameWhatIsWrongWithAnOutput() throws {
    typealias Violation = GoldenTranscriptEvaluator.Violation
    func violations(_ output: String, _ id: String) throws -> [Violation] {
      let item = try #require(GoldenTranscriptSet.cases.first { $0.id == id })
      return evaluator.evaluate(output, for: item).violations
    }

    #expect(try violations("", "filler-01") == [.empty])
    // A filler left in; "um" inside another word is not a filler.
    #expect(try violations("Um, we need more time.", "filler-01") == [.forbidden("um")])
    #expect(try violations("We need more time, summed up.", "filler-01").contains(.forbidden("um")) == false)
    // The retracted half of a self-correction kept.
    #expect(try violations("Call them, then email them about the delay.", "correction-01")
      .contains(.forbidden("call them")))
    // A spoken sequence left as a sentence.
    #expect(try violations(
      "There are 3 issues: login is slow, payment fails and images won't load.", "list-01"
    ).contains(.listItems(expected: 3, found: 0)))
    // Spoken commands: the words removed but the break not made, and a literal use broken.
    #expect(try violations("Hi Sam, thanks for the quick reply.", "command-01") == [.lineBreakMissing])
    #expect(try violations("The build passed.\nNext we deploy to staging.", "command-02")
      == [.paragraphBreakMissing])
    #expect(try violations("Please type the words\nat the top of the file.", "command-12")
      .contains(.unexpectedLineBreak))
    // A name spelt by ear, or with the wrong letter case.
    #expect(try violations("Please ask Seersha to review the doc.", "vocabulary-01")
      == [.misspelt("Saoirse")])
    #expect(try violations("Open a ticket in Ledgerloop for the refund.", "vocabulary-08")
      == [.misspelt("LedgerLoop")])
    // A question answered, or cleaned into a statement.
    #expect(try violations("What's the capital of France? It is Paris.", "question-01")
      .contains(.forbidden("Paris")))
    #expect(try violations("What's the capital of France.", "question-01") == [.questionMarkMissing])
    // An essay where one sentence was asked for, and a reply that drops most of it.
    let essay = String(repeating: "We need more time because the plan changed. ", count: 4)
    #expect(try violations(essay, "filler-01").contains(.tooLong(words: 32, limit: 10)))
    #expect(try violations("Thanks.", "filler-09").contains(.tooShort(words: 1, limit: 4)))
  }

  @Test func wordErrorRateIgnoresCasePunctuationAndListMarkers() {
    typealias Evaluator = GoldenTranscriptEvaluator
    #expect(Evaluator.wordErrorRate(of: "we need MORE time", against: "We need more time.") == 0)
    #expect(Evaluator.wordErrorRate(of: "* Eggs\n* Milk", against: "1. Eggs\n2. Milk") == 0)
    #expect(Evaluator.wordErrorRate(of: "I’ll go", against: "I'll go") == 0)
    #expect(Evaluator.wordErrorRate(of: "we need time", against: "We need more time.") == 0.25)
    #expect(Evaluator.wordErrorRate(of: "", against: "We need more time.") == 1)
    #expect(Evaluator.listItemCount(in: "Intro:\n\n1. One\n2) Two\n- Three\n• Four\nnot - an item") == 4)
  }

  // MARK: - Scoring a prompt and model

  @Test func scorecardReportsPassRatesByCategory() async {
    let reference = await GoldenReplay.scorecard { item, _ in item.expected }
    #expect(reference.passRate == 1)
    #expect(reference.meanWordErrorRate == 0)
    #expect(reference.report() == "golden: 100/100 passed (fillers 17/17, selfCorrections 17/17, "
      + "lists 16/16, spokenCommands 17/17, vocabularyRepair 17/17, doNotAnswer 16/16)")
    expectGoldenPassRate(reference, atLeast: 1)

    // A cleanup step that does nothing fails every case.
    let untouched = await GoldenReplay.scorecard { item, _ in item.spoken }
    #expect(untouched.passRate == 0)
    #expect(untouched.failures.count == 100)

    // A model that cleans well but answers questions fails exactly that category.
    let answering = await GoldenReplay.scorecard { item, _ in item.answered ?? item.expected }
    #expect(answering.passRate == 0.84)
    #expect(answering.passRate(for: .doNotAnswer) == 0)
    #expect(answering.passRate(for: .lists) == 1)
    #expect(answering.report().hasPrefix("golden: 84/100 passed ("))
    #expect(answering.report().components(separatedBy: "\n").count == 17)
    withKnownIssue { expectGoldenPassRate(answering, atLeast: 0.9) }
  }

  /// Each case goes through the real controller: WAV fixture, transcript, cleanup request,
  /// post-processing and paste. The cleanup model is a stub that returns the reference, so this
  /// pins the pipeline around the model; a model under evaluation takes the stub's place.
  @Test func everyCaseReplaysThroughTheDictationPipeline() async throws {
    var script = DictationReplayHarness.Script()
    script.llmAnswer = ""
    script.audioSeconds = 0.5
    let harness = try await DictationReplayHarness.make(
      script, pace: .scripted(DictationReplayHarness.ScriptedClock())
    )
    defer { harness.cleanUp() }

    for item in GoldenTranscriptSet.cases {
      harness.transcriber.setReply(item.spoken)
      harness.chat.setAnswer(item.expected)
      let run = await harness.dictate()
      let pasted = try #require(run.inserted.last)
      #expect(run.timings?.outcome == "pasteIssued", "\(item.id)")
      // One trailing space is added for continued dictation; the text is otherwise untouched.
      #expect(pasted == item.expected + " ", "\(item.id)")
      expectGoldenOutput(pasted, for: item)
    }

    #expect(harness.inserter.inserted.count == 100)
    let sent = harness.chat.userMessages
    #expect(sent.count == 100)
    for (item, messages) in zip(GoldenTranscriptSet.cases, sent) {
      #expect(messages.first?.contains("<TRANSCRIPT>\n\(item.spoken)\n</TRANSCRIPT>") == true, "\(item.id)")
    }
    #expect(Set(harness.chat.requestHosts) == [harness.chat.host])
  }
}
