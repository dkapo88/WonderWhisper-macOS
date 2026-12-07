import Foundation

enum VocabularyTextCorrector {
  private static let wordRegex = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z'’-]*"#)

  private struct IndexedTerm {
    let term: String
    let normalized: String
    let scalars: [UInt32]
  }

  static func apply(to text: String, vocabulary: String) -> String {
    let terms = parseVocabulary(vocabulary)
      .filter { !$0.contains(" ") && !$0.contains("\t") }
    guard !terms.isEmpty, !text.isEmpty else { return text }

    // Pre-normalize and bucket terms by first scalar once instead of linearly scanning
    // every term for every matched word. Terms shorter than 4 normalized chars never match.
    var termsByFirst: [UInt32: [IndexedTerm]] = [:]
    for term in terms {
      let n = normalized(term)
      guard n.count >= 4 else { continue }
      let scalars = n.unicodeScalars.map(\.value)
      guard let first = scalars.first else { continue }
      termsByFirst[first, default: []].append(
        IndexedTerm(term: term, normalized: n, scalars: scalars)
      )
    }
    guard !termsByFirst.isEmpty else { return text }

    let nsText = text as NSString
    let matches = wordRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    guard !matches.isEmpty else { return text }

    var previousRow: [Int] = []
    var currentRow: [Int] = []
    var replacements: [(NSRange, String)] = []

    for match in matches {
      let word = nsText.substring(with: match.range)
      if let replacement = bestReplacement(
        for: word,
        termsByFirst: termsByFirst,
        previousRow: &previousRow,
        currentRow: &currentRow
      ) {
        replacements.append((match.range, replacement))
      }
    }

    guard !replacements.isEmpty else { return text }
    let mutable = NSMutableString(string: text)
    for (range, replacement) in replacements.reversed() {
      mutable.replaceCharacters(in: range, with: replacement)
    }
    return mutable as String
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

  private static func bestReplacement(
    for word: String,
    termsByFirst: [UInt32: [IndexedTerm]],
    previousRow: inout [Int],
    currentRow: inout [Int]
  ) -> String? {
    let normalizedWord = normalized(word)
    guard normalizedWord.count >= 4 else { return nil }
    guard !commonWords.contains(normalizedWord) else { return nil }

    let wordScalars = normalizedWord.unicodeScalars.map(\.value)
    guard let first = wordScalars.first, let bucket = termsByFirst[first] else { return nil }

    var best: (term: String, distance: Int)?
    for entry in bucket {
      let termScalars = entry.scalars
      guard abs(wordScalars.count - termScalars.count) <= 2 else { continue }
      guard normalizedWord != entry.normalized else { continue }

      let limit = maxDistance(forLength: termScalars.count)
      let distance = levenshtein(
        wordScalars,
        termScalars,
        maxDistance: limit,
        previous: &previousRow,
        current: &currentRow
      )
      guard distance <= limit else { continue }

      if best == nil || distance < best!.distance {
        best = (entry.term, distance)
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

  private static func levenshtein(
    _ a: [UInt32],
    _ b: [UInt32],
    maxDistance: Int,
    previous: inout [Int],
    current: inout [Int]
  ) -> Int {
    let m = a.count
    let n = b.count
    if m == 0 { return n }
    if n == 0 { return m }

    let rowWidth = n + 1
    if previous.count < rowWidth {
      previous = Array(repeating: 0, count: rowWidth)
      current = Array(repeating: 0, count: rowWidth)
    }
    for j in 0...n { previous[j] = j }

    for i in 1...m {
      current[0] = i
      var rowMin = i
      let ai = a[i - 1]
      for j in 1...n {
        let substitution = previous[j - 1] + (ai == b[j - 1] ? 0 : 1)
        let insertion = current[j - 1] + 1
        let deletion = previous[j] + 1
        let cell = min(substitution, insertion, deletion)
        current[j] = cell
        if cell < rowMin { rowMin = cell }
      }
      if rowMin > maxDistance {
        return maxDistance + 1
      }
      swap(&previous, &current)
    }

    return previous[n]
  }
}
