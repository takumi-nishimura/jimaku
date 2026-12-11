import AppKit
import Darwin
import Foundation
import JimakuCore

private struct LiveOptions {
    var source = "auto"
    var target: String? = "ja"
    var engine: ASREngine = .whispercpp
    var cohereTranscriptMode: CohereTranscriptMode?
    var enableVad = true
    var file: URL?
    var mic = false
    var headless = false
    var json = false
    var checkAudio = false
    var timing = false
    var save: SessionDestination?
    var record = false
    var speakers = false
    var reprocessOf: String?
    var wholeFile = false
    var draftsOverride: Bool?
    var draftModel: String?
    var translateFinalOnly = false

    init(_ args: [String], defaults: SessionMetadata? = nil) throws {
        var index = 0
        var targetSpecified = defaults != nil
        if let defaults {
            source = defaults.language
            target = defaults.target == "off" ? nil : defaults.target
            if let storedEngine = defaults.engine, let selected = ASREngine(rawValue: storedEngine) {
                engine = selected
            }
            speakers = defaults.speakers
        }
        while index < args.count {
            let option = args[index]
            index += 1
            switch option {
            case "--record":
                record = true
            case "--speakers":
                speakers = true
            case "--no-speakers":
                speakers = false
            case "--mic":
                mic = true
            case "--no-vad":
                enableVad = false
            case "--whole-file":
                wholeFile = true
            case "--headless":
                headless = true
            case "--drafts":
                guard draftsOverride != false else {
                    throw JimakuError("--drafts と --no-drafts は同時に指定できない．")
                }
                draftsOverride = true
            case "--no-drafts":
                guard draftsOverride != true else {
                    throw JimakuError("--drafts と --no-drafts は同時に指定できない．")
                }
                draftsOverride = false
            case "--json":
                json = true
            case "--timing":
                timing = true
            case "--translate-final-only":
                translateFinalOnly = true
            case "--check-audio":
                checkAudio = true
                headless = true
            case "--save":
                if index < args.count, !args[index].hasPrefix("--") {
                    save = .directory(URL(fileURLWithPath: args[index], isDirectory: true))
                    index += 1
                } else {
                    save = .automatic(RuntimePaths.resolveSessionsDirectory())
                }
            case "--from", "--to", "--file", "--engine", "--draft-model", "--cohere-transcript-mode":
                guard index < args.count, !args[index].hasPrefix("--") else {
                    throw JimakuError("\(option) の値を指定する．")
                }
                let value = args[index]
                index += 1
                switch option {
                case "--from": source = value
                case "--to":
                    targetSpecified = true
                    target = value == "off" ? nil : value
                case "--engine":
                    guard let selected = ASREngine(rawValue: value) else {
                        throw JimakuError("認識エンジンは whispercpp または cohere を指定する．")
                    }
                    engine = selected
                case "--draft-model":
                    guard !value.isEmpty else { throw JimakuError("--draft-model の値を指定する．") }
                    draftModel = value
                case "--cohere-transcript-mode":
                    guard let mode = CohereTranscriptMode(rawValue: value) else {
                        throw JimakuError("--cohere-transcript-mode には verbatim または clean を指定する．")
                    }
                    cohereTranscriptMode = mode
                default: file = URL(fileURLWithPath: value)
                }
            default:
                throw JimakuError("Unknown option \(option). See jimaku --help.")
            }
        }
        if mic && file != nil {
            throw JimakuError("--mic と --file は同時に指定できない．")
        }
        if cohereTranscriptMode != nil, engine != .cohere {
            throw JimakuError("--cohere-transcript-mode には --engine cohere を指定する．")
        }
        if engine == .cohere, let draftModel, draftModel != "nano" {
            throw JimakuError("Cohere の --draft-model には nano を指定する．")
        }
        let supported = ["en", "ja"]
        guard (source == "auto" || supported.contains(source)), target.map({ $0 == "auto" || supported.contains($0) }) ?? true else {
            throw JimakuError("認識言語は auto・en・ja，翻訳先は auto・en・ja・off を指定する．")
        }
        if wholeFile {
            guard defaults != nil else { throw JimakuError("--whole-file は reprocess 専用のオプションです．") }
            guard engine == .cohere else { throw JimakuError("--whole-file には --engine cohere を指定する．") }
            guard target == nil else { throw JimakuError("--whole-file では翻訳を利用できない．--to off を指定する．") }
            let incompatible = [
                ("--drafts", draftsOverride == true), ("--draft-model", draftModel != nil),
                ("--translate-final-only", translateFinalOnly), ("--no-vad", !enableVad),
                ("--record", record), ("--mic", mic), ("--file", file != nil),
                ("--save", save != nil), ("--check-audio", checkAudio),
            ].compactMap { option, selected in selected ? option : nil }
            guard incompatible.isEmpty else {
                throw JimakuError("--whole-file と \(incompatible.joined(separator: "，")) は同時に指定できない．")
            }
        }
        if source == "auto", !targetSpecified {
            target = "auto"
        } else if source != "auto", source == target {
            target = nil
        }
    }

    var enableDrafts: Bool {
        draftsOverride ?? !headless
    }

    func targetLanguage(for sourceLanguage: CaptionLanguage) -> CaptionLanguage? {
        if target == "auto" {
            return sourceLanguage == .english ? .japanese : .english
        }
        guard let target, target != sourceLanguage.rawValue else { return nil }
        return CaptionLanguage(rawValue: target)
    }
}

enum RuntimePaths {
    static func resolveSessionsDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["JIMAKU_SESSIONS_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let home = env["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Jimaku/sessions", isDirectory: true)
    }

    static func resolveStateDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["JIMAKU_STATE"], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        // When launched directly from <state>/jimaku.app/Contents/MacOS/jimaku,
        // the bundle's parent directory is the state directory.
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            let candidate = bundleURL.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("models").path) {
                return candidate
            }
        }
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/jimaku", isDirectory: true)
        return appSupport
    }
}

@main
struct Jimaku {
    @MainActor
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "live" { arguments.removeFirst() }

        if arguments == ["--help"] || arguments == ["-h"] {
            print("""
            Live captions and two-way English–Japanese translation for macOS

            jimaku [--mic] [--from auto|en|ja] [--to auto|en|ja|off] [--no-vad]
                   [--engine whispercpp|cohere] [--draft-model MODEL] [--file PATH]
                   [--cohere-transcript-mode verbatim|clean]
                   [--headless] [--drafts] [--no-drafts]
                   [--json] [--timing] [--check-audio] [--translate-final-only]
                   [--save [DIRECTORY] [--record] [--speakers]]
            jimaku reprocess DIRECTORY [--engine whispercpp|cohere] [--from auto|en|ja]
                   [--to auto|en|ja|off] [--speakers|--no-speakers] [--json] [--timing]
                   [--whole-file] [--cohere-transcript-mode verbatim|clean]

            Use --engine cohere --draft-model nano for Nano drafts.
            Cohere transcript mode defaults to verbatim.
            Drafts are enabled in the overlay and require --drafts with --headless.
            Whole-file reprocessing requires Cohere with translation and drafts disabled.
            """)
            return
        }
        do {
            var options: LiveOptions
            if arguments.first == "reprocess" {
                guard arguments.count >= 2, !arguments[1].hasPrefix("--") else {
                    throw JimakuError("Specify the saved session directory.")
                }
                let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let metadata = try SessionStorage.metadata(in: directory)
                let audio = directory.appendingPathComponent("audio.caf")
                guard metadata.recording, FileManager.default.isReadableFile(atPath: audio.path),
                      FileManager.default.isReadableFile(atPath: directory.appendingPathComponent("end.json").path)
                else { throw JimakuError("Reprocessing requires a closed session with a recording.") }
                options = try LiveOptions(Array(arguments.dropFirst(2)), defaults: metadata)
                if options.engine == .cohere, options.draftModel != nil {
                    throw JimakuError("Cohere Nano の --draft-model はライブ認識で指定する．")
                }
                guard !options.mic, options.file == nil, options.save == nil, !options.record, !options.checkAudio
                else { throw JimakuError("Reprocessing uses the stored recording and its own output directory.") }
                let runs = directory.appendingPathComponent("reprocessed", isDirectory: true)
                try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                options.file = audio
                options.save = .directory(runs.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true))
                options.headless = true
                options.reprocessOf = metadata.id
            } else {
                options = try LiveOptions(arguments)
            }
            guard (!options.record && !options.speakers) || options.save != nil,
                  !options.checkAudio || options.save == nil else {
                throw JimakuError("--record and --speakers require --save, which cannot be used with --check-audio.")
            }
            let state = RuntimePaths.resolveStateDirectory()
            let application = options.headless ? nil : NSApplication.shared
            application?.setActivationPolicy(.accessory)
            weak var runnerRef: LiveSession?
            let overlay: CaptionOverlay? = options.headless ? nil : CaptionOverlay(
                stateDirectory: state,
                expectsTranslation: options.target != nil,
                onQuit: { runnerRef?.requestStop() }
            )
            let runner = LiveSession(options: options, stateDirectory: state, overlay: overlay)
            runnerRef = runner
            Task { @MainActor in
                let status = await runner.run()
                exit(status)
            }
            if let application { application.run() } else { dispatchMain() }
        } catch {
            printError(error.localizedDescription)
            exit(1)
        }
    }
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data(("jimaku: " + message + "\n").utf8))
}

@MainActor
private final class LiveSession {
    private let options: LiveOptions
    private let stateDirectory: URL
    private let overlay: CaptionOverlay?
    private var input: (any AudioInput)?
    private var interrupted = false
    private var userQuit = false
    private var signals: [DispatchSourceSignal] = []
    private var asrWorker: ASRWorkerRecognizer?
    private var mlx: MLXTranslator?
    private var wholeFileAudio: WholeFileAudio?

    init(options: LiveOptions, stateDirectory: URL, overlay: CaptionOverlay?) {
        self.options = options
        self.stateDirectory = stateDirectory
        self.overlay = overlay
    }

    func requestStop() {
        if interrupted { exit(0) }
        userQuit = true
        interrupted = true
        input?.stop()
        if input == nil {
            if let worker = mlx { Task { await worker.stop() } }
            if let asr = asrWorker { Task { await asr.stop() } }
        }
    }

    func run() async -> Int32 {
        installSignals()
        let status: Int32
        do {
            if options.checkAudio {
                try await checkAudio()
            } else {
                try await stream()
            }
            status = 0
        } catch {
            if !interrupted { printError(error.localizedDescription) }
            status = userQuit ? 0 : (interrupted ? 130 : 1)
        }
        input?.stop()
        if let asr = asrWorker { await asr.stop() }
        if let mlx { await mlx.stop() }
        overlay?.close()
        signals.forEach { $0.cancel() }
        return status
    }

    private func installSignals() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let watcher = DispatchSource.makeSignalSource(signal: number, queue: .main)
            watcher.setEventHandler { [weak self] in
                guard let self else { return }
                if self.interrupted { exit(130) }
                self.interrupted = true
                self.input?.stop()
                self.wholeFileAudio?.stopSegmentation()
                if self.input == nil {
                    if let worker = self.mlx { Task { await worker.stop() } }
                    if let asr = self.asrWorker { Task { await asr.stop() } }
                }
            }
            signals.append(watcher)
            watcher.resume()
        }
    }

    private func startInput() throws -> any AudioInput {
        let source: any AudioInput
        if let file = options.file {
            source = try FileAudio(url: file, realtime: options.reprocessOf == nil)
        } else if options.mic {
            source = try MicrophoneAudio()
        } else {
            source = try SystemAudio()
        }
        input = source
        return source
    }

    private func checkAudio() async throws {
        let source = try startInput()
        printError(options.mic ? "マイク入力を最大5秒確認する．" : "音声入力を最大5秒確認する．")
        let deadline = Task { @MainActor in
            try await Task.sleep(for: .seconds(5))
            source.stop()
        }
        defer { deadline.cancel() }
        var sampleCount = 0
        var peak: Float = 0
        var windows = AudioWindows()
        var readyForRecognition = false
        for try await packet in source.samples {
            let samples = packet.samples
            sampleCount += samples.count
            for sample in samples where sample.isFinite {
                peak = max(peak, abs(sample))
            }
            if !readyForRecognition {
                readyForRecognition = !windows.append(samples).isEmpty
            }
        }
        readyForRecognition = readyForRecognition || !windows.finish().isEmpty
        let level = peak == 0 ? "無音" : String(format: "%.1f dBFS", 20 * log10(peak))
        print("16 kHz PCM \(sampleCount) サンプル，ピーク \(level)")
        guard !interrupted else { return }
        if sampleCount == 0 {
            throw JimakuError("認識に渡せる音声データが届かなかった．")
        }
        if peak == 0 {
            let hint = options.mic
                ? "無音だけを受信した．マイクの入力先とシステム設定のマイク許可を確認する．"
                : "無音だけを受信した．音が再生中なら，起動元のシステムオーディオ収録許可を確認する．"
            throw JimakuError(hint)
        }
        if !readyForRecognition {
            throw JimakuError("信号は届いたが，認識に渡せる発話区間が得られなかった．")
        }
        print("認識に渡せる発話候補を検出した．")
    }

    private func stream() async throws {
        let storage = try options.save.map {
            try SessionStorage(
                destination: $0,
                input: options.file != nil ? "file" : options.mic ? "microphone" : "system",
                language: options.source, target: options.target, engine: options.engine, record: options.record,
                speakers: options.speakers, reprocessOf: options.reprocessOf,
                segmentation: options.wholeFile ? "whole-file" : nil
            )
        }
        if let storage { printError("Session: \(storage.directory.path)") }
        do {
            try await stream(storage: storage)
        } catch {
            try storage?.finish(status: "failed", message: error.localizedDescription)
            throw error
        }
        try storage?.finish(status: interrupted ? "stopped" : "complete")
    }

    private func stream(storage: SessionStorage?) async throws {
        let state = stateDirectory
        let models = state.appendingPathComponent("models")
        if options.wholeFile {
            wholeFileAudio = try WholeFileAudio(state: state, models: models)
        }
        defer {
            wholeFileAudio?.close()
            wholeFileAudio = nil
        }
        overlay?.status(options.target != nil ? "音声認識・翻訳モデルを準備中" : "音声認識モデルを準備中")

        // Launch translator subprocess concurrently with ASR engine loading.
        if options.target != nil {
            mlx = try MLXTranslator(state: state, models: models)
        }

        let draftModel = options.engine == .cohere && !options.enableDrafts ? nil : options.draftModel
        let recognizer = try ASRWorkerRecognizer(
            engine: options.engine,
            state: state,
            models: models,
            language: options.source,
            enableVad: options.enableVad,
            draftModel: draftModel,
            cohereTranscriptMode: options.cohereTranscriptMode ?? .verbatim
        )
        asrWorker = recognizer
        try await recognizer.waitUntilReady()
        guard !interrupted else { return }
        if let worker = mlx {
            overlay?.status("翻訳モデルの準備完了を待っています")
            try await worker.waitUntilReady()
        }
        guard !interrupted else { return }

        let timingHandler: (@Sendable (CaptionTiming) -> Void)?
        if options.timing {
            let cohere = options.engine == .cohere
            timingHandler = { (timing: CaptionTiming) in
                let ms = Int((timing.elapsedSeconds * 1000).rounded())
                let line = String(
                    format: "jimaku: [timing] %@ %@ block=%d audio=%.2fs elapsed=%dms",
                    timing.kind.rawValue,
                    timing.stage.rawValue,
                    timing.block,
                    timing.audioSeconds,
                    ms
                )
                var message = line
                if cohere, timing.kind == .recognition {
                    let model = timing.stage == .draft && draftModel == "nano" ? "cohere-nano" : "cohere"
                    message += " model=\(model)"
                }
                FileHandle.standardError.write(Data((message + "\n").utf8))
            }
        } else {
            timingHandler = nil
        }

        var translators: [CaptionLanguage: any CaptionTranslator] = [:]
        if let mlx {
            for language in [CaptionLanguage.english, .japanese] {
                if let target = options.targetLanguage(for: language) {
                    translators[language] = MLXCaptionTranslator(worker: mlx, sourceLanguage: language, targetLanguage: target)
                }
            }
        }
        let fixedLanguage = CaptionLanguage(rawValue: options.source)
        let emitTranslationPartials = !options.headless || options.json
        let translationSettings = CaptionTranslationSettings(translateDrafts: !options.translateFinalOnly)
        let hasAlignedContinuations = options.engine == .cohere
        // Cohere drafts use the primary worker unless Nano was explicitly loaded.
        // whisper.cpp drafts intentionally use cheaper decode parameters even when
        // no separate draft model exists, so they are not final-quality reusable.
        let draftDecodeIsFinalQuality = options.engine == .cohere && draftModel == nil
        let speechRecognizer: any SpeechRecognizer
        let detectingRecognizer: any LanguageDetectingSpeechRecognizer
        if draftDecodeIsFinalQuality {
            let reusableRecognizer = FinalQualityDraftASRRecognizer(base: recognizer)
            speechRecognizer = reusableRecognizer
            detectingRecognizer = reusableRecognizer
        } else {
            speechRecognizer = recognizer
            detectingRecognizer = recognizer
        }
        let session: CaptionSession
        if let fixedLanguage {
            session = CaptionSession(
                recognizer: speechRecognizer, translator: translators[fixedLanguage],
                emitTranslationPartials: emitTranslationPartials,
                enableDrafts: options.enableDrafts,
                previewForcedContinuations: hasAlignedContinuations,
                completeEnglishForcedBoundaries: hasAlignedContinuations && fixedLanguage == .english,
                translationSettings: translationSettings, onTiming: timingHandler
            )
        } else {
            session = CaptionSession(
                detecting: detectingRecognizer, translators: translators,
                emitTranslationPartials: emitTranslationPartials,
                enableDrafts: options.enableDrafts,
                previewForcedContinuations: hasAlignedContinuations,
                completeEnglishForcedBoundaries: hasAlignedContinuations,
                translationSettings: translationSettings, onTiming: timingHandler
            )
        }
        let speakers = options.speakers ? storage.map { SpeakerAnalysis(state: state, storage: $0) } : nil
        let source = try startInput()
        if let wholeFileAudio {
            do {
                try await processWholeFile(
                    wholeFileAudio, source: source, session: session, storage: storage, speakers: speakers
                )
            } catch {
                try await speakers?.finish()
                throw error
            }
            try await speakers?.finish()
            return
        }
        let waitMessage: String
        if options.file != nil {
            waitMessage = "音声ファイルを処理中"
        } else if options.mic {
            waitMessage = "マイク音声を待っています"
        } else {
            waitMessage = "再生音声を待っています"
        }
        overlay?.status(waitMessage)
        printError("字幕を開始した．停止は Ctrl+C またはメニューバーの「終了」．")
        var receivedAudio = false
        var receivedSignal = false
        var checkingInput = true
        let checkAudioCmd = options.mic ? "jimaku --mic --check-audio" : "jimaku --check-audio"
        let startupCheck = Task { @MainActor in
            try await Task.sleep(for: .seconds(5))
            checkingInput = false
            guard !interrupted, !receivedSignal else { return }
            let message = receivedAudio ? "無音データを受信しています" : "音声データが届いていません"
            overlay?.status(message)
            printError("\(message)．\(checkAudioCmd) で取得状況を確認できる．")
        }
        let feed = Task { @MainActor in
            do {
                for try await packet in source.samples {
                    let samples = packet.samples
                    if let storage, let gap = packet.missingSeconds {
                        try storage.append(SessionEvent(kind: "input_gap", start: storage.duration, missingSeconds: gap))
                    }
                    if checkingInput, !samples.isEmpty {
                        receivedAudio = true
                        receivedSignal = receivedSignal || samples.contains { $0.isFinite && $0 != 0 }
                    }
                    try storage?.append(samples)
                    if options.reprocessOf != nil {
                        await session.appendOffline(samples)
                    } else {
                        await session.append(samples)
                    }
                    await speakers?.append(samples, offline: options.reprocessOf != nil)
                }
                await session.finish()
            } catch {
                await session.finish()
                throw error
            }
        }
        defer {
            source.stop()
            feed.cancel()
            startupCheck.cancel()
        }
        let encoder = JSONEncoder()
        do {
            try await deliver(session, fixedLanguage: fixedLanguage, translators: translators, storage: storage, encoder: encoder)
            try await feed.value
        } catch {
            source.stop()
            feed.cancel()
            _ = await feed.result
            try await speakers?.finish()
            throw error
        }
        try await speakers?.finish()
    }

    private func processWholeFile(
        _ audio: WholeFileAudio, source: any AudioInput, session: CaptionSession,
        storage: SessionStorage?, speakers: SpeakerAnalysis?
    ) async throws {
        defer { source.stop() }
        printError("録音全体を読み込み，発話区間を確定する．")
        for try await packet in source.samples {
            try audio.append(packet.samples)
            try storage?.append(packet.samples)
            await speakers?.append(packet.samples, offline: true)
        }
        guard !interrupted else { return }
        let started = ContinuousClock.now
        let utterances: [Range<Int>]
        do {
            utterances = try await audio.utterances()
        } catch {
            if interrupted { return }
            throw error
        }
        if options.timing {
            let elapsed = started.duration(to: .now)
            let milliseconds = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            printError("[timing] segmentation whole-file utterances=\(utterances.count) elapsed=\(milliseconds)ms")
        }

        // The utterance producer and caption consumer advance together, as in causal replay.
        let feed = Task { @MainActor in
            do {
                for (index, span) in utterances.enumerated() {
                    guard !Task.isCancelled, !interrupted else { break }
                    let samples = try audio.samples(in: span)
                    await session.appendFinalUtterance(samples, block: index + 1, start: span.lowerBound)
                }
                await session.finish()
            } catch {
                await session.finish()
                throw error
            }
        }
        do {
            try await deliver(session, fixedLanguage: nil, translators: [:], storage: storage, encoder: JSONEncoder())
            try await feed.value
        } catch {
            feed.cancel()
            _ = await feed.result
            throw error
        }
    }

    private func deliver(
        _ session: CaptionSession, fixedLanguage: CaptionLanguage?,
        translators: [CaptionLanguage: any CaptionTranslator], storage: SessionStorage?, encoder: JSONEncoder
    ) async throws {
        for await event in session.events {
            switch event {
            case .caption(let caption):
                let expectsTranslation = (fixedLanguage ?? caption.sourceLanguage)
                    .map { translators[$0] != nil } ?? false
                overlay?.update(caption, expectsTranslation: expectsTranslation)
                try storage?.append(caption)
                if options.json {
                    var json = try encoder.encode(caption)
                    json.append(10)
                    try FileHandle.standardOutput.write(contentsOf: json)
                } else if options.headless && caption.stage == .final &&
                    (!expectsTranslation || caption.translation != nil) {
                    print(caption.translation ?? caption.source)
                }
            case .failure(let message):
                throw JimakuError(message)
            }
        }
    }
}
