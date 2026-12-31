import Darwin
import Foundation
import JimakuCore

/// All ranges are half-open and measured in samples on the original recording.
enum RecordingPlan: Equatable {
    case fixed(seconds: Int, padding: Int)
    case longForm

    init(window: Int, context: Int) throws {
        guard (1...30).contains(window), (0...14).contains(context), window + 2 * context <= 30 else {
            throw JimakuError("--window は正の整数秒，前後の --context を含む合計は30秒までです．")
        }
        self = .fixed(seconds: window, padding: context)
    }

    var name: String { self == .longForm ? "long-form" : "fixed" }
    var seconds: Int {
        if case .fixed(let value, _) = self { return value }
        return 3600
    }
    var context: Int {
        if case .fixed(_, let value) = self { return value }
        return 0
    }

    struct Region: Equatable {
        let input: Range<Int>
        let owned: Range<Int>

        func retries() -> [Region] {
            // Retry a short tail even when it needs only one call: decoding
            // without its neighbours can recover an empty aligned transcript.
            let width = 12 * AudioWindows.sampleRate
            return stride(from: owned.lowerBound, to: owned.upperBound, by: width).map { start in
                let span = start..<min(start + width, owned.upperBound)
                return Region(input: span, owned: span)
            }
        }

        func repairs(warning: String, samples: [Float]) -> [Region] {
            if warning == "suspect_timing" { return alignmentRetries(samples) }
            let spans = retries()
            guard warning == "empty" else { return spans }
            // The primary pass already saw every sample. Skip only digital
            // silence, never quiet speech, and ignore neighbouring context.
            return spans.filter { span in
                let first = span.owned.lowerBound - input.lowerBound
                return samples[first..<(first + span.owned.count)].contains { $0 != 0 }
            }
        }

        /// Split a suspect alignment without discarding any input. Preserve
        /// external context on both sides of the original ownership boundary.
        func alignmentRetries(_ samples: [Float]) -> [Region] {
            let rate = AudioWindows.sampleRate
            var result: [Region] = []
            var start = owned.lowerBound
            while owned.upperBound - start > 12 * rate {
                let target = start + 8 * rate
                let search = (target - 2 * rate)..<min(target + 2 * rate, owned.upperBound)
                var quietStart: Int?
                var best: Int?
                func consider(_ a: Int, _ b: Int) {
                    let middle = (a + b) / 2
                    if b - a >= rate / 2 && (best.map { abs(middle - target) < abs($0 - target) } ?? true) {
                        best = middle
                    }
                }
                for point in stride(from: search.lowerBound, to: search.upperBound, by: rate / 50) {
                    let offset = point - input.lowerBound
                    let chunk = samples[offset..<min(offset + rate / 50, samples.count)]
                    if chunk.reduce(Float(0), { $0 + $1 * $1 }) < 1e-7 * Float(chunk.count) {
                        quietStart = quietStart ?? point
                    } else if let first = quietStart {
                        consider(first, point)
                        quietStart = nil
                    }
                }
                if let first = quietStart { consider(first, search.upperBound) }
                let stop = best ?? target
                let left = start == owned.lowerBound ? input.lowerBound : start
                result.append(Region(input: left..<stop, owned: start..<stop))
                start = stop
            }
            if result.isEmpty { return retries() }
            result.append(Region(input: start..<input.upperBound, owned: start..<owned.upperBound))
            return result
        }
    }

    func regions(total: Int) -> [Region] {
        let width = seconds * AudioWindows.sampleRate
        let margin = context * AudioWindows.sampleRate
        return stride(from: 0, to: total, by: width).map { start in
            let end = min(total, start + width)
            return Region(input: max(0, start - margin)..<min(total, end + margin), owned: start..<end)
        }
    }
}

struct RecordingPiece: Codable, Sendable {
    var word: String
    var start: Double
    var end: Double
    var speaker: Int?
    var suspect: Bool?
    struct Token: Codable, Sendable {
        let word: String
        let start: Double
        let end: Double
    }
    var tokens: [Token]?
}

struct RecordingReply: Sendable {
    let speech: DetectedSpeech
    var pieces: [RecordingPiece] = []
    var untrimmed: String?
}

struct RecordingAttempt: Encodable {
    struct Line: Encodable {
        let start: Int
        let stop: Int
        let text: String
        let speaker: Int?
        var span: Range<Int> { start..<stop }
    }

    let start: Int
    let stop: Int
    let ownedStart: Int
    let ownedStop: Int
    let text: String
    let language: CaptionLanguage?
    let lines: [Line]
    let aligned: Bool
    let warning: String?
    let untrimmed: String?

    init(_ region: RecordingPlan.Region, reply: RecordingReply, turns: [SpeakerTurn] = []) {
        start = region.input.lowerBound
        stop = region.input.upperBound
        ownedStart = region.owned.lowerBound
        ownedStop = region.owned.upperBound
        text = reply.speech.text
        language = reply.speech.language
        untrimmed = reply.untrimmed
        let clean = CaptionTextFilter.clean(text)
        if clean.isEmpty {
            warning = "empty"
        } else if text.range(of: #"(.{1,12}?)\1{7,}"#, options: .regularExpression) != nil {
            warning = "repetition"
        } else if reply.pieces.contains(where: { $0.suspect == true }) ||
                    zip(reply.pieces, reply.pieces.dropFirst()).contains(where: { $0.start - $1.start > 2 }) {
            warning = "suspect_timing"
        } else {
            warning = nil
        }

        let rate = Double(AudioWindows.sampleRate)
        let parts = reply.pieces.compactMap { piece -> Line? in
            guard piece.start.isFinite, piece.end.isFinite, piece.start >= 0,
                  piece.end <= Double(region.input.count) / rate + 1, piece.end >= piece.start else { return nil }
            let first = max(region.owned.lowerBound, region.input.lowerBound + Int((piece.start * rate).rounded()))
            let last = min(region.owned.upperBound, region.input.lowerBound + Int((piece.end * rate).rounded()))
            guard first < last else { return nil }
            return Line(start: first, stop: last, text: piece.word,
                        speaker: piece.speaker.flatMap { (0..<100_000).contains($0) ? $0 + 1 : nil })
        }
        // Preserve the full owned text on any alignment failure. Never promote
        // just the alignable pieces and silently lose the rest of a sentence.
        let compact = { (text: String) in text.filter { !$0.isWhitespace } }
        aligned = !parts.isEmpty && parts.count == reply.pieces.count && compact(parts.map(\.text).joined()) == compact(text)
        if aligned && !turns.isEmpty && warning == nil {
            lines = zip(parts, reply.pieces).flatMap { line, piece in
                line.split(tokens: piece.tokens ?? [], offset: region.input.lowerBound, turns: turns)
            }
            return
        }
        lines = aligned ? parts : clean.isEmpty ? [] : [
            Line(start: region.owned.lowerBound, stop: region.owned.upperBound, text: text, speaker: nil)
        ]
    }
}

/// Repair a split Japanese word only when both independent decodes agree on
/// the complete spelling around the cut. Never deduplicate by suffix alone.
struct BoundaryEdit: Encodable, Equatable {
    let insert: String
    let skip: Int

    static func between(_ left: RecordingAttempt, _ right: RecordingAttempt) -> Self? {
        guard left.aligned, right.aligned, left.warning == nil, right.warning == nil,
              left.ownedStop == right.ownedStart, left.stop > left.ownedStop, right.start < right.ownedStart,
              let end = left.lines.last, let first = right.lines.first,
              left.ownedStop - end.stop <= 6400, first.start - right.ownedStart <= 6400,
              let a = left.untrimmed, let b = right.untrimmed,
              let rangeA = a.range(of: left.text), rangeA == a.range(of: left.text, options: .backwards),
              let rangeB = b.range(of: right.text), rangeB == b.range(of: right.text, options: .backwards) else { return nil }
        let before = b[..<rangeB.lowerBound]
        let after = a[rangeA.upperBound...]
        var matches: [Self] = []
        for shift in -3...3 {
            let skip = max(0, -shift)
            let gap = String(after.prefix(max(0, shift)))
            let overlap = String(first.text.prefix(skip))
            guard gap.count == max(0, shift), overlap.count == skip, end.text.hasSuffix(overlap),
                  end.text.count >= 2 + skip, first.text.count >= 2 + skip else { continue }
            let anchorA = end.text.dropLast(skip).suffix(2)
            let anchorB = first.text.dropFirst(skip).prefix(2)
            let bridge = String(anchorA) + overlap + gap + anchorB
            guard bridge.range(of: #"^[ぁ-ヿ一-鿿]+$"#, options: .regularExpression) != nil,
                  before.hasSuffix(String(anchorA) + gap), after.hasPrefix(gap + anchorB),
                  a.components(separatedBy: bridge).count == 2, b.components(separatedBy: bridge).count == 2
            else { continue }
            if shift == 0 { return nil }
            matches.append(Self(insert: gap, skip: skip))
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

struct RecordingWindow: Encodable {
    let primary: RecordingAttempt
    let retries: [RecordingAttempt]
    let useRetries: Bool
    let review: [Range<Int>]
    var boundaryEdit: BoundaryEdit?

    init(primary: RecordingAttempt, retries: [RecordingAttempt], samples: [Float]) {
        self.primary = primary
        self.retries = retries
        let recovered = retries.contains { $0.warning == nil }
        useRetries = primary.warning != nil && recovered && !retries.contains { $0.warning == "repetition" }
        let selected = useRetries ? retries : [primary]
        let region = primary.ownedStart..<primary.ownedStop
        review = Self.unmatched(samples, start: primary.start, owned: region, lines: selected.flatMap(\.lines))
    }

    var selected: [RecordingAttempt] { useRetries ? retries : [primary] }

    /// This is a review hint, never a speech detector or a reason to omit PCM.
    /// Look for 120 ms of signal above -70 dBFS outside the 0.5 s timing margin.
    static func unmatched(_ samples: [Float], start: Int, owned: Range<Int>, lines: [RecordingAttempt.Line]) -> [Range<Int>] {
        let margin = AudioWindows.sampleRate / 2
        let frame = AudioWindows.sampleRate / 50
        var ranges: [Range<Int>] = []
        func inspect(_ gap: Range<Int>) {
            guard gap.count >= frame * 6 else { return }
            var first: Int?
            var last = 0
            var count = 0
            for left in stride(from: gap.lowerBound, to: gap.upperBound, by: frame) {
                let right = min(left + frame, gap.upperBound)
                let slice = samples[(left - start)..<(right - start)]
                if slice.reduce(Float(0), { $0 + $1 * $1 }) >= 1e-7 * Float(slice.count) {
                    first = first ?? left
                    last = right
                    count += slice.count
                }
            }
            if let first, count >= frame * 6 { ranges.append(first..<last) }
        }
        var cursor = owned.lowerBound
        for line in lines.sorted(by: { $0.start < $1.start }) {
            let end = line.start - margin
            if cursor < end { inspect(cursor..<end) }
            cursor = max(cursor, line.stop + margin)
        }
        if cursor < owned.upperBound { inspect(cursor..<owned.upperBound) }
        return ranges
    }
}

@MainActor
final class RecordingPass {
    private let audio: WholeFileAudio
    private let recognizer: ASRWorkerRecognizer
    private let storage: SessionStorage
    private let plan: RecordingPlan?
    private let speakers: Bool
    private let turns: [SpeakerTurn]
    private var nextBlock = 1
    private let attempts: FileHandle

    init(audio: WholeFileAudio, recognizer: ASRWorkerRecognizer, storage: SessionStorage,
         plan: RecordingPlan?, speakers: Bool, turns: [SpeakerTurn]) throws {
        self.audio = audio
        self.recognizer = recognizer
        self.storage = storage
        self.plan = plan
        self.speakers = speakers
        self.turns = turns
        let file = storage.directory.appendingPathComponent("recognition.jsonl")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        attempts = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func recognize(_ region: RecordingPlan.Region, samples: [Float]) async throws -> RecordingAttempt {
        // A final partial frame may be shorter than the feature extractor's
        // minimum input. Pad only the model input, never the saved timeline.
        let minimum = plan == .longForm ? AudioWindows.sampleRate : 320
        let padded = samples.count >= minimum ? samples : samples + [Float](repeating: 0, count: minimum - samples.count)
        let owned = plan == .longForm ? region.input.lowerBound..<(region.input.lowerBound + padded.count) : region.owned
        let job = AudioWindow.recording(block: nextBlock, samples: padded, start: region.input.lowerBound, owned: owned)
        let reply = try await recognizer.recording(job, speakers: speakers)
        return RecordingAttempt(region, reply: reply, turns: turns)
    }

    func run(interrupted: () -> Bool, emit: (Caption) throws -> Void) async throws {
        let rate = Double(AudioWindows.sampleRate)
        let encoder = JSONEncoder()
        var previous: RecordingAttempt?
        defer { try? attempts.close() }
        let regions: [RecordingPlan.Region]
        if let plan {
            regions = plan.regions(total: audio.totalSamples)
        } else {
            // Android auto mode must redetect the language per Silero utterance.
            regions = try await audio.utterances().map { .init(input: $0, owned: $0) }
        }
        var cursor = 0
        for (index, region) in regions.enumerated() {
            if interrupted() { return }
            let samples = try audio.samples(in: region.input)
            let primary = try await recognize(region, samples: samples)
            var retries: [RecordingAttempt] = []
            if plan != nil, plan != .longForm, let warning = primary.warning, region.owned.count >= 320 {
                for retry in region.repairs(warning: warning, samples: samples) {
                    if interrupted() { return }
                    retries.append(try await recognize(retry, samples: audio.samples(in: retry.input)))
                }
            }
            if interrupted() { return }
            var record = RecordingWindow(primary: primary, retries: retries, samples: samples)
            if let previous, let first = record.selected.first {
                record.boundaryEdit = BoundaryEdit.between(previous, first)
            }
            previous = record.selected.last
            var data = try encoder.encode(record)
            data.append(10)
            try attempts.write(contentsOf: data)
            for (i, attempt) in record.selected.enumerated() {
                for (j, line) in attempt.lines.enumerated() {
                    var text = line.text
                    if i == 0, j == 0, let edit = record.boundaryEdit {
                        text = edit.insert + text.dropFirst(edit.skip)
                    }
                    let clean = CaptionTextFilter.clean(text)
                    guard !clean.isEmpty else { continue }
                    try emit(.recording(block: nextBlock, span: line.span, source: clean, language: attempt.language))
                    nextBlock += 1
                }
            }
            let span = region.owned
            if speakers {
                let available = (primary.aligned && primary.warning == nil) || primary.lines.isEmpty
                let turns = available ? Self.turns(primary.lines, window: index) : []
                try storage.append(SessionEvent(
                    kind: "speaker_window", start: Double(span.lowerBound) / rate, end: Double(span.upperBound) / rate,
                    turns: turns, status: available ? "ready" : "unavailable"
                ))
            }
            if record.selected.contains(where: { $0.warning == "suspect_timing" || $0.warning == "repetition" }) {
                try storage.append(SessionEvent(
                    kind: "recognition_review", start: Double(span.lowerBound) / rate, end: Double(span.upperBound) / rate,
                    startSample: span.lowerBound, endSample: span.upperBound,
                    reason: record.selected.compactMap(\.warning).first { $0 != "empty" }
                ))
            }
            for gap in record.review {
                try storage.append(SessionEvent(
                    kind: "recognition_review", start: Double(gap.lowerBound) / rate, end: Double(gap.upperBound) / rate,
                    startSample: gap.lowerBound, endSample: gap.upperBound, reason: "signal_without_text"
                ))
            }
            // Like CaptionSession, include silence inspected by VAD in coverage.
            try cover(cursor..<span.upperBound)
            cursor = span.upperBound
        }
        if !interrupted(), cursor < audio.totalSamples { try cover(cursor..<audio.totalSamples) }
    }

    private func cover(_ span: Range<Int>) throws {
        let rate = Double(AudioWindows.sampleRate)
        try storage.append(SessionEvent(
            kind: "asr_coverage", start: Double(span.lowerBound) / rate, end: Double(span.upperBound) / rate,
            startSample: span.lowerBound, endSample: span.upperBound
        ))
    }

    /// Speaker indices are local to a model call. Do not connect identities
    /// across hour boundaries or assign one speaker to overlapping voices.
    static func turns(_ lines: [RecordingAttempt.Line], window: Int) -> [SpeakerTurn] {
        let rate = Double(AudioWindows.sampleRate)
        var changes: [Int: [(Int, Int)]] = [:]
        for line in lines {
            let speaker = line.speaker.map { window * 100_000 + $0 } ?? 0
            changes[line.start, default: []].append((speaker, 1))
            changes[line.stop, default: []].append((speaker, -1))
        }
        var active: [Int: Int] = [:]
        var previous = 0
        var turns: [SpeakerTurn] = []
        for point in changes.keys.sorted() {
            if previous < point, !active.isEmpty {
                let only = active.count == 1 ? active.keys.first : nil
                let speaker = only == 0 ? nil : only
                let start = Double(previous) / rate, end = Double(point) / rate
                if let last = turns.last, last.end == start && last.speaker == speaker {
                    turns[turns.count - 1] = SpeakerTurn(start: last.start, end: end, speaker: speaker)
                } else {
                    turns.append(SpeakerTurn(start: start, end: end, speaker: speaker))
                }
            }
            for (speaker, delta) in changes[point] ?? [] {
                active[speaker, default: 0] += delta
                if active[speaker] == 0 { active[speaker] = nil }
            }
            previous = point
        }
        return turns
    }
}

extension RecordingAttempt.Line {
    /// Keep the original text slices, including punctuation omitted by the aligner.
    func split(tokens: [RecordingPiece.Token], offset: Int, turns: [SpeakerTurn]) -> [Self] {
        guard tokens.count > 1, speaker == nil else { return [self] }
        let rate = Double(AudioWindows.sampleRate)
        var low = 0, high = turns.count
        while low < high {
            let mid = (low + high) / 2
            if turns[mid].end * rate <= Double(start) { low = mid + 1 } else { high = mid }
        }
        var cursor = text.startIndex, first = text.startIndex
        var result: [Self] = []
        var prior: Int?, previousTime = Double(start) - 1
        var left = start
        for token in tokens {
            let word = token.word.trimmingCharacters(in: .whitespacesAndNewlines)
            let time = Double(offset) + (token.start + token.end) * rate / 2
            guard token.start >= 0, token.end >= token.start, time >= previousTime,
                  time >= Double(start) - 1, time <= Double(stop) + 1 else { return [self] }
            if word.isEmpty { continue }
            guard let range = text.range(of: word, range: cursor..<text.endIndex) else { return [self] }
            cursor = range.upperBound
            while low < turns.count && turns[low].end * rate <= time { low += 1 }
            guard low < turns.count else { break }
            let turn = turns[low]
            guard turn.start * rate <= time else { continue }
            // An explicit overlap may form its own unlabelled group. Silence never does.
            let id = turn.speaker ?? 0
            if let prior, prior != id {
                let cut = Int((turn.start * rate).rounded())
                guard cut > left, cut < stop, Double(cut) > previousTime,
                      range.lowerBound > first else { return [self] }
                result.append(Self(start: left, stop: cut, text: String(text[first..<range.lowerBound]), speaker: nil))
                first = range.lowerBound
                left = cut
            }
            prior = id
            previousTime = time
        }
        guard !result.isEmpty else { return [self] }
        result.append(Self(start: left, stop: stop, text: String(text[first...]), speaker: nil))
        // A one-character fragment stays with the shorter neighbour. Overlap
        // evidence then keeps the merged line anonymous during export.
        while result.count > 1, let i = result.firstIndex(where: {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count <= 1
        }) {
            let joinLeft = i > 0 && (i == result.count - 1 || result[i-1].text.count <= result[i+1].text.count)
            let j = joinLeft ? i-1 : i
            let a = result[j], b = result[j+1]
            result.replaceSubrange(j...j+1, with: [Self(start: a.start, stop: b.stop, text: a.text + b.text, speaker: nil)])
        }
        // Do not turn part of a valid sentence into a filtered standalone fragment.
        guard result.allSatisfy({ !CaptionTextFilter.clean($0.text).isEmpty }) else { return [self] }
        return result
    }
}
