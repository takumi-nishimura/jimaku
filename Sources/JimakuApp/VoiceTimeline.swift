import AVFoundation
import Foundation

/// A diarization ID is never a persistent identity. Only independently matched
/// intervals receive a label, even when a number recurs later in a recording.
struct VoiceTimeline {
    private var spans: [SpeakerTurn] = []
    var unavailable = false

    private func adjacent(_ first: SpeakerTurn, _ next: SpeakerTurn) -> Bool {
        (first.end * 16_000).rounded() == (next.start * 16_000).rounded()
    }

    mutating func append(_ turns: [SpeakerTurn]) {
        for turn in turns {
            guard let speaker = turn.speaker else { continue }
            // The diarizer reports seconds. Boundaries computed from hops and
            // frame indices can differ slightly even at the same PCM sample.
            if let last = spans.last, last.speaker == speaker, adjacent(last, turn) {
                spans[spans.count - 1] = SpeakerTurn(start: last.start, end: turn.end, speaker: speaker)
            } else {
                spans.append(turn)
            }
        }
    }

    var candidates: [SpeakerTurn] {
        var result: [SpeakerTurn] = []
        for span in spans {
            let start = Int((span.start * 16_000).rounded())
            let length = Int((span.end * 16_000).rounded()) - start
            guard length >= 32_000 else { continue }
            let count = (length + 95_999) / 96_000
            for index in 0..<count {
                let a = start + length * index / count
                let b = start + length * (index + 1) / count
                result.append(SpeakerTurn(start: Double(a) / 16_000, end: Double(b) / 16_000, speaker: span.speaker))
            }
        }
        return result
    }

    /// Keep a potentially unfinished turn across diarizer responses. Split
    /// sustained speech with margin above ECAPA's two active seconds per
    /// check. Natural pauses within a turn do not count as active audio.
    mutating func takeCompleted(through end: Double, final: Bool) -> (turns: [SpeakerTurn], keepFrom: Double) {
        var tail: [SpeakerTurn] = []
        if !final, let last = spans.last, abs(last.end - end) < 1.0 / 32_000 {
            if last.end - last.start >= 6 {
                let split = last.end - 3
                spans[spans.count - 1] = SpeakerTurn(start: last.start, end: split, speaker: last.speaker)
                tail = [SpeakerTurn(start: split, end: last.end, speaker: last.speaker)]
            } else {
                // Hold a short continuous run until the next silence or
                // overlap, even if the predicted number briefly flickers.
                var first = spans.count - 1
                while first > 0, last.end - spans[first - 1].start <= 6,
                      adjacent(spans[first - 1], spans[first]) {
                    first -= 1
                }
                tail = Array(spans[first...])
                spans.removeSubrange(first...)
            }
        }
        var ready: [SpeakerTurn] = []
        var first = 0
        for i in spans.indices {
            if i + 1 < spans.count, adjacent(spans[i], spans[i + 1]) { continue }
            let group = spans[first...i]
            let duration = spans[i].end - spans[first].start
            // Only recheck repeated switches inside one uninterrupted
            // utterance. A nil candidate can never become a self match.
            if group.count >= 3, (3...6).contains(duration), Set(group.map(\.speaker)).count == 2 {
                ready.append(SpeakerTurn(start: spans[first].start, end: spans[i].end, speaker: nil))
            } else {
                ready += VoiceTimeline(spans: Array(group)).candidates
            }
            first = i + 1
        }
        spans = tail
        return (ready, tail.first?.start ?? end)
    }

    static func read(_ span: SpeakerTurn, file: AVAudioFile, buffer: AVAudioPCMBuffer) throws -> [Float] {
        let start = AVAudioFramePosition((span.start * 16_000).rounded())
        let count = Int(((span.end - span.start) * 16_000).rounded())
        file.framePosition = start
        guard file.framePosition == start else { throw JimakuError("照合区間の開始位置に移動できなかった．") }
        var pcm: [Float] = []
        pcm.reserveCapacity(count)
        // AVAudioFile can return a short nonterminal read after a seek.
        while pcm.count < count {
            let wanted = min(Int(buffer.frameCapacity), count - pcm.count)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(wanted))
            guard buffer.frameLength > 0, buffer.frameLength <= wanted, let channel = buffer.floatChannelData?[0] else {
                throw JimakuError("照合区間の音声を最後まで読み込めなかった．")
            }
            pcm.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return pcm
    }

    @MainActor
    func match(audio: URL, state: URL, interrupted: () -> Bool) async throws -> [SpeakerTurn] {
        let intervals = candidates
        if intervals.isEmpty { return [] }
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192)
        else { throw JimakuError("話者照合は16 kHzモノラルの録音に対応しています．") }
        let worker = try VoiceProfileWorker(state: state, action: "match")
        defer { worker.stop() }
        guard try await worker.exchange() == "ready" else { throw JimakuError("声の照合を開始できなかった．") }
        var matches: [SpeakerTurn] = []
        for span in intervals {
            if interrupted() { return [] }
            let pcm = try Self.read(span, file: file, buffer: buffer)
            switch try await worker.exchange(pcm) {
            case "self": matches.append(span)
            case "unknown": break
            default: throw JimakuError("照合結果が不正です．")
            }
        }
        return matches
    }
}
