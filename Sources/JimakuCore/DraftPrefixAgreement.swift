import Foundation

/// Tracks exact agreement between successive draft hypotheses for one open block.
/// A prefix is committed only after two consecutive hypotheses agree at a safe
/// boundary. Conflicting later hypotheses are aligned behind the committed
/// prefix but are not used as agreement evidence.
///
/// Sources may commit at punctuation, whitespace, or a proven word edge. Translation
/// callers require punctuation because English/Japanese reordering can invalidate
/// a prematurely committed clause structure. Numeric punctuation adjacent to a
/// digit is never treated as a boundary.
struct DraftPrefixAgreement: Sendable, Equatable {
    private(set) var committed = ""
    private var lastHypothesis: String?

    mutating func reset() {
        committed = ""
        lastHypothesis = nil
    }

    func enforce(_ hypothesis: String) -> String {
        Self.enforcing(committed: committed, hypothesis: hypothesis)
    }

    /// Streaming partials that are still proper prefixes of the committed text
    /// are incomplete rather than divergent. Suppressing them avoids transiently
    /// duplicating or removing the committed prefix in a published draft.
    func enforcingPartial(_ hypothesis: String) -> String? {
        let isIncompleteCommittedPrefix = !committed.isEmpty &&
            Self.hasExactPrefix(committed, prefix: hypothesis) &&
            hypothesis.count < committed.count
        if isIncompleteCommittedPrefix { return nil }
        return Self.enforcing(committed: committed, hypothesis: hypothesis)
    }

    mutating func observe(_ hypothesis: String, requiresPhraseBoundary: Bool) -> String {
        guard Self.hasExactPrefix(hypothesis, prefix: committed) else {
            lastHypothesis = nil
            return enforce(hypothesis)
        }
        if let lastHypothesis {
            let common = Self.commonPrefix(lastHypothesis, hypothesis)
            if let stable = Self.stablePrefix(
                in: common,
                longerThan: committed.count,
                requiresPhraseBoundary: requiresPhraseBoundary
            ) {
                committed = stable
            }
        }
        lastHypothesis = hypothesis
        return hypothesis
    }

    static func enforcing(committed: String, hypothesis: String) -> String {
        guard !committed.isEmpty, !hasExactPrefix(hypothesis, prefix: committed) else { return hypothesis }
        if hasExactPrefix(committed, prefix: hypothesis) { return committed }
        let overlap = BoundaryTextReconciler.duplicatedPrefixCharacterCount(
            previous: committed,
            current: hypothesis
        )
        if overlap > 0 {
            return committed + hypothesis.dropFirst(overlap)
        }
        guard !hypothesis.isEmpty else { return committed }
        if needsSeparator(between: committed.last, and: hypothesis.first) {
            return committed + " " + hypothesis
        }
        return committed + hypothesis
    }

    private static func needsSeparator(between last: Character?, and first: Character?) -> Bool {
        guard let last, let first, !first.isWhitespace, !first.isPunctuation else { return false }
        return isASCII(last) || isASCII(first)
    }

    private static func isASCII(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.value < 0x80 }
    }

    static func hasExactPrefix(_ text: String, prefix: String) -> Bool {
        var textIndex = text.unicodeScalars.startIndex
        for scalar in prefix.unicodeScalars {
            guard textIndex < text.unicodeScalars.endIndex, text.unicodeScalars[textIndex] == scalar else {
                return false
            }
            text.unicodeScalars.formIndex(after: &textIndex)
        }
        return true
    }

    private static func commonPrefix(_ first: String, _ second: String) -> String {
        var result = String.UnicodeScalarView()
        var firstIndex = first.unicodeScalars.startIndex
        var secondIndex = second.unicodeScalars.startIndex
        while firstIndex < first.unicodeScalars.endIndex, secondIndex < second.unicodeScalars.endIndex {
            guard first.unicodeScalars[firstIndex] == second.unicodeScalars[secondIndex] else { break }
            result.append(first.unicodeScalars[firstIndex])
            first.unicodeScalars.formIndex(after: &firstIndex)
            second.unicodeScalars.formIndex(after: &secondIndex)
        }
        return String(result)
    }

    private static func stablePrefix(
        in common: String,
        longerThan minimumCount: Int,
        requiresPhraseBoundary: Bool
    ) -> String? {
        let characters = Array(common)
        guard !characters.isEmpty else { return nil }
        var best = 0
        for length in 1...characters.count {
            guard isSafeBoundary(
                in: characters,
                at: length,
                requiresPhraseBoundary: requiresPhraseBoundary
            ) else { continue }
            var committedLength = length
            while committedLength > 0 && characters[committedLength - 1].isWhitespace {
                committedLength -= 1
            }
            if committedLength > minimumCount {
                best = max(best, committedLength)
            }
        }
        guard best > minimumCount else { return nil }
        return String(characters.prefix(best))
    }

    private static func isSafeBoundary(
        in characters: [Character],
        at length: Int,
        requiresPhraseBoundary: Bool
    ) -> Bool {
        let end = characters[length - 1]
        let next = length < characters.count ? characters[length] : nil
        if isNumericPunctuation(end), touchesNumber(in: characters, at: length) {
            return false
        }
        if isPhraseBoundary(end) { return true }
        if requiresPhraseBoundary { return false }
        if end.isWhitespace { return true }
        guard let next else { return false }
        if end.isNumber, isNumericPunctuation(next) { return false }
        if isWord(end), isWord(next) { return false }
        return true
    }

    private static func touchesNumber(in characters: [Character], at length: Int) -> Bool {
        let previousIsNumber = length > 1 && characters[length - 2].isNumber
        let nextIsNumber = length < characters.count && characters[length].isNumber
        return previousIsNumber || nextIsNumber
    }

    private static func isPhraseBoundary(_ character: Character) -> Bool {
        ".!?;:,。！？；：、，".contains(character)
    }

    private static func isNumericPunctuation(_ character: Character) -> Bool {
        ".:,".contains(character)
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber ||
            character == "_" || character == "-" || character == "'" || character == "’"
    }
}

/// Per-block source/translation agreement state. A new block can never reuse
/// hypotheses from the preceding block as evidence.
struct DraftBlockAgreement: Sendable, Equatable {
    private static let retainedArchivedBlocks = 8

    private struct ArchivedCommitments: Sendable, Equatable {
        var source: String?
        var translation: String?
    }

    private(set) var block: Int?
    private var sourceAgreement = DraftPrefixAgreement()
    private var translationAgreement = DraftPrefixAgreement()
    private var archivedCommitments: [Int: ArchivedCommitments] = [:]

    var committedSource: String? {
        sourceAgreement.committed.isEmpty ? nil : sourceAgreement.committed
    }

    var committedTranslation: String? {
        translationAgreement.committed.isEmpty ? nil : translationAgreement.committed
    }

    func committedSource(for block: Int) -> String? {
        if self.block == block { return committedSource }
        guard let archived = archivedCommitments[block] else { return nil }
        return archived.source
    }

    func committedTranslation(for block: Int) -> String? {
        if self.block == block { return committedTranslation }
        guard let archived = archivedCommitments[block] else { return nil }
        return archived.translation
    }

    mutating func observeSource(block: Int, hypothesis: String) -> String {
        prepare(block: block)
        return sourceAgreement.observe(hypothesis, requiresPhraseBoundary: false)
    }

    mutating func enforceSourcePartial(block: Int, hypothesis: String) -> String? {
        prepare(block: block)
        return sourceAgreement.enforcingPartial(hypothesis)
    }

    mutating func observeTranslation(
        block: Int,
        hypothesis: String,
        requiresPhraseBoundary: Bool
    ) -> String {
        prepare(block: block)
        return translationAgreement.observe(hypothesis, requiresPhraseBoundary: requiresPhraseBoundary)
    }

    mutating func enforceTranslationPartial(block: Int, hypothesis: String) -> String? {
        prepare(block: block)
        return translationAgreement.enforcingPartial(hypothesis)
    }

    private mutating func prepare(block: Int) {
        guard self.block != block else { return }
        if let previous = self.block {
            archivedCommitments[previous] = ArchivedCommitments(
                source: committedSource,
                translation: committedTranslation
            )
        }
        self.block = block
        sourceAgreement.reset()
        translationAgreement.reset()
        let oldestRetained = block - Self.retainedArchivedBlocks
        archivedCommitments = archivedCommitments.filter { $0.key >= oldestRetained }
    }
}
