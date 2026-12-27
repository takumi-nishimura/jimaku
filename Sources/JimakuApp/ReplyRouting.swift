import JimakuCore

/// A source-only utterance on the original sample clock, with no speaker identity.
struct ReplyAudio {
    enum Origin: String, Encodable {
        case mixture, separated, residual
    }

    let start: Int
    let samples: [Float]
    var origin: Origin = .mixture
    var span: Range<Int> { start..<(start + samples.count) }
    var leadingQuiet: [Float] = []
    var trailingQuiet: [Float] = []

    var decodingSamples: [Float] {
        let lead = leadingQuiet.suffix(AudioWindows.leadingAudio)
        let tail = trailingQuiet.prefix(AudioWindows.trailingAudio)
        var input = [Float](repeating: 0, count: AudioWindows.leadingAudio - lead.count)
        input.append(contentsOf: lead)
        input.append(contentsOf: samples)
        input.append(contentsOf: tail)
        input.append(contentsOf: repeatElement(0, count: AudioWindows.trailingAudio - tail.count))
        return input
    }
}

/// Decide ownership before either directional recognizer can consume the audio.
struct ReplyRouting {
    let pair: AudioPair
    let replies: [ReplyAudio]

    // Match the separator's 20 ms energy frames. The limit is a conservative
    // duration policy, not a calibrated estimate of speaker confidence.
    private static let frame = AudioWindows.frame
    private static let maximum = AudioPair.rate * 3 / 2

    private struct Activity {
        let span: Range<Int>
        let voiced: Int

        init(_ samples: [Float]) {
            var first: Int?, end = 0, count = 0
            for i in stride(from: 0, to: samples.count, by: frame) {
                let stop = min(i + frame, samples.count)
                let power = samples[i..<stop].reduce(Float(0)) { $0 + $1 * $1 }
                let energy = power / Float(frame)
                // Preserve weak consonants, but require the ordinary caption
                // speech floor for at least 120 ms inside those bounds.
                guard energy > 0.002 * 0.002 else { continue }
                if first == nil { first = i }
                end = stop
                if energy >= AudioWindows.minimumThreshold { count += stop - i }
            }
            span = (first ?? 0)..<end
            voiced = count
        }
    }

    fileprivate init(silence: AudioPair) {
        pair = silence
        replies = []
    }

    init(_ input: AudioPair, mixture: [Float], forced: Bool, continuing: Bool,
         residual: IsolationSpan? = nil, leadingQuiet: [Float] = []) {
        if forced || continuing {
            self.init(continuous: input, mixture: mixture, forced: forced, continuing: continuing)
            return
        }
        var pending: [ReplyAudio] = []
        func retain(_ samples: [Float], _ activity: Activity, _ origin: ReplyAudio.Origin) {
            guard activity.voiced >= AudioWindows.minimumSpeech else { return }
            let range = activity.span
            pending.append(ReplyAudio(start: input.start + range.lowerBound, samples: Array(samples[range]), origin: origin))
        }
        let whole = Activity(mixture)
        let silence = [Float](repeating: 0, count: mixture.count)
        if whole.span.count <= Self.maximum {
            // A held or duplicated brief mixture still has just one owner.
            retain(mixture, whole, .mixture)
            if !pending.isEmpty {
                // Only a complete, isolated mixture is surrounded by known
                // quiet. Other routes must never include neighboring speech.
                pending[0].leadingQuiet = leadingQuiet + mixture.prefix(whole.span.lowerBound)
                pending[0].trailingQuiet = Array(mixture.dropFirst(whole.span.upperBound).prefix(AudioWindows.trailingAudio))
            }
            self.init(pair: AudioPair(start: input.start, local: silence, peer: silence), replies: pending)
        } else {
            func separate(_ track: [Float]) -> [Float] {
                let speech = Activity(track)
                guard speech.span.count <= Self.maximum else { return track }
                retain(track, speech, .separated)
                return silence
            }
            let pair = AudioPair(start: input.start, local: separate(input.local), peer: separate(input.peer))
            if pending.isEmpty, let residual,
               input.local.contains(where: { $0 != 0 }) != input.peer.contains(where: { $0 != 0 }) {
                let range = (residual.start - input.start)..<(residual.end - input.start)
                let samples = range.map { min(1, max(-1, mixture[$0] - input.local[$0] - input.peer[$0])) }
                if Activity(samples).voiced >= AudioWindows.minimumSpeech {
                    pending.append(ReplyAudio(start: residual.start, samples: samples, origin: .residual))
                }
            }
            self.init(pair: pair, replies: pending)
        }
    }

    private init(pair: AudioPair, replies pending: [ReplyAudio]) {
        self.pair = pair
        // Do not collapse real repetitions at different times or distinct
        // simultaneous voices merely because their decoded words might match.
        var unique: [ReplyAudio] = []
        for audio in pending.sorted(by: { $0.start < $1.start }) {
            if unique.contains(where: { $0.start == audio.start && $0.samples == audio.samples }) { continue }
            unique.append(audio)
        }
        replies = unique
    }

    /// Continuous background noise can keep the separator open for eight
    /// seconds. Only use complete speech inside a cut, never its clipped edges.
    private init(continuous input: AudioPair, mixture: [Float], forced: Bool, continuing: Bool) {
        struct Region {
            let voiced: Range<Int>
            let padded: Range<Int>
            let brief: Bool
        }
        func regions(_ samples: [Float]) -> [Region] {
            var windows = AudioWindows(enableDrafts: false, bridgeQuietSpeech: true)
            let all = windows.append(samples) + windows.finish()
            return all.compactMap { window in
                guard let d = window.diagnostics, let first = d.speechStart else { return nil }
                let bounded = (!continuing || first >= AudioPair.rate / 2) && (!forced || d.closeReason == .silence)
                return Region(voiced: first..<d.speechEnd, padded: window.span,
                              brief: bounded && d.speechEnd - first <= Self.maximum)
            }
        }
        let left = regions(input.local), right = regions(input.peer)
        let projections = left + right
        let protected = projections.filter { !$0.brief }
        let whole = regions(mixture).filter { raw in
            raw.brief && !protected.contains { $0.voiced.overlaps(raw.voiced) }
        }
        func quiet(_ range: Range<Int>) -> [Float] {
            guard !projections.contains(where: { $0.voiced.overlaps(range) }) else { return [] }
            return Array(mixture[range])
        }
        var pending: [ReplyAudio] = whole.map { region in
            ReplyAudio(start: input.start + region.voiced.lowerBound, samples: Array(mixture[region.voiced]),
                       leadingQuiet: quiet(region.padded.lowerBound..<region.voiced.lowerBound),
                       trailingQuiet: quiet(region.voiced.upperBound..<region.padded.upperBound))
        }
        func separate(_ track: [Float], _ regions: [Region]) -> [Float] {
            var rest = track
            for region in whole {
                for i in region.voiced { rest[i] = 0 }
            }
            for region in regions where region.brief {
                for i in region.padded { rest[i] = 0 }
                if !whole.contains(where: { $0.voiced.overlaps(region.voiced) }) {
                    pending.append(ReplyAudio(start: input.start + region.voiced.lowerBound,
                                              samples: Array(track[region.voiced]), origin: .separated))
                }
            }
            return rest
        }
        let pair = AudioPair(start: input.start, local: separate(input.local, left), peer: separate(input.peer, right))
        self.init(pair: pair, replies: pending)
    }
}

/// Retain only pending mono samples and a bounded run of observed quiet.
struct ReplyBuffer {
    private var pending: [Float] = []
    private var quiet: [Float] = []
    private var continuing = false

    mutating func push(_ samples: [Float], output: AudioPair?, windows: Int, forced: Int,
                       residual: IsolationSpan? = nil) throws -> ReplyRouting? {
        pending.append(contentsOf: samples)
        let count = output?.local.count ?? 0
        // An 80 ms input packet cannot close two speech windows: each
        // requires 400 ms of quiet. Never infer ownership across a batch.
        guard count <= pending.count, pending.count - count <= 8 * AudioPair.rate,
              windows <= 1, windows == 0 || count > 0 else {
            throw JimakuError("未確定の発話と分離音声の区間が一致しない．")
        }
        guard let output else { return nil }
        defer {
            pending.removeFirst(count)
            continuing = forced > 0
        }
        guard windows > 0 else {
            quiet.append(contentsOf: pending.prefix(count))
            quiet = Array(quiet.suffix(AudioWindows.leadingAudio))
            return ReplyRouting(silence: output)
        }
        defer { quiet.removeAll(keepingCapacity: true) }
        return ReplyRouting(output, mixture: Array(pending.prefix(count)), forced: forced > 0,
                            continuing: continuing, residual: residual, leadingQuiet: quiet)
    }
}
