import Foundation
import JimakuCore

enum LiveVoiceMode: String {
    case registered = "live"
    case anonymous = "live-anonymous"
}

/// Retain only the unclassified PCM and the open end of a continuous turn.
/// A reply can lag its request and a final, empty request can still add turns.
struct LiveVoiceBuffer {
    struct Candidate {
        let turn: SpeakerTurn
        let samples: [Float]
    }

    private var timeline = VoiceTimeline()
    private var samples: [Float] = []
    private var offset = 0
    private let rate = AudioWindows.sampleRate

    mutating func consume(
        _ pcm: [Float], turns: [SpeakerTurn], through end: Double, final: Bool
    ) throws -> [Candidate] {
        guard samples.count + pcm.count <= rate * 10 else {
            throw JimakuError("話者判定が遅れたため，声の照合を中止しました．")
        }
        samples.append(contentsOf: pcm)
        timeline.append(turns)
        let completed = timeline.takeCompleted(through: end, final: final)
        func position(_ seconds: Double) -> Int { Int((seconds * Double(rate)).rounded()) - offset }
        let drop = position(completed.keepFrom)
        guard (0...samples.count).contains(drop) else { throw JimakuError("Invalid speaker cursor.") }
        let result = try completed.turns.map { turn in
            let a = position(turn.start), b = position(turn.end)
            guard a >= 0, a < b, b <= drop else { throw JimakuError("Invalid speaker samples.") }
            return Candidate(turn: turn, samples: Array(samples[a..<b]))
        }
        samples.removeFirst(drop)
        offset += drop
        return result
    }
}

/// Matching is optional. Do not let a slow profile worker stall diarization,
/// text display, or the recording when the user stops a meeting.
@MainActor
final class LiveVoiceMatcher {
    private let state: URL
    private let mode: LiveVoiceMode
    private let update: (LiveSpeakerUpdate) -> Void
    private var buffer = LiveVoiceBuffer()
    private var queue: [LiveVoiceBuffer.Candidate] = []
    private var pending: Task<Void, Never>?
    private var worker: VoiceProfileWorker?
    private var stopped = false

    init(state: URL, mode: LiveVoiceMode, update: @escaping (LiveSpeakerUpdate) -> Void) {
        self.state = state
        self.mode = mode
        self.update = update
    }

    func consume(_ pcm: [Float], turns: [SpeakerTurn], through end: Double, final: Bool) {
        guard !stopped else { return }
        do {
            let candidates = try buffer.consume(pcm, turns: turns, through: end, final: final)
            for candidate in candidates {
                if queue.count >= 3 { queue.removeFirst() }
                queue.append(candidate)
            }
            // Load the matching model during the first utterance. Silence
            // alone should not start a second worker.
            if pending == nil, !queue.isEmpty || (worker == nil && turns.contains { $0.speaker != nil }) {
                pending = Task { await drain() }
            }
        } catch {
            disable()
        }
    }

    private func drain() async {
        defer { pending = nil }
        do {
            if worker == nil {
                guard !stopped else { return }
                let launched = try VoiceProfileWorker(state: state, action: mode.rawValue)
                worker = launched
                guard try await launched.exchange() == "ready" else { return disable() }
            }
            while !stopped, let worker, !queue.isEmpty {
                let candidate = queue.removeFirst()
                let turn = candidate.turn
                let outcome = try await worker.exchange(candidate.samples, liveSpeaker: UInt8(turn.speaker ?? 0))
                guard !stopped else { return }
                switch outcome {
                case "self" where mode == .registered && turn.speaker != nil: update(.match(turn))
                case "unknown": break
                default:
                    guard outcome.hasPrefix("guest:"), let number = Int(outcome.dropFirst(6)),
                          (1...8).contains(number) else { return disable() }
                    update(.guest(SpeakerTurn(start: turn.start, end: turn.end, speaker: number)))
                }
            }
        } catch {
            disable()
        }
    }

    private func disable() {
        guard !stopped else { return }
        printError("声の照合を中止し，話者分離で推定した番号だけを表示します．")
        stop()
    }

    func finish() async {
        // A file may end in the middle of a turn. Give the last match a
        // short chance to arrive, without waiting for a cold model to load.
        guard !stopped else { return }
        if let pending {
            let deadline = Task {
                try await Task.sleep(for: .seconds(1))
                stop()
            }
            await pending.value
            deadline.cancel()
        }
        stop()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pending?.cancel()
        worker?.stop()
        worker = nil
        queue.removeAll()
        buffer = LiveVoiceBuffer()
    }
}
