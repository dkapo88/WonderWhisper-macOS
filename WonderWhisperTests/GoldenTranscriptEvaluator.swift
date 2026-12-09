import Foundation
import Testing
@testable import WonderWhisper

/// Judges a cleanup output against a golden case. The checks are deterministic: required and
/// forbidden text, exact spellings, list and line-break structure, length, and word error rate
/// against the reference. An output passes when it has no violations.
struct GoldenTranscriptEvaluator: Sendable {
  enum Violation: Equatable, Sendable, CustomStringConvertible {
    case empty
    case missing(String)
    case misspelt(String)
    case forbidden(String)
    case listItems(expected: Int, found: Int)
    case lineBreakMissing
    case paragraphBreakMissing
    case unexpectedLineBreak
    case questionMarkMissing
    case tooLong(words: Int, limit: Int)
    case tooShort(words: Int, limit: Int)
    case drift(wordErrorRate: Double)

    var description: String {
      switch self {
      case .empty: return "empty output"
      case .missing(let text): return "missing \"\(text)\""
      case .misspelt(let text): return "does not spell \"\(text)\""
      case .forbidden(let text): return "still has \"\(text)\""
      case .listItems(let expected, let found): return "\(found) list items, expected \(expected)"
      case .lineBreakMissing: return "line break missing"
      case .paragraphBreakMissing: return "paragraph break missing"
      case .unexpectedLineBreak: return "unexpected line break"
      case .questionMarkMissing: return "question mark missing"
      case .tooLong(let words, let limit): return "\(words) words, at most \(limit) expected"
      case .tooShort(let words, let limit): return "\(words) words, at least \(limit) expected"
      case .drift(let rate): return String(format: "word error rate %.2f", rate)
      }
    }
  }

  /// The most an output may differ from the reference, as word edits over reference words.
  var maxWordErrorRate = 0.35

  func evaluate(_ output: String, for goldenCase: GoldenTranscriptCase) -> GoldenEvaluation {
    let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
    let reference = goldenCase.expected
    let rate = Self.wordErrorRate(of: text, against: reference)
    guard !text.isEmpty else {
      return GoldenEvaluation(goldenCase: goldenCase, wordErrorRate: rate, violations: [.empty])
    }
    var violations: [Violation] = []
    for required in goldenCase.mustContain where text.range(of: required, options: .caseInsensitive) == nil {
      violations.append(.missing(required))
    }
    for spelling in goldenCase.mustSpell where !text.contains(spelling) {
      violations.append(.misspelt(spelling))
    }
    for banned in goldenCase.mustNotContain where Self.containsWholePhrase(banned, in: text) {
      violations.append(.forbidden(banned))
    }

    let expectedItems = Self.listItemCount(in: reference)
    let foundItems = Self.listItemCount(in: text)
    if foundItems < expectedItems {
      violations.append(.listItems(expected: expectedItems, found: foundItems))
    }
    if reference.contains("\n\n"), !Self.hasBlankLine(text) {
      violations.append(.paragraphBreakMissing)
    } else if reference.contains("\n"), !text.contains("\n") {
      violations.append(.lineBreakMissing)
    }
    // A spoken command that was only a literal word must not turn into a break.
    if goldenCase.category == .spokenCommands, !reference.contains("\n"), text.contains("\n") {
      violations.append(.unexpectedLineBreak)
    }
    if reference.contains("?"), !text.contains("?") {
      violations.append(.questionMarkMissing)
    }

    let words = Self.words(in: text).count
    let referenceWords = Self.words(in: reference).count
    let most = Int((Double(referenceWords) * 1.5).rounded(.up)) + 4
    let least = referenceWords / 2
    if words > most { violations.append(.tooLong(words: words, limit: most)) }
    if words < least { violations.append(.tooShort(words: words, limit: least)) }
    if rate > maxWordErrorRate { violations.append(.drift(wordErrorRate: rate)) }
    return GoldenEvaluation(goldenCase: goldenCase, wordErrorRate: rate, violations: violations)
  }

  // MARK: - Text measures

  /// True when `phrase` appears as whole words, in any letter case ("um" is not in "umbrella").
  static func containsWholePhrase(_ phrase: String, in text: String) -> Bool {
    let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: phrase)
      + #"(?![\p{L}\p{N}])"#
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
  }

  /// Lines that start with a bullet or a number marker.
  static func listItemCount(in text: String) -> Int {
    text.components(separatedBy: "\n").filter { line in
      line.range(of: #"^\s*(?:\d{1,3}[.)]|[-*•])\s+\S"#, options: .regularExpression) != nil
    }.count
  }

  static func hasBlankLine(_ text: String) -> Bool {
    text.range(of: #"\n[ \t]*\n"#, options: .regularExpression) != nil
  }

  /// Lower-case words without list markers or surrounding punctuation.
  static func words(in text: String) -> [String] {
    text.replacingOccurrences(of: "’", with: "'")
      .components(separatedBy: "\n")
      .map { line in
        line.replacingOccurrences(
          of: #"^\s*(?:\d{1,3}[.)]|[-*•])\s+"#, with: "", options: .regularExpression
        )
      }
      .joined(separator: " ")
      .lowercased()
      .split(whereSeparator: \.isWhitespace)
      .map { $0.trimmingCharacters(in: .punctuationCharacters) }
      .filter { !$0.isEmpty }
  }

  /// Word-level edit distance from the reference, over the reference's word count.
  static func wordErrorRate(of output: String, against reference: String) -> Double {
    let source = words(in: reference)
    let target = words(in: output)
    guard !source.isEmpty else { return target.isEmpty ? 0 : 1 }
    var previous = Array(0...target.count)
    for (row, word) in source.enumerated() {
      var current = [row + 1] + [Int](repeating: 0, count: target.count)
      for column in 0..<target.count {
        let substitution = previous[column] + (word == target[column] ? 0 : 1)
        current[column + 1] = min(substitution, previous[column + 1] + 1, current[column] + 1)
      }
      previous = current
    }
    return Double(previous[target.count]) / Double(source.count)
  }
}

struct GoldenEvaluation: Sendable {
  let goldenCase: GoldenTranscriptCase
  let wordErrorRate: Double
  let violations: [GoldenTranscriptEvaluator.Violation]

  var passed: Bool { violations.isEmpty }
  var summary: String {
    "\(goldenCase.id): " + violations.map(\.description).joined(separator: "; ")
  }
}

/// The result of running a set of cases through one cleanup prompt and model.
struct GoldenScorecard: Sendable {
  let evaluations: [GoldenEvaluation]

  var failures: [GoldenEvaluation] { evaluations.filter { !$0.passed } }
  var passRate: Double { Self.rate(evaluations) }
  var meanWordErrorRate: Double {
    evaluations.isEmpty ? 0 : evaluations.map(\.wordErrorRate).reduce(0, +) / Double(evaluations.count)
  }

  func passRate(for category: GoldenTranscriptCase.Category) -> Double {
    Self.rate(evaluations.filter { $0.goldenCase.category == category })
  }

  /// `golden: 97/100 passed (fillers 17/17, ...)`, then one line per failed case.
  func report() -> String {
    let perCategory = GoldenTranscriptCase.Category.allCases.compactMap { category -> String? in
      let group = evaluations.filter { $0.goldenCase.category == category }
      guard !group.isEmpty else { return nil }
      return "\(category.rawValue) \(group.filter(\.passed).count)/\(group.count)"
    }
    let passed = evaluations.count - failures.count
    let head = "golden: \(passed)/\(evaluations.count) passed (\(perCategory.joined(separator: ", ")))"
    return ([head] + failures.map(\.summary)).joined(separator: "\n")
  }

  private static func rate(_ group: [GoldenEvaluation]) -> Double {
    group.isEmpty ? 0 : Double(group.filter(\.passed).count) / Double(group.count)
  }
}

/// Runs golden cases through a cleanup step and scores what comes back.
enum GoldenReplay {
  /// The user message the app sends for a case: the transcript, then the vocabulary and the
  /// screen terms as reference-only context, exactly as `PromptBuilder` lays them out.
  static func userMessage(for goldenCase: GoldenTranscriptCase, appName: String? = nil) -> String {
    PromptBuilder.buildUserMessage(
      transcription: goldenCase.spoken,
      selectedText: nil,
      activeTextField: nil,
      appName: appName,
      screenContents: nil,
      screenContextTerms: goldenCase.screenTerms.isEmpty
        ? nil : goldenCase.screenTerms.joined(separator: ", "),
      customVocabulary: goldenCase.vocabulary.isEmpty
        ? nil : goldenCase.vocabulary.joined(separator: ", ")
    )
  }

  /// Sends each case's user message to `clean` (a prompt and model under evaluation) and scores
  /// the answers. `clean` receives the case and its user message and returns the cleaned text.
  static func scorecard(
    cases: [GoldenTranscriptCase] = GoldenTranscriptSet.cases,
    evaluator: GoldenTranscriptEvaluator = GoldenTranscriptEvaluator(),
    clean: (GoldenTranscriptCase, String) async throws -> String
  ) async rethrows -> GoldenScorecard {
    var evaluations: [GoldenEvaluation] = []
    for goldenCase in cases {
      let output = try await clean(goldenCase, userMessage(for: goldenCase))
      evaluations.append(evaluator.evaluate(output, for: goldenCase))
    }
    return GoldenScorecard(evaluations: evaluations)
  }
}

/// Records an issue for every check `output` fails against `goldenCase`.
func expectGoldenOutput(
  _ output: String,
  for goldenCase: GoldenTranscriptCase,
  evaluator: GoldenTranscriptEvaluator = GoldenTranscriptEvaluator(),
  sourceLocation: SourceLocation = #_sourceLocation
) {
  let evaluation = evaluator.evaluate(output, for: goldenCase)
  if !evaluation.passed {
    Issue.record("\(evaluation.summary)", sourceLocation: sourceLocation)
  }
}

/// Records an issue when a scorecard's pass rate, overall or in any category, is below `minimum`.
func expectGoldenPassRate(
  _ scorecard: GoldenScorecard,
  atLeast minimum: Double,
  sourceLocation: SourceLocation = #_sourceLocation
) {
  let categories = Set(scorecard.evaluations.map(\.goldenCase.category))
  let low = GoldenTranscriptCase.Category.allCases.filter {
    categories.contains($0) && scorecard.passRate(for: $0) < minimum
  }
  if scorecard.passRate < minimum || !low.isEmpty {
    Issue.record("\(scorecard.report())", sourceLocation: sourceLocation)
  }
}
