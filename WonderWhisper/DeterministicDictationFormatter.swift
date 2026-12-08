import Foundation

/// Spoken commands for dictation with LLM cleanup off (opt-in setting
/// `dictation.deterministicFormatting.enabled`). A command counts only when the transcriber wrote
/// it as a sentence of its own: "New line." becomes a line break, "New paragraph." a blank line,
/// and "Scratch that." removes the sentence before it in this dictation. Everything else passes
/// through byte for byte; the transcriber already punctuates.
enum DeterministicDictationFormatter {
  static let enabledKey = "dictation.deterministicFormatting.enabled"
  /// Longer input passes through untouched.
  static let maxInputBytes = 64 * 1024

  private static let commands: Set<String> = ["new line", "new paragraph", "scratch that"]
  private static let marks: Set<Character> = [".", "!", "?", "…"]
  private static let closers: Set<Character> = ["\"", "”", "’", "'", ")", "]"]
  private static let abbreviations: Set<String> = [
    "dr", "mr", "mrs", "ms", "st", "vs", "etc", "eg", "ie", "prof", "jr", "sr", "no"
  ]

  private struct Sentence {
    var text: String
    var gap: String
    /// Built across a full stop that might not end a sentence ("Dr. Smith").
    var uncertain: Bool
  }

  /// The text with its command sentences applied, or nil when it has none.
  static func format(_ text: String) -> String? {
    guard text.utf8.count <= maxInputBytes else { return nil }
    let sentences = split(text)
    guard sentences.contains(where: { command(in: $0.text) != nil }) else { return nil }
    // Spoken line breaks are pieces with no text.
    var pieces: [Sentence] = []
    for sentence in sentences {
      guard let command = command(in: sentence.text) else {
        pieces.append(sentence)
        continue
      }
      if command == "scratch that" {
        // Removes the sentence before it, unless its start is uncertain; then only the command.
        if let last = pieces.lastIndex(where: { !$0.text.isEmpty }), !pieces[last].uncertain {
          pieces.removeSubrange(last...)
        }
        // Its own gap keeps only line breaks, and only after remaining text.
        let breaks = sentence.gap.filter(\.isNewline)
        if !breaks.isEmpty, !pieces.isEmpty {
          trimTrailingSpaces(&pieces)
          pieces.append(Sentence(text: "", gap: breaks, uncertain: false))
        }
      } else {
        // The break replaces the spaces around the command.
        trimTrailingSpaces(&pieces)
        let lineBreak = command == "new line" ? "\n" : "\n\n"
        pieces.append(Sentence(text: "", gap: lineBreak, uncertain: false))
      }
    }
    return pieces.map { $0.text + $0.gap }.joined()
  }

  /// Outer spaces trimmed; one trailing space unless the text ends with a line break.
  static func finishForInsertion(_ text: String) -> String {
    let result = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    return result.isEmpty || result.hasSuffix("\n") ? result : result + " "
  }

  private static func command(in sentence: String) -> String? {
    var core = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
    while let last = core.last, marks.contains(last) { core.removeLast() }
    let lowered = core.lowercased()
    return commands.contains(lowered) ? lowered : nil
  }

  private static func trimTrailingSpaces(_ pieces: inout [Sentence]) {
    guard !pieces.isEmpty else { return }
    while let end = pieces[pieces.count - 1].gap.last, end == " " || end == "\t" {
      pieces[pieces.count - 1].gap.removeLast()
    }
  }

  // MARK: - Sentences

  /// Sentences with the whitespace after each; joined back they give `text` exactly. A sentence
  /// ends at a line break, or at end marks (and closing quotes) followed by whitespace, unless
  /// the mark follows an abbreviation or the next word starts lower case.
  private static func split(_ text: String) -> [Sentence] {
    var result: [Sentence] = []
    var start = text.startIndex
    var index = text.startIndex
    var uncertain = false
    while index < text.endIndex {
      var end: String.Index?
      if text[index].isNewline {
        end = index
      } else if marks.contains(text[index]) {
        var after = text.index(after: index)
        while after < text.endIndex, marks.contains(text[after]) || closers.contains(text[after]) {
          after = text.index(after: after)
        }
        if after == text.endIndex {
          end = after
        } else if text[after].isWhitespace {
          if endsSentence(text, mark: index, start: start, next: after) {
            end = after
          } else if text[index] == "." {
            uncertain = true
          }
        }
        if end == nil { index = after; continue }
      }
      guard let sentenceEnd = end else { index = text.index(after: index); continue }
      var gapEnd = sentenceEnd
      while gapEnd < text.endIndex, text[gapEnd].isWhitespace { gapEnd = text.index(after: gapEnd) }
      result.append(Sentence(
        text: String(text[start..<sentenceEnd]), gap: String(text[sentenceEnd..<gapEnd]),
        uncertain: uncertain
      ))
      start = gapEnd
      index = gapEnd
      uncertain = false
    }
    if start < text.endIndex {
      result.append(Sentence(text: String(text[start...]), gap: "", uncertain: uncertain))
    }
    return result
  }

  private static func endsSentence(
    _ text: String, mark: String.Index, start: String.Index, next: String.Index
  ) -> Bool {
    let word = String(text[start..<mark].reversed().prefix { $0.isLetter }.reversed())
    if text[mark] == ".", word.count == 1 || abbreviations.contains(word.lowercased()) {
      return false
    }
    let rest = text[next...].drop { $0.isWhitespace }
    guard let first = rest.first, first.isLowercase else { return true }
    let lowered = rest.prefix(14).lowercased()
    return commands.contains { lowered.hasPrefix($0) }
  }
}
