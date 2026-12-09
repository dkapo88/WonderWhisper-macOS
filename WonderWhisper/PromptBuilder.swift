import Foundation

struct PromptBuilder {
    /// Longest `<SELECTED_TEXT>` sent, in characters: the clipboard context's limit.
    static let selectedTextCharacterLimit = HermesClipboardContextPolicy.clipboardContextCharacterLimit
    /// Longest `<ACTIVE_TEXT_FIELD>` excerpt sent, in characters. A longer field (a long note,
    /// a source file) is cut to a window around the cursor, so a request never carries a whole
    /// document.
    static let activeTextFieldCharacterLimit = 6_000
    /// The share of that window kept for text after the cursor when both sides are long.
    static let activeTextFieldTrailingCharacters = 2_000
    static let activeTextFieldEarlierOmitted = "[Earlier text omitted.]"
    static let activeTextFieldLaterOmitted = "[Later text omitted.]"

    // Builds a structured user message with clear INPUT/CONTEXT hierarchy.
    // INPUT contains the primary content to transform.
    // CONTEXT contains reference-only material (only non-empty fields are included).
    // `activeTextFieldCursor` is the cursor's UTF-16 offset in `activeTextField`; nil means
    // unknown, which is treated as the end of the text (where a dictation usually continues).
    static func buildUserMessage(transcription: String,
                                 selectedText: String?,
                                 activeTextField: String?,
                                 activeTextFieldCursor: Int? = nil,
                                 appName: String?,
                                 screenContents: String?,
                                 screenContextTerms: String? = nil,
                                 customVocabulary: String?,
                                 clipboardText: String? = nil) -> String {
        var out = ""

        // PRIMARY INPUT - this is what the LLM should transform
        out += "<INPUT>\n"
        out += "<TRANSCRIPT>\n"
        out += transcription
        out += "\n</TRANSCRIPT>\n"
        out += "</INPUT>\n\n"

        // CONTEXT - reference-only material, only include non-empty fields
        var contextParts: [String] = []

        // App name (always include if available)
        let effectiveAppName = appName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? appName : nil
        if let app = effectiveAppName {
            contextParts.append("<ACTIVE_APPLICATION>\(app)</ACTIVE_APPLICATION>")
        }

        // Active text field
        if let field = activeTextField.map({ cappedActiveTextField($0, cursor: activeTextFieldCursor) }),
           !field.isEmpty {
            contextParts.append("<ACTIVE_TEXT_FIELD>\n\(field)\n</ACTIVE_TEXT_FIELD>")
        }

        // Selected text
        if let selected = selectedText.map(cappedSelectedText), !selected.isEmpty {
            contextParts.append("<SELECTED_TEXT>\n\(selected)\n</SELECTED_TEXT>")
        }

        // Screen context, preferring a distilled spelling term list over raw OCR.
        if let terms = screenContextTerms?.trimmingCharacters(in: .whitespacesAndNewlines), !terms.isEmpty {
            contextParts.append("<SCREEN_CONTEXT_TERMS>\n\(terms)\n</SCREEN_CONTEXT_TERMS>")
        } else if let screen = screenContents?.trimmingCharacters(in: .whitespacesAndNewlines), !screen.isEmpty {
            contextParts.append("<SCREEN_CONTENTS>\n\(screen)\n</SCREEN_CONTENTS>")
        }

        // Clipboard
        if let clipboard = clipboardText?.trimmingCharacters(in: .whitespacesAndNewlines), !clipboard.isEmpty {
            contextParts.append("<CLIPBOARD>\n\(clipboard)\n</CLIPBOARD>")
        }

        // Vocabulary
        let trimmedVocab = (customVocabulary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVocab.isEmpty {
            let separators: Set<Character> = [",", "\n", "\r"]
            let items = trimmedVocab.split(whereSeparator: { separators.contains($0) })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !items.isEmpty {
                contextParts.append("<VOCABULARY>\(items.joined(separator: ", "))</VOCABULARY>")
            }
        }

        // Only add CONTEXT block if there's at least one context item
        if !contextParts.isEmpty {
            out += "<CONTEXT type=\"reference-only\">\n"
            out += contextParts.joined(separator: "\n")
            out += "\n</CONTEXT>\n"
        }

        return out
    }

    /// The trimmed selection, cut at `selectedTextCharacterLimit` with a note, like the clipboard.
    static func cappedSelectedText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > selectedTextCharacterLimit else { return trimmed }
        return String(trimmed.prefix(selectedTextCharacterLimit))
            + "\n[Selected text truncated to \(selectedTextCharacterLimit) characters.]"
    }

    /// The trimmed field when it fits, otherwise the text around the cursor: up to
    /// `activeTextFieldCharacterLimit` characters, most of them before the cursor, with a note
    /// on each side that was cut. A side that is short gives its unused share to the other.
    static func cappedActiveTextField(_ text: String, cursor: Int?) -> String {
        let limit = activeTextFieldCharacterLimit
        guard text.count > limit else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let caret = cursorIndex(in: text, utf16Offset: cursor)
        let before = text[..<caret]
        let after = text[caret...]
        let beforeCount = before.count
        let afterCount = after.count
        let trailing = min(afterCount, max(activeTextFieldTrailingCharacters, limit - beforeCount))
        let leading = min(beforeCount, limit - trailing)

        var excerpt = String(before.suffix(leading)) + String(after.prefix(trailing))
        excerpt = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        if leading < beforeCount { excerpt = activeTextFieldEarlierOmitted + "\n" + excerpt }
        if trailing < afterCount { excerpt += "\n" + activeTextFieldLaterOmitted }
        return excerpt
    }

    /// The cursor as an index on a character boundary; out of range or unknown is the end.
    private static func cursorIndex(in text: String, utf16Offset: Int?) -> String.Index {
        guard let utf16Offset, utf16Offset >= 0, utf16Offset < text.utf16.count else {
            return text.endIndex
        }
        let index = String.Index(utf16Offset: utf16Offset, in: text)
        return text.rangeOfComposedCharacterSequence(at: index).lowerBound
    }
}
