import Foundation

public enum CaptionStage: String, Codable, Sendable {
    case draft
    case final
}

public enum AudioWindowCloseReason: String, Sendable, Equatable {
    case silence
    case terminalPunctuation
    case forcedPause
    case forcedFallback
    case inputFinished
}

public struct AudioWindowDiagnostics: Sendable, Equatable {
    public let speechStart: Int?
    public let speechEnd: Int
    public let decisionPosition: Int
    public let closeReason: AudioWindowCloseReason?
    public let closingSilence: Int?
    public let forcedBoundaryFallback: Int?

    public init(
        speechStart: Int? = nil,
        speechEnd: Int,
        decisionPosition: Int,
        closeReason: AudioWindowCloseReason?,
        closingSilence: Int?,
        forcedBoundaryFallback: Int? = nil
    ) {
        self.speechStart = speechStart
        self.speechEnd = speechEnd
        self.decisionPosition = decisionPosition
        self.closeReason = closeReason
        self.closingSilence = closingSilence
        self.forcedBoundaryFallback = forcedBoundaryFallback
    }
}

public struct AudioWindow: Sendable {
    public let block: Int
    public let stage: CaptionStage
    public let samples: [Float]
    public let audioStart: Int
    public let span: Range<Int>
    public let retainsTail: Bool
    public let requiresWholeWindowDecoding: Bool
    public let diagnostics: AudioWindowDiagnostics?

    // Set before a recognizer adjusts the continuation's ownership start.
    private(set) var canCommitDraft = false

    public var audioEnd: Int { audioStart + samples.count }
    public var hasBoundaryContext: Bool { audioStart < span.lowerBound || audioEnd > span.upperBound }

    package static func recording(block: Int, samples: [Float], start: Int, owned: Range<Int>) -> AudioWindow {
        precondition(!owned.isEmpty && start <= owned.lowerBound && owned.upperBound <= start + samples.count)
        return AudioWindow(
            block: block, stage: .final, samples: samples, audioStart: start, span: owned,
            retainsTail: false, requiresWholeWindowDecoding: true, diagnostics: nil
        )
    }

    func starting(at sample: Int) -> AudioWindow {
        guard span.lowerBound < sample, sample < span.upperBound else { return self }
        // Both passes use the overlap for decoding and alignment. Only ownership moves.
        return AudioWindow(
            block: block, stage: stage, samples: samples,
            audioStart: audioStart, span: sample..<span.upperBound, retainsTail: retainsTail,
            requiresWholeWindowDecoding: requiresWholeWindowDecoding, diagnostics: diagnostics,
            canCommitDraft: canCommitDraft
        )
    }
}

public struct AudioWindows {
    public static let sampleRate = 16_000

    package static let frame = 320
    private static let initialPreviewHop = 9_600
    private static let mediumPreviewHop = 16_000
    private static let longPreviewHop = 24_000
    private static let mediumPreviewElapsed = 32_000
    private static let longPreviewElapsed = 80_000
    private static let softMaximumAudio = 56_000
    private static let softClosingSilence = 4_160
    private static let maximumAudio = 144_000
    private static let previewLength = maximumAudio
    private static let closingSilence = 8_000
    private static let leadingAudio = 3_200
    private static let trailingAudio = 5_600
    package static let minimumSpeech = 1_920
    private static let retainedTail = 19_200
    private static let boundaryContext = 9_600
    private static let forcedBoundarySearchNearestTail = 9_600
    private static let forcedBoundarySearchFarthestTail = 40_000
    private static let forcedBoundaryMinimumPause = 1_600
    // A 100 ms quiet run is enough to prefer a pause over the arbitrary fallback,
    // but it is not enough evidence for a hard audio split: voiceless consonant
    // closures can be similarly short. Require a 140 ms low-energy run with an
    // 80 ms very quiet core at the selected point and 50 ms of quiet margin on
    // both sides before removing the decoding overlap.
    private static let forcedBoundarySampleAccurateMinimumPause = 2_240
    private static let forcedBoundarySampleAccurateCorePause = 1_280
    private static let forcedBoundarySampleAccurateEdgeMargin = 800
    private static let terminalPunctuationClosingSilence = 3_840
    private static let terminalPunctuationMaximumDraftLag = 9_600

    package static let minimumThreshold: Float = 0.000025
    private static let noiseFloorMultiplier: Float = 4.0
    private static let maximumNoiseFloor: Float = 0.0003
    private static let noiseFloorFallRate: Float = 0.15
    private static let noiseFloorUnvoicedRiseRate: Float = 0.05
    private static let noiseFloorVoicedRiseRate: Float = 0.015

    private struct FrameObservation {
        let start: Int
        let end: Int
        let energy: Float
        let rawVoiced: Bool
    }

    private struct DraftEndpoint {
        let audioEnd: Int
        let endsWithTerminalPunctuation: Bool
    }

    private struct ForcedBoundary {
        let center: Int
        let sampleAccurateCenter: Int
        let sampleAccurate: Bool
        let usesFallback: Bool
    }

    private struct Block {
        let id: Int
        let start: Int
        let audioStart: Int
        let speechStart: Int
        var samples: [Float]
        var lastSpeechEnd: Int
        var speechSamples: Int
        var newSpeech: Int
        var lastStreamDraft: Int?
        var frames: [FrameObservation] = []
        var draftEndpoint: DraftEndpoint?
        var requiresWholeWindowDecoding = false
    }

    private var position = 0
    private var nextID = 1
    private var block: Block?
    private var preRoll: [Float] = []
    private var remainder: [Float] = []
    private var noiseFloor: Float = 0
    private let enableDrafts: Bool
    private let previewForcedContinuations: Bool
    private let sampleAccurateForcedBoundaries: Bool
    private let bridgeQuietSpeech: Bool
    let incrementalRecognition: Bool
    private var droppedInput: [Range<Int>] = []

    /// Early continuation drafts require a recognizer that trims preceding audio to the caption span.
    public init(
        enableDrafts: Bool = true,
        previewForcedContinuations: Bool = false,
        sampleAccurateForcedBoundaries: Bool = true,
        incrementalRecognition: Bool = false,
        bridgeQuietSpeech: Bool = false
    ) {
        self.enableDrafts = enableDrafts
        self.previewForcedContinuations = previewForcedContinuations
        self.sampleAccurateForcedBoundaries = sampleAccurateForcedBoundaries
        self.incrementalRecognition = incrementalRecognition
        self.bridgeQuietSpeech = bridgeQuietSpeech
    }

    var coverageBoundary: Int {
        if let block {
            return max(0, min(position, block.start))
        }
        return max(0, position - preRoll.count)
    }

    mutating func takeDroppedInput() -> [Range<Int>] {
        defer { droppedInput.removeAll(keepingCapacity: true) }
        return droppedInput
    }

    public mutating func append(_ samples: [Float]) -> [AudioWindow] {
        remainder.append(contentsOf: samples)
        var events: [AudioWindow] = []
        let complete = remainder.count / Self.frame * Self.frame
        for offset in stride(from: 0, to: complete, by: Self.frame) {
            advance(remainder[offset..<(offset + Self.frame)], into: &events)
        }
        remainder.removeFirst(complete)
        return events
    }

    mutating func updateDraftEndpoint(block id: Int, source: String, audioEnd: Int) {
        guard let active = block, active.id == id else { return }
        let terminal = Self.endsWithTerminalPunctuation(source) &&
            position - active.lastSpeechEnd < Self.terminalPunctuationClosingSilence
        block?.draftEndpoint = DraftEndpoint(
            audioEnd: audioEnd,
            endsWithTerminalPunctuation: terminal
        )
    }

    public mutating func finish() -> [AudioWindow] {
        var events: [AudioWindow] = []
        if !remainder.isEmpty {
            let last = remainder
            remainder.removeAll()
            advance(last[...], into: &events)
        }
        if let block, let job = close(block, reason: .inputFinished, closingSilence: nil) {
            events.append(job)
        }
        block = nil
        return events
    }

    private mutating func advance(_ frame: ArraySlice<Float>, into events: inout [AudioWindow]) {
        let start = position
        position += frame.count
        let energy = frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
        let threshold = max(Self.minimumThreshold, noiseFloor * Self.noiseFloorMultiplier)
        let rawVoiced = energy >= threshold
        updateNoiseFloor(energy: energy, rawVoiced: rawVoiced)

        if block == nil {
            guard rawVoiced else {
                preRoll.append(contentsOf: frame)
                preRoll = Array(preRoll.suffix(Self.leadingAudio))
                return
            }
            let paddedStart = start - preRoll.count
            block = Block(
                id: nextID, start: paddedStart, audioStart: paddedStart, speechStart: start, samples: preRoll,
                lastSpeechEnd: start, speechSamples: 0, newSpeech: 0
            )
            nextID += 1
            preRoll.removeAll(keepingCapacity: true)
        }
        block?.samples.append(contentsOf: frame)
        block?.frames.append(FrameObservation(start: start, end: position, energy: energy, rawVoiced: rawVoiced))
        if rawVoiced {
            block?.lastSpeechEnd = position
            block?.speechSamples += frame.count
            block?.newSpeech += frame.count
        } else if bridgeQuietSpeech, let active = block, active.speechSamples >= Self.minimumSpeech,
                  energy >= threshold * 0.5 {
            // Use 3 dB of hysteresis only for the endpoint of confirmed speech.
            // A low-amplitude mixdown must not trigger a new turn or a draft.
            block?.lastSpeechEnd = position
        }

        guard let active = block else { return }
        let elapsed = position - active.start
        let silencePolicy = closingSilencePolicy(for: active, elapsed: elapsed)
        if position - active.lastSpeechEnd >= silencePolicy.limit {
            if let job = close(
                active,
                reason: silencePolicy.terminalPunctuation ? .terminalPunctuation : .silence,
                closingSilence: silencePolicy.limit
            ) {
                events.append(job)
            }
            let available = incrementalRecognition ? max(0, position - active.lastSpeechEnd - Self.trailingAudio) : Self.leadingAudio
            preRoll = Array(active.samples.suffix(min(Self.leadingAudio, available)))
            block = nil
        } else if incrementalRecognition {
            // A live decoder cannot rewind audio already consumed by a draft.
            // Its final must always extend (or exactly match) the last draft.
            if elapsed >= Self.maximumAudio {
                events.append(window(
                    active, stage: .final, span: active.start..<position,
                    retainsTail: false, closeReason: .forcedFallback
                ))
                block = nil
                preRoll.removeAll(keepingCapacity: true)
            } else if enableDrafts && active.speechSamples >= Self.minimumSpeech &&
                        position - (active.lastStreamDraft ?? active.speechStart) >= 2_560 &&
                        position <= active.lastSpeechEnd + Self.trailingAudio {
                events.append(draftWindow(active))
                block?.lastStreamDraft = position
            }
        } else if elapsed >= Self.maximumAudio {
            let fallback = position - Self.retainedTail
            let forcedBoundary = Self.pauseAwareForcedBoundary(in: active, fallback: fallback, trigger: position)
            let sampleAccurate = forcedBoundary.sampleAccurate && sampleAccurateForcedBoundaries
            let boundary = sampleAccurate ? forcedBoundary.sampleAccurateCenter : forcedBoundary.center
            events.append(window(
                active,
                stage: .final,
                span: active.start..<boundary,
                retainsTail: !sampleAccurate,
                closeReason: forcedBoundary.usesFallback ? .forcedFallback : .forcedPause,
                forcedBoundaryFallback: fallback,
                requiresWholeWindowDecoding: active.requiresWholeWindowDecoding || sampleAccurate
            ))
            let contextStart = sampleAccurate
                ? boundary
                : max(active.audioStart, boundary - Self.boundaryContext)
            let continuation = Block(
                id: nextID, start: boundary, audioStart: contextStart, speechStart: active.speechStart,
                samples: Array(active.samples[(contextStart - active.audioStart)...]),
                lastSpeechEnd: active.lastSpeechEnd, speechSamples: Self.minimumSpeech, newSpeech: 0,
                requiresWholeWindowDecoding: sampleAccurate
            )
            block = continuation
            nextID += 1
            if enableDrafts && previewForcedContinuations {
                events.append(draftWindow(continuation))
            }
        } else if enableDrafts && active.newSpeech >= Self.previewHop(speechElapsed: position - active.speechStart) {
            events.append(draftWindow(active))
            block?.newSpeech = 0
        }
    }

    private func draftWindow(_ block: Block) -> AudioWindow {
        let first = max(block.start, position - Self.previewLength)
        let audioStart = previewForcedContinuations && first == block.start ? block.audioStart : first
        let samples = Array(block.samples[(audioStart - block.audioStart)...])
        return AudioWindow(
            block: block.id, stage: .draft, samples: samples,
            audioStart: audioStart, span: first..<position, retainsTail: false,
            requiresWholeWindowDecoding: block.requiresWholeWindowDecoding,
            diagnostics: AudioWindowDiagnostics(
                speechStart: block.speechStart,
                speechEnd: block.lastSpeechEnd,
                decisionPosition: position,
                closeReason: nil,
                closingSilence: nil
            ),
            // Later previews can contain speech owned by the next final. Without
            // token timestamps only the guaranteed part is safe to commit.
            canCommitDraft: incrementalRecognition ||
                position - block.start <= Self.maximumAudio - Self.forcedBoundarySearchFarthestTail
        )
    }

    private func closingSilencePolicy(for active: Block, elapsed: Int) -> (limit: Int, terminalPunctuation: Bool) {
        let standard = elapsed >= Self.softMaximumAudio ? Self.softClosingSilence : Self.closingSilence
        guard let endpoint = active.draftEndpoint, endpoint.endsWithTerminalPunctuation else {
            return (standard, false)
        }
        let draftLag = max(0, active.lastSpeechEnd - endpoint.audioEnd)
        guard draftLag <= Self.terminalPunctuationMaximumDraftLag else {
            return (standard, false)
        }
        return (min(standard, Self.terminalPunctuationClosingSilence), true)
    }

    private static func endsWithTerminalPunctuation(_ source: String) -> Bool {
        let terminal: Set<Character> = [".", "?", "!", "。", "？", "！"]
        let closers: Set<Character> = [")", "]", "}", "”", "’", "」", "』", "）", "］", "｝", "»"]
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        for character in trimmed.reversed() where !closers.contains(character) {
            return terminal.contains(character)
        }
        return false
    }

    private static func pauseAwareForcedBoundary(in block: Block, fallback: Int, trigger: Int) -> ForcedBoundary {
        let fallbackBoundary = ForcedBoundary(
            center: fallback, sampleAccurateCenter: fallback, sampleAccurate: false, usesFallback: true
        )
        let lower = max(block.start + minimumSpeech, trigger - forcedBoundarySearchFarthestTail)
        let upper = trigger - forcedBoundarySearchNearestTail
        guard lower < upper else { return fallbackBoundary }

        let searchFrames = block.frames.filter { $0.end > lower && $0.start < upper }
        guard let peakEnergy = searchFrames.map(\.energy).max(), peakEnergy > 0 else { return fallbackBoundary }
        let quietEnergyLimit = max(minimumThreshold, peakEnergy * 0.005)
        let veryQuietEnergyLimit = max(minimumThreshold, peakEnergy * 0.0005)
        let isQuiet = { (frame: FrameObservation) in
            !frame.rawVoiced || frame.energy <= quietEnergyLimit
        }
        let isVeryQuiet = { (frame: FrameObservation) in
            frame.energy <= veryQuietEnergyLimit
        }

        var runs: [(start: Int, end: Int, coreStart: Int, coreEnd: Int)] = []
        var runStart: Int?
        var runEnd = 0
        var coreRunStart: Int?
        var bestCoreStart = 0
        var bestCoreEnd = 0
        var bestCoreDuration = 0
        for frame in searchFrames {
            if isQuiet(frame) {
                if runStart == nil {
                    runStart = frame.start
                    coreRunStart = nil
                    bestCoreStart = 0
                    bestCoreEnd = 0
                    bestCoreDuration = 0
                }
                runEnd = frame.end
                if isVeryQuiet(frame) {
                    let coreStart = coreRunStart ?? frame.start
                    coreRunStart = coreStart
                    let coreDuration = frame.end - coreStart
                    if coreDuration > bestCoreDuration {
                        bestCoreDuration = coreDuration
                        bestCoreStart = coreStart
                        bestCoreEnd = frame.end
                    }
                } else {
                    coreRunStart = nil
                }
            } else if let start = runStart {
                runs.append((start, runEnd, bestCoreStart, bestCoreEnd))
                runStart = nil
            }
        }
        if let start = runStart {
            runs.append((start, runEnd, bestCoreStart, bestCoreEnd))
        }

        var best: (center: Int, duration: Int, distance: Int, start: Int, end: Int, coreStart: Int, coreEnd: Int)?
        for run in runs {
            let overlapStart = max(run.start, lower)
            let overlapEnd = min(run.end, upper)
            let overlap = overlapEnd - overlapStart
            guard overlap >= forcedBoundaryMinimumPause else { continue }
            let fullDuration = run.end - run.start
            let unclampedCenter = run.start + fullDuration / 2
            let center = min(max(unclampedCenter, overlapStart), overlapEnd)
            let distance = abs(center - fallback)
            if let current = best {
                if fullDuration < current.duration ||
                    (fullDuration == current.duration && distance >= current.distance) {
                    continue
                }
            }
            best = (center, fullDuration, distance, run.start, run.end, run.coreStart, run.coreEnd)
        }
        guard let best else { return fallbackBoundary }

        let coreDuration = best.coreEnd - best.coreStart
        let coreCenter = best.coreStart + coreDuration / 2
        let lowEnergyRun = contiguousLowEnergyRun(
            containing: coreCenter, in: searchFrames, energyLimit: quietEnergyLimit
        )
        let lowEnergyDuration = lowEnergyRun.map { $0.end - $0.start } ?? 0
        let edgeMargin = lowEnergyRun.map { min(coreCenter - $0.start, $0.end - coreCenter) } ?? 0
        let centerInCore = best.coreStart <= coreCenter && coreCenter < best.coreEnd
        let sampleAccurate = lowEnergyDuration >= forcedBoundarySampleAccurateMinimumPause &&
            coreDuration >= forcedBoundarySampleAccurateCorePause &&
            edgeMargin >= forcedBoundarySampleAccurateEdgeMargin &&
            centerInCore
        return ForcedBoundary(
            center: best.center,
            sampleAccurateCenter: coreCenter,
            sampleAccurate: sampleAccurate,
            usesFallback: false
        )
    }

    private static func contiguousLowEnergyRun(
        containing center: Int,
        in frames: [FrameObservation],
        energyLimit: Float
    ) -> (start: Int, end: Int)? {
        guard let index = frames.firstIndex(where: { $0.start <= center && center < $0.end }),
              frames[index].energy <= energyLimit else { return nil }
        var lowerIndex = index
        var upperIndex = index
        while lowerIndex > frames.startIndex,
              frames[lowerIndex - 1].end == frames[lowerIndex].start,
              frames[lowerIndex - 1].energy <= energyLimit {
            lowerIndex -= 1
        }
        while upperIndex + 1 < frames.endIndex,
              frames[upperIndex].end == frames[upperIndex + 1].start,
              frames[upperIndex + 1].energy <= energyLimit {
            upperIndex += 1
        }
        return (frames[lowerIndex].start, frames[upperIndex].end)
    }

    private static func previewHop(speechElapsed: Int) -> Int {
        if speechElapsed >= longPreviewElapsed { return longPreviewHop }
        if speechElapsed >= mediumPreviewElapsed { return mediumPreviewHop }
        return initialPreviewHop
    }

    private mutating func updateNoiseFloor(energy: Float, rawVoiced: Bool) {
        let target = min(energy, Self.maximumNoiseFloor)
        if target < noiseFloor {
            noiseFloor += Self.noiseFloorFallRate * (target - noiseFloor)
        } else if !rawVoiced {
            noiseFloor += Self.noiseFloorUnvoicedRiseRate * (target - noiseFloor)
        } else {
            noiseFloor += Self.noiseFloorVoicedRiseRate * (target - noiseFloor)
        }
    }

    private mutating func close(
        _ active: Block, reason: AudioWindowCloseReason, closingSilence: Int?
    ) -> AudioWindow? {
        let end = min(position, active.lastSpeechEnd + Self.trailingAudio)
        guard active.speechSamples >= Self.minimumSpeech, end > active.start else {
            if position > active.start { droppedInput.append(active.start..<position) }
            return nil
        }
        return window(
            active,
            stage: .final,
            span: active.start..<end,
            retainsTail: false,
            closeReason: reason,
            closingSilence: closingSilence
        )
    }

    private func window(
        _ block: Block,
        stage: CaptionStage,
        span: Range<Int>,
        retainsTail: Bool,
        closeReason: AudioWindowCloseReason,
        closingSilence: Int? = nil,
        forcedBoundaryFallback: Int? = nil,
        requiresWholeWindowDecoding: Bool? = nil
    ) -> AudioWindow {
        let samples = retainsTail ? block.samples : Array(block.samples.prefix(span.upperBound - block.audioStart))
        return AudioWindow(
            block: block.id, stage: stage, samples: samples, audioStart: block.audioStart,
            span: span, retainsTail: retainsTail,
            requiresWholeWindowDecoding: requiresWholeWindowDecoding ?? block.requiresWholeWindowDecoding,
            diagnostics: AudioWindowDiagnostics(
                speechStart: block.speechStart,
                speechEnd: block.lastSpeechEnd,
                decisionPosition: position,
                closeReason: closeReason,
                closingSilence: closingSilence,
                forcedBoundaryFallback: forcedBoundaryFallback
            )
        )
    }
}
