import Foundation
import CoreAudio
import JimakuCore

struct DuplexOptions {
    static let help = """
    jimaku duplex (--mic | --local-input UID) (--system | --peer-pid PID | --peer-input UID)
                  [--local-channel N] [--peer-channel N] (--pcm | --json) [--seconds N]
    jimaku duplex --local-file AUDIO --peer-file AUDIO (--pcm | --json) [--seconds N]
    jimaku duplex (--shared-mic | --shared-input UID | --shared-file AUDIO)
                  (--local-reference WAV | --local-profile) --peer-reference WAV [--speaker-context] (--pcm | --json) [--seconds N]

    --mic pins the current default input. Channels start at 1 (default 1).
    --shared-mic pins one microphone for experimental, estimated speaker labels.
    Use --shared-channel N with one microphone. Supply authorized 16 kHz mono PCM16
    references of two different voices. Unassigned intervals are muted and reported
    on stderr. Shared input does not support drafts, synthesis or bleed suppression.
    --local-profile uses your registered embedding instead of a local WAV (no --speaker-context).
    --speaker-context cross-checks brief replies and disputed speech with the
    optional diarization model (setup-speakers). Shared input only.
    --unattributed-replies auto|ja|en keeps brief replies as source-only captions
    with side "unknown", including brief unassigned voices. Shared --json only.
    --resolve-replies can label an isolated reply using the preceding or next
    long turn. A speakerUpdate can follow only when the source caption has
    speakerUpdatePossible: true. Otherwise the speaker stays unknown.
    Requires --speaker-context and --unattributed-replies. No text is repeated.
    --system captures system playback. --peer-pid captures only one playing process.
    Use headphones to avoid acoustic echo.
    --pcm writes raw stereo PCM16LE at 16 kHz to stdout, local then peer.
    --suppress-bleed masks delayed copies in two microphone inputs or paired files.
    --local-gain-db DB and --peer-gain-db DB adjust input levels before filtering (-24 to 24).
    --json translates both directions and emits JSON lines with a source side.
      [--local-language ja|en] [--engine whispercpp|cohere|speechcpp] [--drafts] [--no-vad]
      [--speech-model MODEL | --local-model MODEL --peer-model MODEL]
      [--speech-stream] [--speech-device auto|cpu|gpu] [--turn-taking]
      [--speak --local-output UID --peer-output UID [--speech-interrupt]]
      [--speak --speech-wav NEW_DIRECTORY] (files only)
      [--tts-profile | --voice-reference WAV --voice-transcript TEXT_FILE] (local ja to peer en only)
    The default local language is ja. Each output is named for its listener.
    --turn-taking predicts listener activity from two independent inputs, reports
    changes on stderr and, with --speak, defers or cancels speech for busy listeners.
    Timing and per-channel diagnostics go to stderr. Use Ctrl+C to finish.
    """

    enum Source: Equatable {
        case file(URL)
        case device(uid: String?, channel: Int)
        case system
        case process(pid_t)
        case separated
    }

    let local: Source
    let peer: Source
    let limit: Int?
    let suppressBleed: Bool
    let gain: PairGain
    let references: IsolationReferences?
    let translation: DuplexTranslation?
    var live: Bool {
        if case .file = local { return false }
        return true
    }

    init(_ arguments: [String]) throws {
        let flags: Set<String> = ["--mic", "--system", "--pcm", "--suppress-bleed", "--shared-mic",
                                  "--speaker-context", "--resolve-replies", "--local-profile"]
        let values: Set<String> = ["--local-input", "--peer-input", "--local-file", "--peer-file",
                                   "--local-channel", "--peer-channel", "--seconds", "--peer-pid",
                                   "--shared-input", "--shared-file", "--shared-channel",
                                   "--local-reference", "--peer-reference",
                                   "--local-gain-db", "--peer-gain-db"]
        var options: [String: String] = [:]
        var iterator = arguments.makeIterator()
        while let key = iterator.next() {
            guard options[key] == nil else { throw JimakuError("\(key) が重複している．") }
            if flags.contains(key) || DuplexTranslation.flags.contains(key) {
                options[key] = ""
            } else if values.contains(key) || DuplexTranslation.values.contains(key),
                      let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") {
                options[key] = value
            } else {
                throw JimakuError("duplex の引数を確認する．jimaku duplex --help")
            }
        }
        func number(_ key: String, maximum: Int) throws -> Int? {
            guard let raw = options[key] else { return nil }
            guard let value = Int(raw), (1...maximum).contains(value) else {
                throw JimakuError("\(key) には1から\(maximum)までの整数を指定する．")
            }
            return value
        }
        let translating = options["--json"] != nil
        func decibels(_ name: String) throws -> Float {
            guard let raw = options[name] else { return 0 }
            guard let value = Float(raw), value.isFinite, (-24...24).contains(value) else {
                throw JimakuError("\(name) には−24〜24の範囲のdB値を指定する．")
            }
            return value
        }
        gain = try PairGain(localDB: decibels("--local-gain-db"), peerDB: decibels("--peer-gain-db"))
        guard (options["--pcm"] != nil) != translating else {
            throw JimakuError("--pcm または --json を指定する．")
        }
        let extra = options.filter { DuplexTranslation.flags.contains($0.key) || DuplexTranslation.values.contains($0.key) }
        guard translating || extra.isEmpty else { throw JimakuError("通訳の設定は --json 専用です．") }
        limit = try number("--seconds", maximum: 86_400).map { $0 * AudioPair.rate }
        let localChannel = try number("--local-channel", maximum: 65_535)
        let peerChannel = try number("--peer-channel", maximum: 65_535)
        let mic = options["--mic"] != nil, system = options["--system"] != nil
        let pid = try number("--peer-pid", maximum: Int(pid_t.max)).map { pid_t($0) }
        suppressBleed = options["--suppress-bleed"] != nil
        if suppressBleed && (system || pid != nil) {
            throw JimakuError("--suppress-bleed は2本のマイクまたはファイル専用です．")
        }
        let a = options["--local-input"], b = options["--peer-input"]
        let context = options["--speaker-context"] != nil
        let resolve = options["--resolve-replies"] != nil
        if resolve && (!context || options["--unattributed-replies"] == nil) {
            throw JimakuError("--resolve-replies には --speaker-context と --unattributed-replies が必要です．")
        }
        let shared = ["--shared-mic", "--shared-input", "--shared-file"].filter { options[$0] != nil }
        let profile = options["--local-profile"] != nil
        if profile && context { throw JimakuError("--speaker-context には2人分の参照音声ファイルが必要です．") }
        if profile || !shared.isEmpty || options["--local-reference"] != nil || options["--peer-reference"] != nil ||
            options["--shared-channel"] != nil || context {
            let incompatible = ["--local-file", "--peer-file", "--mic", "--system", "--peer-pid",
                                "--local-input", "--peer-input", "--local-channel", "--peer-channel",
                                "--local-gain-db", "--peer-gain-db", "--suppress-bleed",
                                "--speak", "--drafts", "--tts-profile", "--voice-reference", "--voice-transcript"]
            guard shared.count == 1, incompatible.allSatisfy({ options[$0] == nil }),
                  profile != (options["--local-reference"] != nil), let second = options["--peer-reference"] else {
                throw JimakuError("単一入力には --local-profile または --local-reference と，--peer-reference が必要です．読み上げ，暫定字幕，複数入力は併用できない．")
            }
            let x = options["--local-reference"].map { URL(fileURLWithPath: $0) }
            let y = URL(fileURLWithPath: second)
            let source = options["--shared-file"].map { URL(fileURLWithPath: $0) }
            let urls = [x, y, source].compactMap { $0 }
            var ids: [NSObjectProtocol] = []
            for url in urls {
                let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey])
                guard metadata.isRegularFile == true, let id = metadata.fileResourceIdentifier,
                      !ids.contains(where: { $0.isEqual(id) }) else {
                    throw JimakuError("混合音声と2人の参照音声は別々の通常ファイルを指定する．")
                }
                ids.append(id)
            }
            references = IsolationReferences(local: x, peer: y, speakerContext: context, resolveReplies: resolve)
            let channel = try number("--shared-channel", maximum: 65_535)
            if let source {
                guard channel == nil else { throw JimakuError("--shared-channel はマイク専用です．") }
                local = .file(source)
            } else {
                local = .device(uid: options["--shared-input"], channel: channel ?? 1)
            }
            peer = .separated
        } else if options["--local-file"] != nil || options["--peer-file"] != nil {
            references = nil
            guard let first = options["--local-file"], let second = options["--peer-file"],
                  !mic, !system, pid == nil, a == nil, b == nil, localChannel == nil, peerChannel == nil else {
                throw JimakuError("ファイル入力には --local-file と --peer-file だけを組み合わせる．")
            }
            let left = URL(fileURLWithPath: first), right = URL(fileURLWithPath: second)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileResourceIdentifierKey]
            let x = try left.resourceValues(forKeys: keys), y = try right.resourceValues(forKeys: keys)
            guard x.isRegularFile == true, y.isRegularFile == true,
                  let id = x.fileResourceIdentifier, let other = y.fileResourceIdentifier,
                  !id.isEqual(other) else { throw JimakuError("別々の音声ファイルを指定する．") }
            local = .file(left)
            peer = .file(right)
        } else {
            references = nil
            guard mic != (a != nil), [system, pid != nil, b != nil].filter({ $0 }).count == 1,
                  b != nil || peerChannel == nil else {
                throw JimakuError("自分の入力と相手の入力を1つずつ指定する．jimaku duplex --help")
            }
            local = .device(uid: a, channel: localChannel ?? 1)
            if let pid { peer = .process(pid) }
            else { peer = system ? .system : .device(uid: b, channel: peerChannel ?? 1) }
            guard local != peer else { throw JimakuError("入力デバイスまたはチャンネルを分ける．") }
        }
        translation = translating ? try DuplexTranslation(extra, files: options["--local-file"] != nil || options["--shared-file"] != nil,
                                                           inputUIDs: [a, b].compactMap { $0 }, estimated: references != nil) : nil
    }

    struct Inputs {
        let local: SpeechDevice?
        let peer: SpeechDevice?
        let process: AudioObjectID?
    }

    @MainActor
    func resolveInputs() throws -> Inputs {
        var process: AudioObjectID?
        if case .process(let pid) = peer {
            guard pid != getpid(), let id = SpeechDevice.processID(for: pid) else {
                throw JimakuError("指定したプロセスの再生音声が見つからない．音声の再生を開始してPIDを確認する．")
            }
            process = id
        }
        let inputs = live ? try SpeechDevice.inputs() : []
        func resolve(_ source: Source) throws -> SpeechDevice? {
            guard case let .device(uid, channel) = source else { return nil }
            guard let device = inputs.first(where: { item in uid.map { $0 == item.uid } ?? item.isDefault }),
                  let count = device.channels, channel <= count else {
                throw JimakuError("入力デバイスまたはチャンネルが見つからない．--list-input-devices で確認する．")
            }
            return device
        }
        let x = try resolve(local), y = try resolve(peer)
        try translation?.validateRoutes(inputs: [x, y].compactMap { $0 })
        if let x, let y, x.id == y.id, case .device(_, let a) = local,
           case .device(_, let b) = peer, a == b {
            throw JimakuError("同一の入力チャンネルは両側に使用できない．")
        }
        return Inputs(local: x, peer: y, process: process)
    }

    @MainActor
    func open(_ devices: Inputs, isolation: IsolationWorker?) throws -> PairedInput {
        if case .process(let pid) = peer {
            guard let id = devices.process, SpeechDevice.processID(for: pid) == id else {
                throw JimakuError("準備中に指定した再生プロセスが変わった．")
            }
        }
        func make(_ source: Source, _ device: SpeechDevice?) throws -> any AudioInput {
            switch source {
            case .file(let url): return try FileAudio(url: url, realtime: false, alignEnd: true)
            case .device(_, let channel):
                guard let device, try SpeechDevice.inputs().contains(where: { $0.id == device.id && $0.uid == device.uid })
                else { throw JimakuError("音声入力が見つからない．") }
                return try DeviceInput(device: device, channel: channel)
            case .system: return try SystemAudio(excludePlayback: translation?.local.speak == true, duplex: true)
            case .separated: throw JimakuError("話者分離の準備が完了していない．")
            case .process:
                guard let id = devices.process else { throw JimakuError("再生プロセスが見つからない．") }
                return try SystemAudio(onlyProcess: id, duplex: true)
            }
        }
        let first = try make(local, devices.local)
        if let isolation { return PairedInput(mixture: first, isolation: isolation, live: live) }
        do {
            return try PairedInput(local: first, peer: make(peer, devices.peer), live: live)
        } catch {
            first.stop()
            throw error
        }
    }
}

@MainActor
final class DuplexRun {
    private let options: DuplexOptions
    private var input: PairedInput?
    private var isolation: IsolationWorker?
    private var replyRecognizer: ASRWorkerRecognizer?
    private var turns: TurnWorker?
    private var interrupted = false
    private var channels: [TranslationChannel] = []
    private var failure: Error?

    init(_ options: DuplexOptions) { self.options = options }

    func run() async -> Int32 {
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.interrupted { exit(130) }
                self.interrupted = true
                self.stop()
            }
            source.resume()
            return source
        }
        defer {
            input?.stop()
            signals.forEach { $0.cancel() }
        }
        do {
            let timing = try await stream()
            if let failure { throw failure }
            var data = try JSONEncoder().encode(timing)
            data.append(10)
            try FileHandle.standardError.write(contentsOf: data)
        } catch {
            if failure == nil { failure = error }
        }
        stop()
        for channel in channels { await channel.close() }
        await replyRecognizer?.stop()
        if interrupted { return 130 }
        if let failure {
            printError(failure.localizedDescription)
            return 1
        }
        return 0
    }

    private func stop() {
        input?.stop()
        isolation?.stop()
        if let replyRecognizer { Task { await replyRecognizer.stop() } }
        turns?.stop()
        for channel in channels { channel.stop() }
    }

    private func stream() async throws -> PairTiming {
        guard options.translation != nil || isatty(STDOUT_FILENO) == 0 else {
            throw JimakuError("--pcm の標準出力はパイプまたはファイルに接続する．")
        }
        let devices = try options.resolveInputs()
        let state = RuntimePaths.resolveStateDirectory()
        if let references = options.references {
            let worker = try IsolationWorker(state: state)
            isolation = worker
            try await worker.prepare(references, residualReplies: references.speakerContext && options.translation?.replies != nil)
            if interrupted { throw CancellationError() }
        }
        guard let config = options.translation else {
            let source = try options.open(devices, isolation: isolation)
            input = source
            if isolation != nil {
                try FileHandle.standardError.write(contentsOf: Data("{\"duplex\":\"ready\"}\n".utf8))
            }
            return try await source.read(limit: options.limit, suppressBleed: options.suppressBleed, gain: options.gain) { pair in
                try FileHandle.standardOutput.write(contentsOf: pair.pcm)
            }
        }
        if let directory = config.directory {
            _ = try SessionDestination.directory(directory).create(startedAt: Date())
        }
        let local = try TranslationChannel(side: .local, config: config, isolation: isolation)
        let peer = try TranslationChannel(side: .peer, config: config, isolation: isolation)
        channels = [local, peer]
        let fail: (Error) -> Void = { [weak self] error in
            guard let self, self.failure == nil else { return }
            self.failure = error
            self.stop()
        }
        if config.turnTaking {
            let worker = try TurnWorker(state: state, update: { change in
                try local.apply(change)
                try peer.apply(change)
                var data = try JSONEncoder().encode(["turn": change])
                data.append(10)
                try FileHandle.standardError.write(contentsOf: data)
            }, fail: fail)
            turns = worker
            try await worker.prepare()
            if interrupted { throw CancellationError() }
        }
        for channel in channels {
            try await channel.prepare(state: state, fail: fail)
            if interrupted { throw CancellationError() }
        }
        if let options = config.replies {
            guard let isolation else { throw JimakuError("未確定の発話の字幕には単一入力が必要です．") }
            let asr = try ASRWorkerRecognizer(
                engine: options.engine, state: state, models: state.appendingPathComponent("models"),
                language: options.source, enableVad: false, draftModel: nil,
                cohereTranscriptMode: .verbatim, speech: options.speech
            )
            replyRecognizer = asr
            try await asr.waitUntilReady()
            if interrupted { throw CancellationError() }
            isolation.unattributed = UnattributedReplies(recognizer: asr, language: options.source,
                                                        resolveReplies: self.options.references?.resolveReplies == true)
        }
        guard let left = local.session, let right = peer.session else {
            throw JimakuError("双方向通訳の準備が完了しなかった．")
        }
        let source = try options.open(devices, isolation: isolation)
        input = source
        try FileHandle.standardError.write(contentsOf: Data("{\"duplex\":\"ready\"}\n".utf8))
        let start = ContinuousClock.now
        let realtime = options.live || config.local.enableDrafts || (config.turnTaking && config.local.speak)
        var timing = try await source.read(limit: options.limit, suppressBleed: options.suppressBleed, gain: options.gain) { pair in
            if let failure { throw failure }
            if interrupted { throw CancellationError() }
            if !options.live && realtime {
                let seconds = Double(pair.start + pair.local.count) / Double(AudioPair.rate)
                try await ContinuousClock().sleep(until: start.advanced(by: .seconds(seconds)))
            }
            try await turns?.append(pair, origin: source.liveOrigin, gaps: source.gaps)
            if realtime {
                await left.append(pair.local)
                await right.append(pair.peer)
            } else {
                async let a: Void = left.appendOffline(pair.local)
                async let b: Void = right.appendOffline(pair.peer)
                _ = await (a, b)
            }
        }
        if let failure { throw failure }
        timing.turns = try await turns?.finish(samples: timing.frames, live: options.live)
        async let a: Void = local.finish()
        async let b: Void = peer.finish()
        _ = try await (a, b)
        return timing
    }
}
