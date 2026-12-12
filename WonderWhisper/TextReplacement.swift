import Foundation

enum TextReplacement {
    struct Rule { let from: String; let to: String }

    /// A rule ready to apply: its whole-word, case-insensitive regex and literal template.
    private struct CompiledRule: @unchecked Sendable {
        // NSRegularExpression is immutable and documented as safe to share across threads.
        let regex: NSRegularExpression
        let template: String
    }

    /// Rules are parsed and compiled once per rules text, not once per dictation.
    private static let compiledRules = SingleEntryCache<String, [CompiledRule]>()

    static func parseRules(_ rules: String) -> [Rule] {
        let lines = rules.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        var out: [Rule] = []
        for line in lines where !line.isEmpty {
            let separator: String
            if line.contains("->") {
                separator = "->"
            } else if line.contains("=") {
                separator = "="
            } else {
                continue
            }
            let parts = line.components(separatedBy: separator)
            let from = parts.first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? ""
            let to = parts.dropFirst().joined(separator: separator)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !from.isEmpty {
                out.append(Rule(from: from, to: to))
            }
        }
        return out
    }

    static func apply(to text: String, withRules rulesText: String) -> String {
        guard !text.isEmpty else { return text }
        let rules = compiledRules.value(for: rulesText) { compile(parseRules($0)) }
        guard !rules.isEmpty else { return text }
        var result = text
        for rule in rules {
            // One pass per rule in NSString (UTF-16) units throughout, so emoji and combining
            // characters before a match cannot shift where the replacement lands. The output
            // is exactly the user's 'to' text: the template escapes `$` and `\`.
            result = rule.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: NSRange(location: 0, length: (result as NSString).length),
                withTemplate: rule.template
            )
        }
        return result
    }

    private static func compile(_ rules: [Rule]) -> [CompiledRule] {
        rules.compactMap { rule in
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: rule.from))\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            return CompiledRule(regex: regex, template: NSRegularExpression.escapedTemplate(for: rule.to))
        }
    }
}
