import Foundation

/// Frame positions and the order of the two listeners match "jimaku audio turns".
struct TurnCursor {
    static let size = 1_280
    static let rate = AudioPair.rate

    struct Summary: Encodable {
        var predictions = 0
        var remainder = 0
        var stale = 0
    }

    struct Wait: Encodable, Equatable {
        var local = true
        var peer = true
    }

    struct Frame: Decodable {
        let time_sec: Double
        let vad: [Double]
        let p_bins_now: [Double]
        let p_bins_future: [Double]
        let p_now: [Double]
        let p_future: [Double]
        let p_bins: [[Double]]

        func validate(at end: Int) throws {
            func valid(_ values: [Double], _ count: Int) -> Bool {
                values.count == count && values.allSatisfy { $0.isFinite && (0...1).contains($0) }
            }
            let seconds = Double(end) / Double(TurnCursor.rate)
            guard abs(time_sec - seconds) <= max(1e-5, seconds * 1e-9),
                  [vad, p_bins_now, p_bins_future, p_now, p_future].allSatisfy({ valid($0, 2) }),
                  p_bins.count == 2, p_bins.allSatisfy({ valid($0, 4) }) else {
                throw JimakuError("発話交替の予測時刻または確率が不正だった．")
            }
        }
    }

    struct Response: Decodable {
        let type: String
        let id: String?
        let seq: Int?
        let frame: Frame?
        let frames: Int?
    }

    private struct Listener {
        var samples = [Float]()
        var quiet = 0
        var blocked = false
        var power = Float(0)

        mutating func append(_ input: ArraySlice<Float>, missing: Bool) {
            // Detect onsets before submitting the full 80 ms to VAP. Summing
            // in fixed 20 ms windows keeps the result independent of packet size.
            if missing { hold() }
            for sample in input {
                samples.append(sample)
                power += sample * sample
                if power >= 320 * 0.005 * 0.005 { hold() }
                if samples.count.isMultiple(of: 320) { power = 0 }
            }
        }

        mutating func hold() {
            quiet = 0
            blocked = true
        }

        mutating func complete(_ frame: Frame, index: Int, stale: Bool) {
            let busy = blocked || stale || max(frame.vad[index], frame.p_bins_now[index]) >= 0.5
            quiet = busy ? 0 : min(3, quiet + 1)
            samples.removeAll(keepingCapacity: true)
            power = 0
            blocked = false
        }
    }

    private var local = Listener()
    private var peer = Listener()
    private(set) var summary = Summary()
    private(set) var ended = false
    var position: Int { summary.predictions * Self.size + local.samples.count }
    var wait: Wait { Wait(local: local.quiet < 3, peer: peer.quiet < 3) }
    var full: Bool { local.samples.count == Self.size }

    mutating func expire() {
        local.hold()
        peer.hold()
    }

    /// Consume at most one VAP frame, retaining any incomplete frame across calls.
    mutating func append(_ pair: AudioPair, offset: Int, unobserved: PairGaps) throws -> Int {
        guard !ended, !full, pair.start >= 0, offset >= 0, offset < pair.local.count,
              pair.local.count == pair.peer.count, pair.start == position - offset else {
            throw JimakuError("発話交替の入力に欠落または重複がある．")
        }
        let range = offset..<min(pair.local.count, offset + Self.size - local.samples.count)
        let start = position
        local.append(pair.local[range], missing: start < unobserved.localUntil)
        peer.append(pair.peer[range], missing: start < unobserved.peerUntil)
        return range.upperBound
    }

    func packet() throws -> Data {
        guard full, !ended else { throw JimakuError("発話交替の入力が80 msに満たない．") }
        return AudioPair(start: position - Self.size, local: local.samples, peer: peer.samples).pcm
    }

    mutating func predict(_ response: Response, stale: Bool) throws {
        guard full, !ended, response.type == "prediction", response.id == "turns",
              response.seq == summary.predictions, let frame = response.frame else {
            throw JimakuError("発話交替の応答が入力と一致しない．")
        }
        try frame.validate(at: position)
        local.complete(frame, index: 0, stale: stale)
        peer.complete(frame, index: 1, stale: stale)
        summary.predictions += 1
        if stale { summary.stale += 1 }
    }

    mutating func finish(_ response: Response, samples: Int) throws -> Summary {
        guard !ended, !full, response.type == "end", response.id == "turns",
              response.frames == summary.predictions, samples == position else {
            throw JimakuError("発話交替の応答が入力の末尾まで届かなかった．")
        }
        ended = true
        summary.remainder = local.samples.count
        return summary
    }
}
