import Foundation
import JimakuCore

struct SynthesisTiming: Codable {
    let block: Int
    let language: String
    let queueMs: Double
    let firstChunkMs: Double
    let synthesisMs: Double
    let audioSeconds: Double
}

@MainActor
protocol SpeechProducing: AnyObject {
    var pid: pid_t { get }
    var rate: Int { get }
    func ready() async throws
    func synthesize(_ request: SpeechRequest, receive: (Data) throws -> Void) async throws -> Bool
    func cancel() throws
    func stop()
}

extension SpeechSynthesizer: SpeechProducing {}

@MainActor
final class SpeechQueue {
    enum Action: String, Encodable {
        case deferred, started, interrupted, withheld, superseded
    }

    private struct Entry {
        let request: SpeechRequest
        let received: ContinuousClock.Instant
    }
    private var workers: [CaptionLanguage: any SpeechProducing]
    private var gate = SpeechGate()
    private var playback: SpeechPlayback?
    private var directory: URL?
    private var pending: [Entry] = []
    private var active: Entry?
    private var drain: Task<Void, Never>?
    private(set) var failure: Error?
    private var interrupted = false
    private var audioStarted = false
    private var waiting: Bool
    private let turn: ((Int, Action) -> Void)?
    private var stopped = false
    private let interrupt: Bool
    private let report: (SynthesisTiming) -> Void
    private let cancelled: (Int) -> Void
    private let fail: () -> Void
    var processIDs: [pid_t] { workers.values.map(\.pid) }

    init(interrupt: Bool, workers: [CaptionLanguage: any SpeechProducing] = [:],
         turn: ((Int, Action) -> Void)? = nil, report: @escaping (SynthesisTiming) -> Void,
         cancelled: @escaping (Int) -> Void, fail: @escaping () -> Void) {
        self.workers = workers
        self.turn = turn
        waiting = turn != nil
        self.interrupt = interrupt
        self.report = report
        self.cancelled = cancelled
        self.fail = fail
    }

    func prepare(state: URL, languages: Set<CaptionLanguage>, device: String?, wav: URL?,
                 benchmark: Bool, reference: ReferenceVoice?, errorOutput: FileHandle) async throws {
        guard !languages.isEmpty else { throw JimakuError("読み上げる翻訳先がない．") }
        for language in languages where workers[language] == nil {
            workers[language] = try SpeechSynthesizer(state: state, language: language, reference: reference,
                                                      errorOutput: errorOutput)
        }
        for worker in workers.values { try await worker.ready() }
        if let wav {
            directory = try SessionDestination.directory(wav).create(startedAt: Date())
        } else if !benchmark {
            playback = try SpeechPlayback(uid: device)
        }
    }

    func receive(_ caption: Caption, target: CaptionLanguage?) throws {
        if let failure { throw failure }
        guard !stopped else { return }
        if interrupt, !caption.source.isEmpty {
            pending.removeAll { entry in
                guard entry.request.block < caption.block else { return false }
                cancelled(entry.request.block)
                turn?(entry.request.block, .superseded)
                return true
            }
            if let active, active.request.block < caption.block, !interrupted {
                try cancel(active, retry: false)
            }
        }
        guard let item = gate.observe(caption, target: target, interrupt: interrupt) else { return }
        if pending.count >= 8 {
            guard let turn else {
                throw JimakuError("音声の再生待ちが上限に達した．--speech-interrupt で新しい発話を優先できる．")
            }
            turn(pending.removeFirst().request.block, .superseded)
        }
        pending.append(Entry(request: item, received: .now))
        if waiting { turn?(item.block, .deferred) }
        resume()
    }

    func waitForListener(_ hold: Bool) throws {
        guard turn != nil, !stopped, waiting != hold else { return }
        waiting = hold
        if hold, let active, !interrupted {
            // Only retry when no audio has reached the listener. Replaying
            // the beginning of a partially heard sentence would duplicate it.
            try cancel(active, retry: !audioStarted)
        } else {
            resume()
        }
    }

    private func cancel(_ entry: Entry, retry: Bool) throws {
        interrupted = true
        playback?.cancel()
        if retry && pending.count < 8 {
            pending.insert(entry, at: 0)
            turn?(entry.request.block, .deferred)
        } else {
            cancelled(entry.request.block)
            turn?(entry.request.block, .interrupted)
        }
        try workers[entry.request.language]?.cancel()
    }

    private func resume() {
        guard !waiting, !stopped, failure == nil, drain == nil, !pending.isEmpty else { return }
        drain = Task { @MainActor [weak self] in await self?.consume() }
    }

    private func consume() async {
        defer { drain = nil }
        do {
            while !pending.isEmpty && !stopped && !waiting {
                let entry = pending.removeFirst()
                active = entry
                interrupted = false
                audioStarted = false
                try await perform(entry)
                active = nil
            }
        } catch {
            guard !stopped else { return }
            failure = error
            playback?.cancel()
            fail()
        }
    }

    private func perform(_ entry: Entry) async throws {
        let item = entry.request
        guard let worker = workers[item.language] else { throw JimakuError("読み上げ用のモデルがない．") }
        let start = ContinuousClock.now
        var first: ContinuousClock.Instant?
        var samples = 0
        var recording = Data()
        var filePlaybackEnd: ContinuousClock.Instant?
        let complete = try await worker.synthesize(item) { pcm in
            guard !self.interrupted, !self.stopped else { return }
            if first == nil {
                first = .now
                self.audioStarted = true
                self.turn?(item.block, .started)
            }
            samples += pcm.count / 2
            if self.directory != nil {
                recording.append(pcm)
                if self.turn != nil {
                    // File rehearsals have no hardware completion callback.
                    // Account for the audible duration and any synthesis gaps.
                    let now = ContinuousClock.now
                    let seconds = Double(pcm.count / 2) / Double(worker.rate)
                    filePlaybackEnd = max(now, filePlaybackEnd ?? now).advanced(by: .seconds(seconds))
                }
            }
            try self.playback?.play(pcm, rate: worker.rate)
        }
        guard !stopped, !interrupted else { return }
        guard complete, let first else { throw JimakuError("音声合成が予期せず中断された．") }
        let duration = Double(samples) / Double(worker.rate)
        let timing = SynthesisTiming(
            block: item.block, language: item.language.rawValue, queueMs: Self.ms(entry.received, start),
            firstChunkMs: Self.ms(entry.received, first), synthesisMs: Self.ms(start, .now), audioSeconds: duration
        )
        if let directory {
            if let filePlaybackEnd {
                while ContinuousClock.now < filePlaybackEnd {
                    guard !interrupted, !stopped else { return }
                    try await Task.sleep(for: .milliseconds(15))
                }
                guard !interrupted, !stopped else { return }
            }
            let name = String(format: "%06d-", item.block) + item.language.rawValue + ".wav"
            let url = directory.appendingPathComponent(name)
            try SpeechWAV.encode(recording, rate: worker.rate).write(to: url, options: .withoutOverwriting)
        }
        report(timing)
        try await playback?.finish(seconds: duration)
    }

    private static func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
        let parts = from.duration(to: to).components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    func finish() async throws {
        await drain?.value
        if let failure { throw failure }
        for entry in pending { turn?(entry.request.block, .withheld) }
        pending.removeAll()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pending.removeAll()
        playback?.stop()
        for worker in workers.values { worker.stop() }
    }
}
