import Foundation

public enum CaptionStage: String, Codable, Sendable {
    case draft
    case final
}

public struct AudioWindow: Sendable {
    public let block: Int
    public let stage: CaptionStage
    public let samples: [Float]
    public let audioStart: Int
    public let span: Range<Int>
    public let retainsTail: Bool

    public var audioEnd: Int { audioStart + samples.count }
    public var hasBoundaryContext: Bool { audioStart < span.lowerBound || audioEnd > span.upperBound }

    func starting(at sample: Int) -> AudioWindow {
        guard span.lowerBound < sample, sample < span.upperBound else { return self }
        // Both passes use the overlap for decoding and alignment. Only ownership moves.
        return AudioWindow(
            block: block, stage: stage, samples: samples,
            audioStart: audioStart, span: sample..<span.upperBound, retainsTail: retainsTail
        )
    }
}

public struct AudioWindows {
    public static let sampleRate = 16_000

    private static let frame = 320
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
    private static let minimumSpeech = 1_920
    private static let retainedTail = 19_200
    private static let boundaryContext = 9_600

    private static let minimumThreshold: Float = 0.000025
    private static let noiseFloorMultiplier: Float = 4.0
    private static let maximumNoiseFloor: Float = 0.0003
    private static let noiseFloorFallRate: Float = 0.15
    private static let noiseFloorUnvoicedRiseRate: Float = 0.05
    private static let noiseFloorVoicedRiseRate: Float = 0.015
    private static let hangoverFrames = 4

    private struct Block {
        let id: Int
        let start: Int
        let audioStart: Int
        let speechStart: Int
        var samples: [Float]
        var lastSpeechEnd: Int
        var speechSamples: Int
        var newSpeech: Int
    }

    private var position = 0
    private var nextID = 1
    private var block: Block?
    private var preRoll: [Float] = []
    private var remainder: [Float] = []
    private var noiseFloor: Float = 0
    private var hangover = 0
    private let enableDrafts: Bool
    private let previewForcedContinuations: Bool
    private var droppedInput: [Range<Int>] = []

    /// Early continuation drafts require a recognizer that trims preceding audio to the caption span.
    public init(enableDrafts: Bool = true, previewForcedContinuations: Bool = false) {
        self.enableDrafts = enableDrafts
        self.previewForcedContinuations = previewForcedContinuations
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

    public mutating func finish() -> [AudioWindow] {
        var events: [AudioWindow] = []
        if !remainder.isEmpty {
            let last = remainder
            remainder.removeAll()
            advance(last[...], into: &events)
        }
        if let block, let job = close(block) {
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
        let voiced: Bool
        if rawVoiced {
            hangover = Self.hangoverFrames
            voiced = true
        } else if hangover > 0 {
            hangover -= 1
            voiced = true
        } else {
            voiced = false
        }
        updateNoiseFloor(energy: energy, rawVoiced: rawVoiced)

        if block == nil {
            guard voiced else {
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
        if voiced {
            block?.lastSpeechEnd = position
            block?.speechSamples += frame.count
            block?.newSpeech += frame.count
        }

        guard let active = block else { return }
        let elapsed = position - active.start
        let silenceLimit = elapsed >= Self.softMaximumAudio ? Self.softClosingSilence : Self.closingSilence
        if position - active.lastSpeechEnd >= silenceLimit {
            if let job = close(active) {
                events.append(job)
            }
            preRoll = Array(active.samples.suffix(Self.leadingAudio))
            block = nil
        } else if elapsed >= Self.maximumAudio {
            let boundary = position - Self.retainedTail
            events.append(window(active, stage: .final, span: active.start..<boundary, retainsTail: true))
            let contextStart = boundary - Self.boundaryContext
            let continuation = Block(
                id: nextID, start: boundary, audioStart: contextStart, speechStart: active.speechStart,
                samples: Array(active.samples[(contextStart - active.audioStart)...]),
                lastSpeechEnd: active.lastSpeechEnd, speechSamples: Self.minimumSpeech, newSpeech: 0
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
            audioStart: audioStart, span: first..<position, retainsTail: false
        )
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

    private mutating func close(_ active: Block) -> AudioWindow? {
        let end = min(position, active.lastSpeechEnd + Self.trailingAudio)
        guard active.speechSamples >= Self.minimumSpeech, end > active.start else {
            if position > active.start {
                droppedInput.append(active.start..<position)
            }
            return nil
        }
        return window(active, stage: .final, span: active.start..<end, retainsTail: false)
    }

    private func window(
        _ block: Block, stage: CaptionStage, span: Range<Int>, retainsTail: Bool
    ) -> AudioWindow {
        let samples = retainsTail ? block.samples : Array(block.samples.prefix(span.upperBound - block.audioStart))
        return AudioWindow(
            block: block.id, stage: stage, samples: samples, audioStart: block.audioStart,
            span: span, retainsTail: retainsTail
        )
    }
}
