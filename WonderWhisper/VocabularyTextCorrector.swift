import Foundation

enum VocabularyTextCorrector {
  /// A vocabulary term that can correct a word: its text and its normalized characters.
  private struct Term: Sendable {
    let text: String
    let normalized: [Character]
  }

  /// Words the corrector looks at, compiled once (immutable, so safe to share across threads).
  private static let wordRegex = try? NSRegularExpression(pattern: #"[A-Za-z][A-Za-z'’-]*"#)
  /// The vocabulary is parsed and normalized once per vocabulary text, not once per dictation.
  private static let parsedTerms = SingleEntryCache<String, [Term]>()

  static func apply(to text: String, vocabulary: String) -> String {
    guard !text.isEmpty, let regex = wordRegex else { return text }
    let terms = parsedTerms.value(for: vocabulary) { correctableTerms(in: $0) }
    guard !terms.isEmpty else { return text }

    let nsText = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    // Built front to back in one pass instead of copying the whole text for every replacement.
    let corrected = NSMutableString()
    var cursor = 0
    for match in matches {
      let word = nsText.substring(with: match.range)
      guard let replacement = bestReplacement(for: word, vocabularyTerms: terms) else { continue }
      let gap = NSRange(location: cursor, length: match.range.location - cursor)
      corrected.append(nsText.substring(with: gap))
      corrected.append(replacement)
      cursor = NSMaxRange(match.range)
    }
    guard cursor > 0 else { return text }
    corrected.append(nsText.substring(from: cursor))
    return corrected as String
  }

  /// Single-word terms whose normalized form is long enough to ever match (4+ characters).
  private static func correctableTerms(in vocabulary: String) -> [Term] {
    parseVocabulary(vocabulary).compactMap { term in
      guard !term.contains(" "), !term.contains("\t") else { return nil }
      let normalizedTerm = Array(normalized(term))
      return normalizedTerm.count >= 4 ? Term(text: term, normalized: normalizedTerm) : nil
    }
  }

  private static func parseVocabulary(_ vocabulary: String) -> [String] {
    let separators = CharacterSet(charactersIn: ",\n\r")
    var result: [String] = []
    var seen: Set<String> = []

    for raw in vocabulary.components(separatedBy: separators) {
      let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !term.isEmpty else { continue }
      let key = normalized(term)
      guard seen.insert(key).inserted else { continue }
      result.append(term)
    }

    return result
  }

  private static func bestReplacement(for word: String, vocabularyTerms: [Term]) -> String? {
    let normalizedWord = normalized(word)
    guard normalizedWord.count >= 4 else { return nil }
    guard !commonWords.contains(normalizedWord) else { return nil }
    let wordCharacters = Array(normalizedWord)

    var best: (term: String, distance: Int)?
    for entry in vocabularyTerms {
      let normalizedTerm = entry.normalized
      guard abs(wordCharacters.count - normalizedTerm.count) <= 2 else { continue }
      guard wordCharacters.first == normalizedTerm.first else { continue }
      guard wordCharacters != normalizedTerm else { continue }

      let limit = maxDistance(forLength: normalizedTerm.count)
      let distance = BoundedEditDistance.distance(wordCharacters, normalizedTerm, maxDistance: limit)
      guard distance <= limit else { continue }

      if best.map({ distance < $0.distance }) ?? true {
        best = (entry.text, distance)
      }
    }

    return best?.term
  }

  private static func normalized(_ value: String) -> String {
    value
      .lowercased()
      .filter { $0.isLetter || $0.isNumber }
  }

  private static func maxDistance(forLength length: Int) -> Int {
    length >= 8 ? 2 : 1
  }

  private static let commonWords: Set<String> = [
    "about", "after", "again", "also", "because", "before", "being", "between", "could",
    "does", "doing", "from", "going", "have", "into", "just", "like", "later", "make",
    "need", "okay", "only", "over", "payment", "ready", "report", "should", "some",
    "talk", "than", "that", "then", "there", "these", "this", "those", "through",
    "want", "were", "what", "when", "where", "which", "will", "with", "would", "your"
  ]
}
