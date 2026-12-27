import Foundation
import JimakuCore

extension Caption {
    /// A joined translation carries the times of its last block only.
    /// Avoid assigning an earlier speaker's words to that last block.
    var speakerSpan: Range<Double>? {
        guard start.isFinite, end.isFinite, start >= 0, end > start,
              translation == nil || (translationStartBlock ?? block) == block else { return nil }
        return start..<end
    }
}

enum LiveSpeakerLabel: Equatable {
    case myself
    case speaker(Int)
    case multiple

    var title: String {
        switch self {
        case .myself: return "自分"
        case .speaker(let number): return "話者\(number)"
        case .multiple: return "複数"
        }
    }
}

enum LiveSpeakerUpdate {
    case window(through: Double, turns: [SpeakerTurn])
    case match(SpeakerTurn)
    case guest(SpeakerTurn)
}

/// Keep only the recent evidence needed by the active caption and the two
/// history rows. Speaker numbers are scoped to one stream, never to a person.
struct LiveSpeakerTimeline {
    private var through = 0.0
    private var turns: [SpeakerTurn] = []
    private var matches: [SpeakerTurn] = []
    private var guests: [SpeakerTurn] = []
    private var classifiedThrough = 0.0
    private var cutoff: Double { max(0, through - 45) }
    private static let oneSample = 1.0 / Double(AudioWindows.sampleRate)

    mutating func accept(_ update: LiveSpeakerUpdate) {
        switch update {
        case .window(let end, let intervals):
            guard end > through else { return }
            through = end
            turns.append(contentsOf: intervals)
            let earliest = cutoff
            turns.removeAll { $0.end <= earliest }
            matches.removeAll { $0.end <= earliest }
            guests.removeAll { $0.end <= earliest }
        case .match(let span), .guest(let span):
            // The matcher runs serially. Reject duplicates, overlapping
            // replies or evidence outside the analyzed stream.
            guard let number = span.speaker, (1...8).contains(number), span.start >= classifiedThrough,
                  span.end > max(cutoff, span.start), span.end <= through + Self.oneSample else { return }
            classifiedThrough = span.end
            if case .guest = update {
                guests.append(span)
            } else {
                matches.append(span)
            }
        }
    }

    func label(for span: Range<Double>, draft: Bool = false) -> LiveSpeakerLabel? {
        let start = span.lowerBound, end = span.upperBound
        let resolved = end <= through + Self.oneSample
        guard start >= cutoff, start < end, draft || resolved else { return nil }

        // Worker intervals are sorted and disjoint. A hand-off or overlap is
        // never credited to a single person, even if one speaker dominated.
        var number: Int?
        var mixed = false
        var overlap = false
        var covered = 0.0
        var matched = 0.0
        var guestNumber: Int?
        var guestCoverage = 0.0
        var conflictingGuests = false
        for turn in turns where turn.end > start && turn.start < end {
            if turn.speaker == nil { overlap = true }
            if number != nil && number != turn.speaker { mixed = true }
            number = turn.speaker
            let left = max(start, turn.start), right = min(end, turn.end)
            covered += right - left
            if resolved {
                for match in matches where match.speaker == number && match.end > left && match.start < right {
                    matched += min(right, match.end) - max(left, match.start)
                }
                for guest in guests where guest.end > left && guest.start < right {
                    if guestNumber != nil && guestNumber != guest.speaker { conflictingGuests = true }
                    guestNumber = guest.speaker
                    guestCoverage += min(right, guest.end) - max(left, guest.start)
                }
            }
        }
        guard covered > (end - start) / 2 + 1e-9 else { return nil }
        if overlap || conflictingGuests || (matched > Self.oneSample && guestCoverage > Self.oneSample) {
            return .multiple
        }
        // Guest checks must agree and cover every voiced interval. Never
        // extend the result of a short recheck to the rest of a caption.
        if let id = guestNumber, covered - guestCoverage <= Self.oneSample {
            return .speaker(id)
        }
        guard !mixed, let number else { return .multiple }

        // Require evidence for the entire voiced part, not just another
        // utterance with the same anonymous number.
        if matched > 0, covered - matched <= Self.oneSample { return .myself }
        return .speaker(number)
    }
}
