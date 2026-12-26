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
final class SpeechQueue {
    private struct Entry {
        let request: SpeechRequest
        let received: ContinuousClock.Instant
    }
    private var workers: [CaptionLanguage: SpeechSynthesizer] = [:]
    private var gate = SpeechGate()
    private var playback: SpeechPlayback?
    private var directory: URL?
    private var pending: [Entry] = []
    private var active: SpeechRequest?
    private var drain: Task<Void, Never>?
    private(set) var failure: Error?
    private var interrupted = false
    private var stopped = false
    private let interrupt: Bool
    private let report: (SynthesisTiming) -> Void
    private let cancelled: (Int) -> Void
    private let fail: () -> Void
    var processIDs: [pid_t] { workers.values.map(\.pid) }

    init(interrupt: Bool, report: @escaping (SynthesisTiming) -> Void,
         cancelled: @escaping (Int) -> Void, fail: @escaping () -> Void) {
        self.interrupt = interrupt
        self.report = report
        self.cancelled = cancelled
        self.fail = fail
    }

    func prepare(state: URL, languages: Set<CaptionLanguage>, device: String?, wav: URL?,
                 benchmark: Bool, reference: ReferenceVoice?, errorOutput: FileHandle) async throws {
        guard !languages.isEmpty else { throw JimakuError("読み上げる翻訳先がない．") }
        for language in languages {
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
                return true
            }
            if let active, active.block < caption.block, !interrupted {
                interrupted = true
                playback?.cancel()
                cancelled(active.block)
                try workers[active.language]?.cancel()
            }
        }
        guard let item = gate.observe(caption, target: target, interrupt: interrupt) else { return }
        guard pending.count < 8 else {
            throw JimakuError("音声の再生待ちが上限に達した．--speech-interrupt で新しい発話を優先できる．")
        }
        pending.append(Entry(request: item, received: .now))
        if drain == nil {
            drain = Task { @MainActor [weak self] in await self?.consume() }
        }
    }

    private func consume() async {
        defer { drain = nil }
        do {
            while !pending.isEmpty && !stopped {
                let entry = pending.removeFirst()
                active = entry.request
                interrupted = false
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
        let complete = try await worker.synthesize(item) { pcm in
            guard !self.interrupted, !self.stopped else { return }
            if first == nil { first = .now }
            samples += pcm.count / 2
            if self.directory != nil { recording.append(pcm) }
            try self.playback?.play(pcm, rate: worker.rate)
        }
        guard !stopped, !interrupted else { return }
        guard complete, let first else { throw JimakuError("音声合成が予期せず中断された．") }
        let duration = Double(samples) / Double(worker.rate)
        report(SynthesisTiming(
            block: item.block, language: item.language.rawValue, queueMs: Self.ms(entry.received, start),
            firstChunkMs: Self.ms(entry.received, first), synthesisMs: Self.ms(start, .now), audioSeconds: duration
        ))
        if let directory {
            let name = String(format: "%06d-", item.block) + item.language.rawValue + ".wav"
            let url = directory.appendingPathComponent(name)
            try SpeechWAV.encode(recording, rate: worker.rate).write(to: url, options: .withoutOverwriting)
        }
        try await playback?.finish(seconds: duration)
    }

    private static func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
        let parts = from.duration(to: to).components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    func finish() async throws {
        await drain?.value
        if let failure { throw failure }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pending.removeAll()
        playback?.stop()
        for worker in workers.values { worker.stop() }
    }
}
