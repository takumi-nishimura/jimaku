import Foundation

public struct CaptionCleanup: Codable, Sendable, Equatable {
    public let text: String
    public let rules: [String]
    public let version: Int
}

/// A presentation pass. Never feed the result back to ASR or translation.
public struct JapaneseCleanup: Sendable {
    private struct Rules: Decodable {
        let version: Int
        let termClasses: [String]
        let quotes: String
        let filler: String
        let repeated: String
        let afterFiller: [String]
        let punctuation: [String: String]
        let repeatSeparator: String
        let repeatDelimiters: [String]
    }

    // Embed the same reviewed JSON used on Android. No runtime file lookup or network access.
    private static let spec = try! JSONDecoder().decode(Rules.self, from: Data(PackageResources.ja_cleanup_json))
    public static let version = spec.version
    private let dictionary: [String: String]
    private let terms: NSRegularExpression?

    public init() {
        dictionary = [:]
        terms = nil
    }

    public init(dictionary: Data) throws {
        let entries = try JSONDecoder().decode([String: String].self, from: dictionary)
        for word in Array(entries.keys) + Array(entries.values) {
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  word.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        self.dictionary = entries
        let classes = try Self.spec.termClasses.map { try NSRegularExpression(pattern: "[\($0)]") }
        let pattern = entries.keys.sorted { $0.count > $1.count }.map { key in
            var literal = NSRegularExpression.escapedPattern(for: key)
            for group in classes {
                let range = NSRange(key.startIndex..., in: key)
                if group.firstMatch(in: key, range: range)?.range.location == 0 {
                    literal = "(?<!\(group.pattern))" + literal
                }
                if let last = group.matches(in: key, range: range).last, NSMaxRange(last.range) == range.length {
                    literal += "(?!\(group.pattern))"
                }
            }
            return literal
        }.joined(separator: "|")
        terms = pattern.isEmpty ? nil : try NSRegularExpression(pattern: pattern)
    }

    private static let quotes = try! NSRegularExpression(pattern: spec.quotes)
    private static let filler = try! NSRegularExpression(pattern: spec.filler)
    private static let repeated = try! NSRegularExpression(pattern: spec.repeated)
    private static let afterFiller = try! spec.afterFiller.map { try NSRegularExpression(pattern: $0) }

    public func apply(_ source: String) -> CaptionCleanup? {
        var rules = [String]()
        func mark(_ name: String) {
            if !rules.contains(name) { rules.append(name) }
        }
        func edit(_ part: String) -> String {
            var text = part
            func replace(_ regex: NSRegularExpression, rule: String, with replacement: (String) -> String) {
                let original = text
                for match in regex.matches(in: original, range: NSRange(original.startIndex..., in: original)).reversed() {
                    guard let range = Range(match.range, in: original) else { continue }
                    let word = String(original[range])
                    let value = replacement(word)
                    if value != word {
                        text.replaceSubrange(range, with: value)
                        mark(rule)
                    }
                }
            }
            replace(Self.filler, rule: "filler") { _ in "" }
            // Never simplify a triple or longer sequence by starting at its second phrase.
            let before = text
            let matches = Self.repeated.matches(in: before, range: NSRange(before.startIndex..., in: before))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: before), let phrase = Range(match.range(at: 1), in: before),
                      !before[range.upperBound...].hasPrefix(before[phrase]),
                      !Self.spec.repeatDelimiters.contains(where: {
                          before[..<range.lowerBound].hasSuffix(before[phrase] + $0)
                      }) else { continue }
                text.replaceSubrange(range, with: before[phrase] + Self.spec.repeatSeparator)
                mark("repeat")
            }
            if let terms { replace(terms, rule: "dictionary") { dictionary[$0] ?? $0 } }
            return text
        }

        var text = ""
        var cursor = source.startIndex
        for quote in Self.quotes.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(quote.range, in: source) else { continue }
            text += edit(String(source[cursor..<range.lowerBound])) + source[range]
            cursor = range.upperBound
        }
        text += edit(String(source[cursor...]))
        if rules.contains("filler") {
            for pattern in Self.afterFiller {
                text = pattern.stringByReplacingMatches(
                    in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
                )
            }
            text = text.trimmingCharacters(in: .whitespaces)
        }
        var formatted = text
        for (from, to) in Self.spec.punctuation {
            formatted = formatted.replacingOccurrences(of: from, with: to)
        }
        if formatted != text { mark("punctuation") }
        guard formatted != source else { return nil }
        return CaptionCleanup(text: formatted, rules: rules, version: Self.version)
    }
}
