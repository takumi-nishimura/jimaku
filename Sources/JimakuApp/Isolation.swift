import Foundation

struct IsolationReferences {
    let local: URL?
    let peer: URL
    let speakerContext: Bool
    let resolveReplies: Bool
}

struct IsolationTiming: Encodable {
    struct SpeakerContext: Encodable {
        var adjustedWindows = 0
        var changedLocalSamples = 0
        var changedPeerSamples = 0
        var threeWayOverlapSamples = 0
    }

    var mixture = PairTiming.Track()
    var windows = 0
    var forced = 0
    var heldFrames = 0
    var recheckedWindows = 0
    var disputedLocalFrames = 0
    var disputedPeerFrames = 0
    var speakerContext: SpeakerContext?
    var unattributedReplies: UnattributedReplies.Statistics?
}

/// Absolute sample range and counts of disputed or changed samples per side.
struct IsolationCheck: Codable, Equatable {
    let start: Int
    let end: Int
    let local: Int
    let peer: Int
    var localRecovered: Bool?
    var peerRecovered: Bool?
}

/// A half-open interval on the original, mono sample clock.
struct IsolationSpan: Codable, Equatable {
    let start: Int
    let end: Int
}

/// Both intervals use the original, half-open 16 kHz sample clock.
struct ReplyLink: Decodable {
    let start: Int
    let end: Int
    let side: TranslationChannel.Side
    let anchorStart: Int
    let anchorEnd: Int

    var usesPreviousTurn: Bool { anchorEnd <= start }
}

extension AudioPair {
    var soleProjection: TranslationChannel.Side? {
        let left = local.contains { $0 != 0 }, right = peer.contains { $0 != 0 }
        guard left != right else { return nil }
        return left ? .local : .peer
    }
}

struct IsolationCursor {
    struct Message: Decodable {
        let type: String
        let rate: Int?
        let version: Int?
        let seq: Int?
        let start: Int?
        let count: Int?
        let pcm: Data?
        let windows: Int?
        let forced: Int?
        let held: [[Int]]?
        let checks: [IsolationCheck]?
        let adjustments: [IsolationCheck]?
        let threeWayOverlap: [IsolationSpan]?
        let residualReplies: [IsolationSpan]?
        let replyLinks: [ReplyLink]?
        let pendingReply: IsolationSpan?

        /// A successful preceding match and a pending next-turn match are exclusive.
        var reviewableReply: IsolationSpan? {
            if let link = replyLinks?.first, link.usesPreviousTurn {
                return IsolationSpan(start: link.start, end: link.end)
            }
            return pendingReply
        }
    }

    private(set) var sequence = 0
    private(set) var submitted = 0
    private(set) var received = 0
    private(set) var ended = false
    private(set) var timing = IsolationTiming()
    private(set) var peakLocal = Float(0)
    private(set) var peakPeer = Float(0)
    private var recent: [IsolationCheck] = []
    private var adjustments: [IsolationCheck] = []
    private var overlaps: [IsolationSpan] = []
    private var previousAnchor: (span: IsolationSpan, side: TranslationChannel.Side)?

    private let residualReplies: Bool
    private let resolveReplies: Bool

    init(speakerContext: Bool = false, residualReplies: Bool = false, resolveReplies: Bool = false) {
        self.residualReplies = residualReplies
        self.resolveReplies = resolveReplies
        if speakerContext { timing.speakerContext = .init() }
    }

    func checks(start: Double, end: Double, changed: Bool = false) -> [IsolationCheck]? {
        let overlapping = (changed ? adjustments : recent).filter {
            Double($0.start) / Double(AudioPair.rate) < end && Double($0.end) / Double(AudioPair.rate) > start
        }
        return overlapping.isEmpty ? nil : overlapping
    }

    func threeWayOverlap(start: Double, end: Double) -> [IsolationSpan]? {
        let matching = overlaps.filter {
            Double($0.start) / Double(AudioPair.rate) < end && Double($0.end) / Double(AudioPair.rate) > start
        }
        return matching.isEmpty ? nil : matching
    }

    mutating func accept(_ message: Message, inputCount: Int, final: Bool) throws -> AudioPair? {
        let error = JimakuError("話者分離の応答が入力音声と一致しない．")
        guard !ended, (final ? inputCount == 0 : (1...1_280).contains(inputCount)),
              message.type == (final ? "end" : "audio"), message.seq == sequence,
              message.start == received, let count = message.count, count >= 0,
              count <= submitted + inputCount - received, let pcm = message.pcm,
              pcm.count == count * 4, let windows = message.windows, (0...4).contains(windows),
              let forced = message.forced, (0...windows).contains(forced), let held = message.held,
              let checks = message.checks, checks.count <= windows,
              (message.adjustments != nil) == (timing.speakerContext != nil),
              (message.threeWayOverlap != nil) == (timing.speakerContext != nil),
              (message.residualReplies != nil) == residualReplies,
              (message.residualReplies?.count ?? 0) <= min(windows, 1),
              (message.replyLinks != nil) == resolveReplies,
              (message.replyLinks?.count ?? 0) <= min(windows, 1),
              (message.adjustments?.count ?? 0) <= windows,
              submitted + inputCount - received - count <= (final ? 0 : 8 * AudioPair.rate) else {
            throw error
        }
        if let span = message.residualReplies?.first {
            guard received <= span.start, span.start < span.end, span.end <= received + count,
                  (1_920...24_000).contains(span.end - span.start) else { throw error }
        }
        let isolated = windows == 1 && forced == 0 && message.residualReplies?.isEmpty == true
            && message.threeWayOverlap?.isEmpty == true
        if let span = message.pendingReply {
            guard isolated, message.replyLinks?.isEmpty == true, span.start == received,
                  span.start < span.end, span.end <= received + count - 6_400,
                  (8_000...24_000).contains(span.end - span.start) else { throw error }
        }
        if let link = message.replyLinks?.first {
            guard isolated, !link.side.includesRecovery(message.adjustments),
                  0 <= link.start, link.start < link.end, link.end <= received + count,
                  (8_000...24_000).contains(link.end - link.start),
                  0 <= link.anchorStart, link.anchorStart < link.anchorEnd, link.anchorEnd <= received + count,
                  (24_001...8 * AudioPair.rate).contains(link.anchorEnd - link.anchorStart) else { throw error }
            if link.usesPreviousTurn {
                // The short separator sees two seconds of history, of which
                // at least half a second must belong to the preceding turn.
                guard link.start == received, link.end <= received + count - 6_400,
                      (6_400...24_000).contains(link.start - link.anchorEnd),
                      let previousAnchor, previousAnchor.side == link.side,
                      previousAnchor.span == IsolationSpan(start: link.anchorStart, end: link.anchorEnd)
                else { throw error }
            } else {
                guard count >= 2 * AudioPair.rate, link.anchorStart == received,
                      (6_400...32_000).contains(received - link.end),
                      link.anchorEnd <= received + count - 6_400 else { throw error }
            }
        }
        for (spans, changed) in [(checks, false), (message.adjustments ?? [], true)] {
            var previous = received
            for span in spans {
                guard previous <= span.start, span.start < span.end, span.end <= received + count,
                      span.end - span.start <= 8 * AudioPair.rate,
                      (0...(span.end - span.start)).contains(span.local),
                      (0...(span.end - span.start)).contains(span.peer),
                      span.localRecovered == nil || (changed && span.localRecovered == true && span.local > 0),
                      span.peerRecovered == nil || (changed && span.peerRecovered == true && span.peer > 0),
                      changed ? span.local + span.peer > 0 : span.end - span.start >= 2 * AudioPair.rate else { throw error }
                previous = span.end
            }
        }
        var previousEnd = received
        for span in message.threeWayOverlap ?? [] {
            guard windows > 0, previousEnd <= span.start, span.start < span.end, span.end <= received + count,
                  (2_560...8 * AudioPair.rate).contains(span.end - span.start) else { throw error }
            previousEnd = span.end
        }
        var last = received
        var withheld = 0
        for span in held {
            guard span.count == 2, last <= span[0], span[0] < span[1], span[1] <= received + count else {
                throw error
            }
            last = span[1]
            withheld += span[1] - span[0]
        }
        var local = [Float](), peer = [Float]()
        local.reserveCapacity(count)
        peer.reserveCapacity(count)
        pcm.withUnsafeBytes { bytes in
            for i in 0..<count {
                let a = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))) / 32768
                let b = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))) / 32768
                local.append(a)
                peer.append(b)
            }
        }
        for span in held {
            for i in (span[0] - received)..<(span[1] - received) where local[i] != 0 || peer[i] != 0 {
                throw error
            }
        }
        // On a previously silent channel every nonzero sample must be a change.
        for span in message.adjustments ?? [] {
            let range = (span.start - received)..<(span.end - received)
            if span.localRecovered == true, local[range].lazy.filter({ $0 != 0 }).count != span.local { throw error }
            if span.peerRecovered == true, peer[range].lazy.filter({ $0 != 0 }).count != span.peer { throw error }
        }
        let pair = AudioPair(start: received, local: local, peer: peer)
        if let link = message.replyLinks?.first, link.side != pair.soleProjection { throw error }
        if message.pendingReply != nil {
            guard let side = pair.soleProjection, !side.includesRecovery(message.adjustments) else { throw error }
        }
        if resolveReplies && windows > 0 {
            previousAnchor = nil
            if isolated, let check = checks.first, check.start == received,
               let side = pair.soleProjection, !side.includesRecovery(message.adjustments) {
                // A natural recheck includes exactly 400 ms of closing quiet.
                previousAnchor = (IsolationSpan(start: check.start, end: check.end - 6_400), side)
            }
        }
        submitted += inputCount
        sequence += 1
        ended = final
        timing.windows += windows
        timing.forced += forced
        timing.heldFrames += withheld
        for check in checks {
            timing.recheckedWindows += 1
            timing.disputedLocalFrames += check.local
            timing.disputedPeerFrames += check.peer
            recent.append(check)
        }
        for change in message.adjustments ?? [] {
            timing.speakerContext?.adjustedWindows += 1
            timing.speakerContext?.changedLocalSamples += change.local
            timing.speakerContext?.changedPeerSamples += change.peer
            adjustments.append(change)
        }
        for span in message.threeWayOverlap ?? [] {
            timing.speakerContext?.threeWayOverlapSamples += span.end - span.start
            overlaps.append(span)
        }
        // Pending captions can lag input. Retain only bounded timing metadata.
        if recent.count > 128 { recent.removeFirst(recent.count - 128) }
        if adjustments.count > 128 { adjustments.removeFirst(adjustments.count - 128) }
        if overlaps.count > 128 { overlaps.removeFirst(overlaps.count - 128) }
        guard count > 0 else { return nil }
        for value in local { peakLocal = max(peakLocal, abs(value)) }
        for value in peer { peakPeer = max(peakPeer, abs(value)) }
        defer { received += count }
        return pair
    }

    func report(_ input: PairTiming) throws -> PairTiming {
        guard ended, received == submitted, received == input.frames else {
            throw JimakuError("話者分離後の音声が入力の末尾まで届かなかった．")
        }
        var result = PairTiming()
        result.frames = input.frames
        result.local.peak = peakLocal
        result.peer.peak = peakPeer
        var summary = timing
        summary.mixture = input.local
        result.isolation = summary
        return result
    }
}

/// The worker receives reference paths and PCM over a private pipe.
@MainActor
final class IsolationWorker {
    private let process = Process()
    private let input: FileHandle
    private var replies: WorkerLines.Replies.Iterator
    private var stopped = false
    private var cursor = IsolationCursor()
    private var pending: [Float] = []
    private var replyBuffer = ReplyBuffer()
    var unattributed: UnattributedReplies?

    init(state: URL) throws {
        let isolated = state.appendingPathComponent("voice-python/bin/python")
        let files = FileManager.default
        let python = files.isExecutableFile(atPath: isolated.path) ? isolated : state.appendingPathComponent("python/bin/python")
        guard files.isExecutableFile(atPath: python.path),
              let script = Bundle.main.url(forResource: "isolation_worker", withExtension: "py") else {
            throw JimakuError("単一マイクでの通訳には ./jimaku setup separation を実行する．")
        }
        let commands = Pipe(), responses = Pipe()
        process.executableURL = python
        process.arguments = ["-B", script.path]
        var env = ProcessInfo.processInfo.environment
        env["JIMAKU_STATE"] = state.path
        process.environment = env
        process.standardInput = commands
        process.standardOutput = responses
        process.standardError = FileHandle.nullDevice
        input = commands.fileHandleForWriting
        try process.run()
        replies = WorkerLines.records(responses.fileHandleForReading).makeAsyncIterator()
    }

    private func request(_ command: [String: Any]) async throws -> IsolationCursor.Message {
        if stopped { throw CancellationError() }
        var data = try JSONSerialization.data(withJSONObject: command)
        data.append(10)
        try input.write(contentsOf: data)
        let watchdog = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(60))
            self?.stop()
        }
        defer { watchdog.cancel() }
        var iterator = replies
        guard let body = try await iterator.next(), !stopped else {
            throw JimakuError("話者分離ワーカーが停止した．")
        }
        replies = iterator
        return try JSONDecoder().decode(IsolationCursor.Message.self, from: body)
    }

    func prepare(_ references: IsolationReferences, residualReplies: Bool) async throws {
        var config: [String: Any] = ["type": "configure", "peer": references.peer.path,
                                     "speakerContext": references.speakerContext, "residualReplies": residualReplies,
                                     "resolveReplies": references.resolveReplies]
        if let local = references.local { config["local"] = local.path }
        else { config["localProfile"] = true }
        let hello = try await request(config)
        let version = references.local == nil ? 10 :
            (references.resolveReplies ? 9 : (residualReplies ? 6 : (references.speakerContext ? 5 : 2)))
        guard hello.type == "ready", hello.version == version,
              hello.rate == AudioPair.rate else {
            if references.local == nil {
                throw JimakuError("jimaku voice status で自分の登録と，別人の --peer-reference および setup separation を確認する．")
            }
            let hint = references.speakerContext ? " --speaker-context には setup speakers も必要です．" : ""
            throw JimakuError("話者分離の準備に失敗した．異なる2人の参照音声と jimaku doctor を確認する．" + hint)
        }
        cursor = IsolationCursor(speakerContext: references.speakerContext, residualReplies: residualReplies,
                                 resolveReplies: references.resolveReplies)
    }

    func checks(start: Double, end: Double, changed: Bool = false) -> [IsolationCheck]? {
        cursor.checks(start: start, end: end, changed: changed)
    }

    func threeWayOverlap(start: Double, end: Double) -> [IsolationSpan]? {
        cursor.threeWayOverlap(start: start, end: end)
    }

    private func exchange(_ samples: [Float], final: Bool, deliver: (AudioPair) async throws -> Void) async throws {
        let pcm = samples.map { Int16(clamping: Int((min(1, max(-1, $0)) * 32768).rounded())).littleEndian }
        let encoded = pcm.withUnsafeBytes { Data($0).base64EncodedString() }
        let reply = try await request(["type": final ? "finish" : "pcm", "seq": cursor.sequence, "pcm": encoded])
        var output = try cursor.accept(reply, inputCount: samples.count, final: final)
        if let unattributed, let routed = try replyBuffer.push(
            samples, output: output, windows: reply.windows ?? 0, forced: reply.forced ?? 0,
            residual: reply.residualReplies?.first
        ), let projection = output {
            func emit(_ event: some Encodable) throws {
                var data = try JSONEncoder().encode(event)
                data.append(10)
                try FileHandle.standardOutput.write(contentsOf: data)
            }
            let link = reply.replyLinks?.first
            if let update = unattributed.advance(through: cursor.received, speech: reply.windows == 1, link: link) {
                try emit(update)
            }
            output = routed.pair
            for audio in routed.replies {
                let rate = Double(AudioPair.rate)
                let overlaps = cursor.threeWayOverlap(start: Double(audio.start) / rate, end: Double(audio.span.upperBound) / rate)
                let review = routed.replies.count == 1
                    && reply.reviewableReply == IsolationSpan(start: audio.start, end: audio.span.upperBound)
                if let update = try await unattributed.transcribe(audio, overlaps: overlaps,
                                                                  projection: review ? projection : nil) {
                    try emit(update)
                    if let link, link.usesPreviousTurn, let label = unattributed.resolve(link) {
                        try emit(label)
                    }
                }
            }
        }
        if let pair = output {
            var diagnostics: [String: [IsolationCheck]] = [:]
            if let checks = reply.checks, !checks.isEmpty { diagnostics["isolationChecks"] = checks }
            if let changes = reply.adjustments, !changes.isEmpty { diagnostics["isolationAdjustments"] = changes }
            if !diagnostics.isEmpty {
                var data = try JSONEncoder().encode(diagnostics)
                data.append(10)
                try FileHandle.standardError.write(contentsOf: data)
            }
            if let overlaps = reply.threeWayOverlap, !overlaps.isEmpty {
                var data = try JSONEncoder().encode(["threeWayOverlap": overlaps])
                data.append(10)
                try FileHandle.standardError.write(contentsOf: data)
            }
            for base in stride(from: 0, to: pair.local.count, by: 1_280) {
                let range = base..<min(base + 1_280, pair.local.count)
                try await deliver(AudioPair(start: pair.start + base,
                                            local: Array(pair.local[range]), peer: Array(pair.peer[range])))
            }
        }
        if let spans = reply.held, !spans.isEmpty {
            var data = try JSONSerialization.data(withJSONObject: ["unassignedSamples": spans])
            data.append(10)
            try FileHandle.standardError.write(contentsOf: data)
        }
    }

    func append(_ samples: [Float], deliver: (AudioPair) async throws -> Void) async throws {
        pending.append(contentsOf: samples)
        while pending.count >= 1_280 {
            let frame = Array(pending.prefix(1_280))
            pending.removeFirst(1_280)
            try await exchange(frame, final: false, deliver: deliver)
        }
    }

    func finish(_ input: PairTiming, deliver: (AudioPair) async throws -> Void) async throws -> PairTiming {
        if !pending.isEmpty {
            try await exchange(pending, final: false, deliver: deliver)
            pending.removeAll()
        }
        try await exchange([], final: true, deliver: deliver)
        var timing = try cursor.report(input)
        timing.isolation?.unattributedReplies = unattributed?.statistics
        return timing
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        try? input.close()
        if process.isRunning { process.terminate() }
    }
}
