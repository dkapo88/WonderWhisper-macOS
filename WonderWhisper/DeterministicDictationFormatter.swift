import Foundation

/// Spoken formatting commands for dictation with LLM cleanup off (opt-in setting
/// `dictation.deterministicFormatting.enabled`). Pure, synchronous, no I/O.
///
/// - "new line", "new paragraph", "period" / "full stop", "comma", "question mark",
///   "exclamation mark" / "exclamation point", "colon", "semicolon".
/// - "scratch that" drops the sentence before it in this transcript only.
/// - A command stays a word when the word before it makes it a noun or a quotation ("the trial
///   period", "a new line", "type the words new line", "grace period", "sigmoid colon"), when
///   "of" follows ("a period of time"), when quoted, and when it would open the transcript.
/// - Continuation: with the text before the cursor, an opening word that follows mid-sentence
///   text is lower-cased (never "I", acronyms, mixed case, vocabulary terms, days or months), and
///   a space is put between it and a word or punctuation mark right before the cursor.
enum DeterministicDictationFormatter {
  static let enabledKey = "dictation.deterministicFormatting.enabled"
  /// Longer input passes through untouched.
  static let maxInputBytes = 64 * 1024

  private enum Command: Equatable {
    case mark(Character)
    case lineBreak(String)
    case scratch

    var isMark: Bool {
      if case .mark = self { return true }
      return false
    }
  }

  private static let phrases: [(words: [String], command: Command)] = [
    (["new", "paragraph"], .lineBreak("\n\n")), (["new", "line"], .lineBreak("\n")),
    (["full", "stop"], .mark(".")), (["question", "mark"], .mark("?")),
    (["exclamation", "mark"], .mark("!")), (["exclamation", "point"], .mark("!")),
    (["scratch", "that"], .scratch), (["period"], .mark(".")), (["comma"], .mark(",")),
    (["colon"], .mark(":")), (["semicolon"], .mark(";"))
  ]

  private static let commandFirstWords = Set(phrases.map { $0.words[0] })

  /// A command after one of these is a noun phrase or a quotation, so it stays a word.
  private static let literalBefore: Set<String> = [
    "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
    "their", "each", "every", "any", "some", "no", "per", "word", "words", "say", "says",
    "said", "saying", "type", "typed", "called"
  ]

  /// Per first command word: words before it that make it literal ("grace period").
  private static let literalBeforeCommand: [String: Set<String>] = [
    "period": [
      "trial", "grace", "time", "waiting", "notice", "billing", "probation", "cooling-off",
      "holiday", "transition", "reporting", "rest", "school", "free", "test", "same", "short",
      "long", "whole", "first", "last", "next", "summer", "winter"
    ],
    "colon": ["sigmoid", "transverse", "ascending", "descending", "spastic", "irritable"],
    "scratch": [
      "to", "don't", "not", "didn't", "can", "can't", "will", "won't", "would", "could", "should",
      "don’t", "didn’t", "can’t", "won’t"
    ]
  ]

  private static let literalAfterScratch: Set<String> = ["itch", "off", "out"]
  private static let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’"]
  private static let doubleQuotes: Set<Character> = ["\"", "“", "”"]
  private static let edgePunctuation = CharacterSet(charactersIn: ".,!?;:\"'“”‘’()")
  private static let keptCapitalized: Set<String> = [
    "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday", "January",
    "February", "March", "April", "May", "June", "July", "August", "September", "October",
    "November", "December"
  ]

  /// `precedingText` is the text right before the cursor (nil when unknown);
  /// `keepCapitalized` holds vocabulary terms whose capitals continuation never lowers.
  static func format(
    _ text: String, precedingText: String? = nil, keepCapitalized: [String] = []
  ) -> String {
    guard text.utf8.count <= maxInputBytes else { return text }
    let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !tokens.isEmpty else { return text }
    let cores = tokens.map { $0.trimmingCharacters(in: edgePunctuation).lowercased() }

    // Tokens inside double quotes, so a quoted command stays a word.
    var inQuote = false
    let quoted = tokens.map { token -> Bool in
      let marks = token.filter { doubleQuotes.contains($0) }.count
      defer { if marks % 2 == 1 { inQuote.toggle() } }
      return inQuote || marks > 0
    }

    var out = ""
    var capitalizeNext = true
    var index = 0
    var lastCommandEnd = -1
    while index < tokens.count {
      // A mark with nothing before it in this transcript stays a word.
      if let (length, command) = match(
        at: index, tokens: tokens, cores: cores, quoted: quoted,
        followsCommand: index == lastCommandEnd
      ),
         !(out.isEmpty && command.isMark) {
        apply(command, to: &out, capitalizeNext: &capitalizeNext)
        index += length
        lastCommandEnd = index
        continue
      }
      var word = tokens[index]
      if capitalizeNext, let first = word.first, !word.dropFirst().contains(where: \.isUppercase) {
        word = first.uppercased() + word.dropFirst()
      }
      if !out.isEmpty && !out.hasSuffix("\n") { out += " " }
      out += word
      capitalizeNext = false
      index += 1
    }
    return continuing(out, after: precedingText, keepCapitalized: keepCapitalized)
  }

  /// Trailing spaces trimmed; one space added unless the text ends with a line break.
  static func finishForInsertion(_ text: String) -> String {
    var result = text
    while let last = result.last, last == " " || last == "\t" { result.removeLast() }
    if result.isEmpty || result.hasSuffix("\n") { return result }
    return result + " "
  }

  // MARK: - Commands

  private static func match(
    at index: Int, tokens: [String], cores: [String], quoted: [Bool], followsCommand: Bool
  ) -> (Int, Command)? {
    guard commandFirstWords.contains(cores[index]) else { return nil }
    for phrase in phrases {
      let end = index + phrase.words.count
      guard end <= cores.count,
            phrase.words.indices.allSatisfy({ cores[index + $0] == phrase.words[$0] }) else { continue }
      if quoted[index..<end].contains(true) { return nil }
      let spoken = tokens[index..<end]
      if spoken.contains(where: { $0.first.map(quotes.contains) == true
        || $0.last.map(quotes.contains) == true }) { return nil }
      // A word consumed by the previous command never makes this one literal.
      let before = index > 0 && !followsCommand ? cores[index - 1] : ""
      let after = end < cores.count ? cores[end] : ""
      let first = phrase.words[0]
      if phrase.command == .scratch {
        if literalBefore.contains(before) || literalBeforeCommand[first]?.contains(before) == true
          || literalAfterScratch.contains(after) { return nil }
        return (phrase.words.count, .scratch)
      }
      if literalBefore.contains(before) || after == "of"
        || literalBeforeCommand[first]?.contains(before) == true { return nil }
      return (phrase.words.count, phrase.command)
    }
    return nil
  }

  private static func apply(_ command: Command, to out: inout String, capitalizeNext: inout Bool) {
    switch command {
    case .mark(let mark):
      // The mark replaces any punctuation the recogniser put before the spoken word.
      while let last = out.last, last == " " || ".,!?;:".contains(last) { out.removeLast() }
      out.append(mark)
      capitalizeNext = ".?!".contains(mark)
    case .lineBreak(let lineBreak):
      while let last = out.last, last == " " || last == "," { out.removeLast() }
      out += lineBreak
      capitalizeNext = true
    case .scratch:
      dropLastSentence(&out)
      capitalizeNext = true
    }
  }

  /// Removes the sentence (or line) before "scratch that", including the recogniser's own
  /// full stop or comma at its end. A line break right before it belongs to that sentence.
  private static func dropLastSentence(_ out: inout String) {
    while let last = out.last, last == " " || last == "\n" { out.removeLast() }
    // A closing quote or bracket after its full stop belongs to the sentence too.
    while let last = out.last, "\"”’)".contains(last) { out.removeLast() }
    if let last = out.last, ".?!".contains(last) { out.removeLast() }
    while let last = out.last, last == " " || ",;:".contains(last) { out.removeLast() }
    // A full stop followed by a digit is a decimal point ("12.50"), not a sentence end.
    let cut = out.indices.last { index in
      guard ".?!\n".contains(out[index]) else { return false }
      let next = out.index(after: index)
      return out[index] != "." || next == out.endIndex || !out[next].isNumber
    }
    if var cut {
      // Keep the earlier sentence's closing quote or bracket.
      while case let next = out.index(after: cut), next < out.endIndex,
            "\"”’)".contains(out[next]) { cut = next }
      out = String(out[...cut])
    } else {
      out = ""
    }
  }

  // MARK: - Continuation

  static func continuing(
    _ text: String, after preceding: String?, keepCapitalized: [String] = []
  ) -> String {
    guard let preceding, let caretChar = preceding.last, let firstOut = text.first else {
      return text
    }
    var result = text
    let visible = preceding.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    if let last = visible.last, !last.isNewline,
       last.isLetter || last.isNumber || last == "," || last == ";" {
      let word = String(text.prefix { $0.isLetter || $0 == "'" || $0 == "’" })
      if shouldLowercase(word, keep: keepCapitalized), let first = result.first {
        result = first.lowercased() + result.dropFirst()
      }
    }
    if caretChar.isLetter || caretChar.isNumber || ".,!?;:".contains(caretChar),
       firstOut.isLetter || firstOut.isNumber {
      result = " " + result
    }
    return result
  }

  private static func shouldLowercase(_ word: String, keep: [String]) -> Bool {
    guard let first = word.first, first.isUppercase else { return false }
    if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") { return false }
    if word.dropFirst().contains(where: \.isUppercase) { return false }
    if keptCapitalized.contains(word) { return false }
    return !keep.contains { term in
      term.split(separator: " ").first.map { String($0) == word } == true
    }
  }
}
