import Foundation

public struct CaptionCleanup: Codable, Sendable, Equatable {
    public let text: String
    public let rules: [String]
    public let version: Int
}

/// A presentation pass. Never feed the result back to ASR or translation.
public struct JapaneseCleanup: Sendable {
    public static let version = 1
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
        let pattern = entries.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        terms = pattern.isEmpty ? nil : try NSRegularExpression(pattern: pattern)
    }

    // Keep ambiguous demonstratives, intensifiers and repetitions used for emphasis.
    private static let quotes = try! NSRegularExpression(pattern: #"[「『“"][^」』”"]*(?:[」』”"]|$)"#)
    private static let filler = try! NSRegularExpression(
        pattern: #"(?:(?:えっと|えーっ?と|ええと)(?!いう|言|思|書|呼|ころ)|(?:あのー?|うんと)(?=[、，])|(?:^|(?<=[。．]))うんと(?=[。．…]|$))[、，…]*\h*"#
    )
    private static let repeated = try! NSRegularExpression(
        pattern: #"([^、，。．！？!?\s]{5,24})[、，]\1[、，]"#
    )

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
                      !before[..<range.lowerBound].hasSuffix(before[phrase] + "、"),
                      !before[..<range.lowerBound].hasSuffix(before[phrase] + "，") else { continue }
                text.replaceSubrange(range, with: before[phrase] + "，")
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
            text = text.replacingOccurrences(of: #"(?:^|(?<=[。．！？]))[。．]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[、，]+(?=[。．]|$)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        let formatted = text.replacingOccurrences(of: "、", with: "，").replacingOccurrences(of: "。", with: "．")
        if formatted != text { mark("punctuation") }
        guard formatted != source else { return nil }
        return CaptionCleanup(text: formatted, rules: rules, version: Self.version)
    }
}
