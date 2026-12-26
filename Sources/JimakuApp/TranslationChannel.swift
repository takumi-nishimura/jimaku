import Foundation
import JimakuCore

/// One writer per direction keeps recognition history, translation context,
/// revision numbers and interruption decisions independent across speakers.
@MainActor
final class TranslationChannel {
    enum Side: String, Encodable {
        case local, peer

        var listener: Side { self == .local ? .peer : .local }

        func waitsForListener(_ state: TurnCursor.Wait) -> Bool {
            listener == .local ? state.local : state.peer
        }

        func includesRecovery(_ changes: [IsolationCheck]?) -> Bool {
            changes?.contains { (self == .local ? $0.localRecovered : $0.peerRecovered) == true } ?? false
        }
    }

    private struct Update: Encodable {
        let side: Side
        let estimated: Bool?
        let isolationChecks: [IsolationCheck]?
        let isolationAdjustments: [IsolationCheck]?
        let recoveredFromSilence: Bool?
        let threeWayOverlap: [IsolationOverlap]?
        let from: CaptionLanguage
        let to: CaptionLanguage
        let caption: Caption
    }

    private struct Synthesis: Encodable {
        let side: Side
        let synthesis: SynthesisTiming
    }

    private struct SpeechDecision: Encodable {
        let side: Side
        let listener: Side
        let block: Int
        let turnSpeech: SpeechQueue.Action
        let decisionSample: Int
    }

    private let side: Side
    private let estimated: Bool
    private let isolation: IsolationWorker?
    private let turnTaking: Bool
    private let captionSettings: CaptionTranslationSettings
    private var decisionSample = 0
    private let options: LiveOptions
    private let from: CaptionLanguage
    private let to: CaptionLanguage
    private let output: String?
    private let wav: URL?
    private var asr: ASRWorkerRecognizer?
    private var translator: MLXTranslator?
    private var queue: SpeechQueue?
    private var receive: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private(set) var session: CaptionSession?

    init(side: Side, config: DuplexTranslation, isolation: IsolationWorker?) throws {
        self.side = side
        estimated = config.estimated
        self.isolation = isolation
        turnTaking = config.turnTaking
        captionSettings = config.captionSettings
        options = side == .local ? config.local : config.peer
        output = side == .local ? config.peerOutput : config.localOutput
        wav = config.directory?.appendingPathComponent(side == .local ? "to-peer" : "to-local", isDirectory: true)
        guard let from = CaptionLanguage(rawValue: options.source), let to = options.targetLanguage(for: from) else {
            throw JimakuError("通訳の入出力言語を指定する．")
        }
        self.from = from
        self.to = to
    }

    func prepare(state: URL, fail: @escaping (Error) -> Void) async throws {
        let models = state.appendingPathComponent("models")
        let worker = try MLXTranslator(state: state, models: models)
        translator = worker
        let recognizer = try ASRWorkerRecognizer(
            engine: options.engine, state: state, models: models, language: options.source,
            enableVad: options.enableVad, draftModel: nil,
            cohereTranscriptMode: .verbatim, speech: options.speech
        )
        asr = recognizer
        try await recognizer.waitUntilReady()
        try await worker.waitUntilReady()
        guard cleanup == nil else { throw CancellationError() }
        if options.speak {
            guard wav != nil || output != nil else { throw JimakuError("通訳音声の出力先がない．") }
            let observe: (Int, SpeechQueue.Action) -> Void = { [weak self] block, action in
                guard let self else { return }
                try? Self.emit(SpeechDecision(side: self.side, listener: self.side.listener, block: block,
                                              turnSpeech: action, decisionSample: self.decisionSample), to: .standardError)
            }
            let speech = SpeechQueue(interrupt: options.interruptSpeech, turn: turnTaking ? observe : nil, report: { [side] timing in
                try? Self.emit(Synthesis(side: side, synthesis: timing), to: .standardError)
            }, cancelled: { _ in }, fail: { [weak self] in
                fail(self?.queue?.failure ?? JimakuError("通訳音声の再生に失敗した．"))
            })
            queue = speech
            try await speech.prepare(state: state, languages: [to], device: output, wav: wav,
                                     benchmark: false, reference: options.reference, errorOutput: .standardError)
        }
        guard cleanup == nil else { throw CancellationError() }
        let incremental = options.speech?.streaming == true
        let aligned = options.engine == .cohere || (options.engine == .speechcpp && !incremental)
        let session = CaptionSession(
            recognizer: recognizer, translator: MLXCaptionTranslator(worker: worker, sourceLanguage: from, targetLanguage: to),
            emitTranslationPartials: false, enableDrafts: options.enableDrafts,
            previewForcedContinuations: aligned, completeForcedBoundaries: aligned,
            incrementalRecognition: incremental, bridgeQuietSpeech: true,
            translationSettings: captionSettings
        )
        self.session = session
        receive = Task { @MainActor [weak self] in
            for await event in session.events {
                guard let self, !Task.isCancelled else { return }
                do {
                    switch event {
                    case .caption(let caption):
                        let checks = self.isolation?.checks(start: caption.start, end: caption.end)
                        let changes = self.isolation?.checks(start: caption.start, end: caption.end, changed: true)
                        let overlaps = self.isolation?.threeWayOverlap(start: caption.start, end: caption.end)
                        try Self.emit(Update(side: self.side, estimated: self.estimated ? true : nil,
                                             isolationChecks: checks, isolationAdjustments: changes,
                                             recoveredFromSilence: self.side.includesRecovery(changes) ? true : nil,
                                             threeWayOverlap: overlaps,
                                             from: self.from, to: self.to, caption: caption), to: .standardOutput)
                        try self.queue?.receive(caption, target: self.to)
                    case .failure(let failure):
                        throw JimakuError("\(self.side.rawValue) の通訳に失敗した．\(failure.message)")
                    case .asrCoverage, .inputUnprocessed:
                        break
                    }
                } catch {
                    fail(error)
                    return
                }
            }
        }
    }

    private static func emit(_ value: some Encodable, to output: FileHandle) throws {
        var json = try JSONEncoder().encode(value)
        json.append(10)
        try output.write(contentsOf: json)
    }

    func apply(_ change: TurnWorker.Change) throws {
        decisionSample = change.sample
        try queue?.waitForListener(side.waitsForListener(change.waitFor))
    }

    func finish() async throws {
        await session?.finish()
        await receive?.value
        try await queue?.finish()
    }

    func stop() {
        guard cleanup == nil else { return }
        receive?.cancel()
        queue?.stop()
        cleanup = Task { [asr, translator, receive] in
            await asr?.stop()
            await translator?.stop()
            await receive?.value
        }
    }

    func close() async {
        stop()
        await cleanup?.value
    }
}
