import Foundation

/// Both tracks use the same 16 kHz timeline. The first sample is the earliest
/// input timestamp, including any lead-in captured before the other input starts.
struct AudioPair {
    static let rate = 16_000
    let start: Int
    let local: [Float]
    let peer: [Float]

    var pcm: Data {
        func quantize(_ value: Float) -> Int16 {
            guard value.isFinite else { return 0 }
            return Int16(clamping: Int((min(1, max(-1, value)) * 32768).rounded())).littleEndian
        }
        var stereo = [Int16]()
        stereo.reserveCapacity(2 * local.count)
        for i in local.indices {
            stereo.append(quantize(local[i]))
            stereo.append(quantize(peer[i]))
        }
        return stereo.withUnsafeBytes { Data($0) }
    }
}

struct PairGain {
    var localDB: Float = 0
    var peerDB: Float = 0

    func apply(_ pair: AudioPair) -> AudioPair {
        func scale(_ input: [Float], db: Float) -> [Float] {
            guard db != 0 else { return input }
            let gain = pow(10, db / 20)
            return input.map { min(1, max(-1, $0 * gain)) }
        }
        return AudioPair(start: pair.start, local: scale(pair.local, db: localDB), peer: scale(pair.peer, db: peerDB))
    }
}

struct PairTiming: Encodable {
    struct Track: Encodable {
        var leadFrames = 0
        var gapFrames = 0
        var trimmedFrames = 0
        var repeatedFrames = 0
        var tailFrames = 0
        var peak = Float(0)
        var peakQueuedFrames: Int?
    }
    let sampleRate = AudioPair.rate
    var frames = 0
    var local = Track()
    var peer = Track()
    var bleed: MicrophoneBleed.Counts?
    var isolation: IsolationTiming?
    var turns: TurnCursor.Summary?
}

/// A zero inserted for an unavailable input is not observed silence.
struct PairGaps {
    var localUntil = 0
    var peerUntil = 0
}

/// Read only when the previous packet has drained. The bounded input queues
/// provide backpressure for files and report overruns for live capture.
struct PairAligner {
    private struct Track {
        var pending: ArraySlice<Float> = []
        var ended = false
        var previousStart: Double?
        var lastSample = Float(0)
        var unobservedUntil = 0
        var needsPacket: Bool { !ended && pending.isEmpty }

        mutating func supply(_ packet: AudioPacket?, origin: Double, at position: Int,
                             timing: inout PairTiming.Track) throws {
            guard let packet else {
                ended = true
                return
            }
            let start = try PairAligner.time(packet)
            let delta = (start - origin) * Double(AudioPair.rate) - Double(position)
            guard abs(delta) <= 5 * Double(AudioPair.rate),
                  previousStart.map({ start > $0 }) ?? true else {
                throw JimakuError("音声入力の時刻が逆行したか，ずれが5秒を超えた．")
            }
            let offset = Int(delta.rounded())
            if offset > 0 {
                let first = previousStart == nil
                // A one-frame device clock correction should not insert a click.
                let repeatLast = !first && offset == 1
                if !repeatLast { unobservedUntil = position + offset }
                if first { timing.leadFrames += offset }
                else if repeatLast { timing.repeatedFrames += offset }
                else { timing.gapFrames += offset }
                pending = ArraySlice(repeating: repeatLast ? lastSample : 0, count: offset)
                pending.append(contentsOf: packet.samples)
            } else {
                let trim = min(-offset, packet.samples.count)
                timing.trimmedFrames += trim
                pending = packet.samples.dropFirst(trim)
            }
            previousStart = start
            if let sample = pending.last { lastSample = sample }
        }

        mutating func take(_ count: Int, timing: inout PairTiming.Track) -> [Float] {
            if ended {
                timing.tailFrames += count
                return Array(repeating: 0, count: count)
            }
            let samples = Array(pending.prefix(count))
            pending.removeFirst(count)
            for value in samples { timing.peak = max(timing.peak, abs(value)) }
            return samples
        }
    }

    let origin: Double
    private var a = Track()
    private var b = Track()
    private(set) var timing = PairTiming()
    var needsLocal: Bool { a.needsPacket }
    var needsPeer: Bool { b.needsPacket }
    var ended: Bool { a.ended && b.ended }
    var gaps: PairGaps {
        PairGaps(localUntil: a.ended ? timing.frames : a.unobservedUntil,
                 peerUntil: b.ended ? timing.frames : b.unobservedUntil)
    }

    private static func time(_ packet: AudioPacket) throws -> Double {
        guard let time = packet.startSeconds, time.isFinite, time >= 0,
              !packet.samples.isEmpty, packet.samples.allSatisfy(\.isFinite) else {
            throw JimakuError("音声入力に有効な取得時刻またはサンプルがない．")
        }
        return time
    }

    init(local: AudioPacket, peer: AudioPacket?) throws {
        let first = try Self.time(local)
        origin = try min(first, peer.map(Self.time) ?? first)
        try supplyLocal(local)
        try supplyPeer(peer)
    }

    mutating func supplyLocal(_ packet: AudioPacket?) throws {
        try a.supply(packet, origin: origin, at: timing.frames, timing: &timing.local)
    }

    mutating func supplyPeer(_ packet: AudioPacket?) throws {
        try b.supply(packet, origin: origin, at: timing.frames, timing: &timing.peer)
    }

    mutating func next(limit: Int = 1_280) -> AudioPair? {
        guard !ended, !needsLocal, !needsPeer, limit > 0 else { return nil }
        let count = min(limit, a.ended ? limit : a.pending.count, b.ended ? limit : b.pending.count)
        let pair = AudioPair(start: timing.frames, local: a.take(count, timing: &timing.local),
                             peer: b.take(count, timing: &timing.peer))
        timing.frames += count
        return pair
    }
}

@MainActor
final class PairedInput {
    private let local: any AudioInput
    private let peer: (any AudioInput)?
    private let isolation: IsolationWorker?
    private let live: Bool
    private var lastPacket = ContinuousClock.now
    private var stalled = false
    private var stopped = false
    private(set) var liveOrigin: Double?
    private(set) var gaps = PairGaps()

    init(local: any AudioInput, peer: any AudioInput, live: Bool) {
        self.local = local
        self.peer = peer
        self.isolation = nil
        self.live = live
    }

    init(mixture: any AudioInput, isolation: IsolationWorker, live: Bool) {
        self.local = mixture
        self.peer = nil
        self.isolation = isolation
        self.live = live
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        local.stop()
        peer?.stop()
        isolation?.stop()
    }

    func read(limit: Int? = nil, suppressBleed: Bool = false, gain: PairGain = PairGain(),
              deliver: (AudioPair) async throws -> Void) async throws -> PairTiming {
        let watchdog = Task { @MainActor [weak self] in
            while let self, self.live, !self.stopped {
                try await Task.sleep(for: .seconds(1))
                if self.lastPacket.duration(to: .now) >= .seconds(5) {
                    self.stalled = true
                    self.stop()
                    return
                }
            }
        }
        defer {
            watchdog.cancel()
            stop()
        }
        var left = local.pairedPackets.makeAsyncIterator()
        var right = peer?.pairedPackets.makeAsyncIterator()
        guard let first = try await left.next() else {
            throw JimakuError("音声入力からデータを受信できなかった．")
        }
        let second = try await right?.next()
        guard second != nil || isolation != nil else {
            throw JimakuError("両方の音声入力からデータを受信できなかった．")
        }
        var aligner = try PairAligner(local: first, peer: second)
        if live { liveOrigin = aligner.origin }
        var filter = suppressBleed ? MicrophoneBleed() : nil
        while !aligner.ended {
            try Task.checkCancellation()
            if aligner.needsLocal { try aligner.supplyLocal(await left.next()) }
            if aligner.needsPeer { try aligner.supplyPeer(await right?.next()) }
            if stalled { throw JimakuError("音声入力が5秒以上停止した．") }
            lastPacket = .now
            let remaining = (limit ?? .max) - aligner.timing.frames
            if let raw = aligner.next(limit: min(remaining, 1_280)) {
                gaps = aligner.gaps
                if let isolation {
                    try await isolation.append(raw.local, deliver: deliver)
                } else {
                    let pair = gain.apply(raw)
                    for output in filter?.append(pair) ?? [pair] { try await deliver(output) }
                }
                if aligner.timing.frames == limit { break }
            }
        }
        if stalled { throw JimakuError("音声入力が5秒以上停止した．") }
        var timing = aligner.timing
        timing.local.peakQueuedFrames = local.backlog?.peak
        timing.peer.peakQueuedFrames = peer?.backlog?.peak
        if let isolation { return try await isolation.finish(timing, deliver: deliver) }
        for output in filter?.finish() ?? [] { try await deliver(output) }
        timing.bleed = filter?.counts
        return timing
    }
}
