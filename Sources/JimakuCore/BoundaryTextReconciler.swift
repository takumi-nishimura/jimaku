import Foundation

/// Conservative suffix/prefix reconciliation for adjacent forced-boundary finals.
enum BoundaryTextReconciler {
    static func removingDuplicatedPrefix(previous: String, current: String) -> String {
        let overlap = duplicatedPrefixCharacterCount(previous: previous, current: current)
        guard overlap > 0 else { return current }
        return String(current.dropFirst(overlap)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func duplicatedPrefixCharacterCount(previous: String, current: String) -> Int {
        let previousCharacters = Array(previous)
        let currentCharacters = Array(current)
        let maximum = min(previousCharacters.count, currentCharacters.count)
        guard maximum > 0 else { return 0 }

        for length in stride(from: maximum, through: 1, by: -1) {
            let suffix = Array(previousCharacters.suffix(length))
            let prefix = Array(currentCharacters.prefix(length))
            guard suffix == prefix else { continue }
            guard suffix.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let hasNonASCII = suffix.contains { character in
                character.unicodeScalars.contains { $0.value > 0x7f }
            }
            let minimum = hasNonASCII ? 2 : 3
            if length >= minimum {
                return length
            }
        }
        return 0
    }
}
