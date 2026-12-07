import Foundation

enum TextReplacement {
    struct Rule { let from: String; let to: String }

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
        let rules = parseRules(rulesText)
        guard !rules.isEmpty, !text.isEmpty else { return text }
        var result = text
        for rule in rules {
            result = replaceWordBoundary(in: result, from: rule.from, to: rule.to)
        }
        return result
    }

    private static let regexLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let maxCachedRegexes = 256

    private static func cachedWordBoundaryRegex(for from: String) -> NSRegularExpression? {
        let key = from.lowercased()
        regexLock.lock()
        if let existing = regexCache[key] {
            regexLock.unlock()
            return existing
        }
        regexLock.unlock()

        let escaped = NSRegularExpression.escapedPattern(for: from)
        let pattern = "\\b\(escaped)\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        regexLock.lock()
        if regexCache.count >= maxCachedRegexes {
            regexCache.removeAll(keepingCapacity: true)
        }
        regexCache[key] = regex
        regexLock.unlock()
        return regex
    }

    private static func replaceWordBoundary(in text: String, from: String, to: String) -> String {
        guard let regex = cachedWordBoundaryRegex(for: from) else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for m in matches.reversed() {
            // Output must exactly match the 'to' string as provided by the user
            mutable.replaceCharacters(in: m.range, with: to)
        }
        return mutable as String
    }
}
