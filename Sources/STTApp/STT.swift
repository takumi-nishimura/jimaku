import AppKit
import Darwin
import Foundation
import STTCore

private struct LiveOptions {
    var source = "auto"
    var target: String? = "ja"
    var enableVad = true
    var file: URL?
    var mic = false
    var confirmStart = false
    var headless = false
    var json = false
    var checkAudio = false
    var timing = false
    var save: SessionDestination?
    var record = false
    var speakers = false
    var reprocessOf: String?

    init(_ args: [String], defaults: SessionMetadata? = nil) throws {
        var index = 0
        var targetSpecified = defaults != nil
        if let defaults {
            source = defaults.language
            target = defaults.target == "off" ? nil : defaults.target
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
            case "--confirm-start":
                confirmStart = true
            case "--mic":
                mic = true
            case "--no-vad":
                enableVad = false
            case "--headless":
                headless = true
            case "--json":
                json = true
            case "--timing":
                timing = true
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
            case "--from", "--to", "--file", "--engine":
                guard index < args.count, !args[index].hasPrefix("--") else {
                    throw STTError("\(option) の値を指定する．")
                }
                let value = args[index]
                index += 1
                switch option {
                case "--from": source = value
                case "--to":
                    targetSpecified = true
                    target = value == "off" ? nil : value
                case "--engine":
                    guard value == "whispercpp" else {
                        throw STTError("認識エンジンは whisper.cpp を使用する．")
                    }
                default: file = URL(fileURLWithPath: value)
                }
            default:
                throw STTError("Unknown option \(option). See jimaku --help.")
            }
        }
        if mic && file != nil {
            throw STTError("--mic と --file は同時に指定できない．")
        }
        if confirmStart && (!mic || headless || defaults != nil) {
            throw STTError("--confirm-start requires --mic and a local window.")
        }
        let supported = ["en", "ja"]
        guard (source == "auto" || supported.contains(source)), target.map({ $0 == "auto" || supported.contains($0) }) ?? true else {
            throw STTError("認識言語は auto・en・ja，翻訳先は auto・en・ja・off を指定する．")
        }
        if source == "auto", !targetSpecified {
            target = "auto"
        } else if source != "auto", source == target {
            target = nil
        }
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

            jimaku [--mic [--confirm-start]] [--from auto|en|ja] [--to auto|en|ja|off] [--no-vad]
                   [--file PATH] [--headless] [--json] [--timing] [--check-audio]
                   [--save [DIRECTORY] [--record] [--speakers]]
            jimaku reprocess DIRECTORY [--from auto|en|ja] [--to auto|en|ja|off] [--speakers|--no-speakers]
            """)
            return
        }
        do {
            var options: LiveOptions
            if arguments.first == "reprocess" {
                guard arguments.count >= 2, !arguments[1].hasPrefix("--") else {
                    throw STTError("Specify the saved session directory.")
                }
                let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let metadata = try SessionStorage.metadata(in: directory)
                let audio = directory.appendingPathComponent("audio.caf")
                guard metadata.recording, FileManager.default.isReadableFile(atPath: audio.path),
                      FileManager.default.isReadableFile(atPath: directory.appendingPathComponent("end.json").path)
                else { throw STTError("Reprocessing requires a closed session with a recording.") }
                options = try LiveOptions(Array(arguments.dropFirst(2)), defaults: metadata)
                guard !options.mic, options.file == nil, options.save == nil, !options.record, !options.checkAudio
                else { throw STTError("Reprocessing uses the stored recording and its own output directory.") }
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
                throw STTError("--record and --speakers require --save, which cannot be used with --check-audio.")
            }
            let state = RuntimePaths.resolveStateDirectory()
            let application = options.headless ? nil : NSApplication.shared
            application?.setActivationPolicy(.accessory)
            Task { @MainActor in
                if options.confirmStart, let application,
                   !confirmMicrophoneStart(application, record: options.record) {
                    printError("開始をキャンセルした．")
                    exit(0)
                }
                weak var runnerRef: LiveSession?
                let overlay: CaptionOverlay? = options.headless ? nil : CaptionOverlay(
                    stateDirectory: state,
                    expectsTranslation: options.target != nil,
                    onQuit: { runnerRef?.requestStop() }
                )
                let runner = LiveSession(options: options, stateDirectory: state, overlay: overlay)
                runnerRef = runner
                let status = await runner.run()
                exit(status)
            }
            if let application { application.run() } else { dispatchMain() }
        } catch {
            printError(error.localizedDescription)
            exit(1)
        }
    }

    @MainActor
    private static func confirmMicrophoneStart(_ application: NSApplication, record: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "会議の文字起こしを開始しますか？"
        alert.informativeText = record
            ? "選択中のマイクで文字起こしを行い，このMacに音声も保存します．"
            : "選択中のマイクで文字起こしを行います．"
        alert.addButton(withTitle: "開始")
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: alert.window, queue: .main
        ) { _ in printError("開始画面で操作を待っています．") }
        defer { NotificationCenter.default.removeObserver(observer) }
        application.activate()
        return alert.runModal() == .alertFirstButtonReturn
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
    private var whisperCpp: WhisperCppRecognizer?
    private var mlx: MLXTranslator?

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
            if let asr = whisperCpp { Task { await asr.stop() } }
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
        if let asr = whisperCpp { await asr.stop() }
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
                if self.input == nil {
                    if let worker = self.mlx { Task { await worker.stop() } }
                    if let asr = self.whisperCpp { Task { await asr.stop() } }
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
            throw STTError("認識に渡せる音声データが届かなかった．")
        }
        if peak == 0 {
            let hint = options.mic
                ? "無音だけを受信した．マイクの入力先とシステム設定のマイク許可を確認する．"
                : "無音だけを受信した．音が再生中なら，起動元のシステムオーディオ収録許可を確認する．"
            throw STTError(hint)
        }
        if !readyForRecognition {
            throw STTError("信号は届いたが，認識に渡せる発話区間が得られなかった．")
        }
        print("認識に渡せる発話候補を検出した．")
    }

    private func stream() async throws {
        let storage = try options.save.map {
            try SessionStorage(
                destination: $0,
                input: options.file != nil ? "file" : options.mic ? "microphone" : "system",
                language: options.source, target: options.target, record: options.record,
                speakers: options.speakers, reprocessOf: options.reprocessOf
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
        overlay?.status(options.target != nil ? "音声認識・翻訳モデルを準備中" : "音声認識モデルを準備中")

        // Launch translator subprocess concurrently with ASR engine loading.
        if options.target != nil {
            mlx = try MLXTranslator(state: state, models: models)
        }

        let recognizer = try WhisperCppRecognizer(
            state: state,
            models: models,
            language: options.source,
            enableVad: options.enableVad
        )
        whisperCpp = recognizer
        try await recognizer.waitUntilReady()
        guard !interrupted else { return }
        if let worker = mlx {
            overlay?.status("翻訳モデルの準備完了を待っています")
            try await worker.waitUntilReady()
        }
        guard !interrupted else { return }

        let timingHandler: (@Sendable (CaptionTiming) -> Void)?
        if options.timing {
            timingHandler = { (timing: CaptionTiming) in
                let ms = Int((timing.elapsedSeconds * 1000).rounded())
                let line = String(
                    format: "jimaku: [timing] %@ %@ block=%d audio=%.2fs elapsed=%dms\n",
                    timing.kind.rawValue,
                    timing.stage.rawValue,
                    timing.block,
                    timing.audioSeconds,
                    ms
                )
                FileHandle.standardError.write(Data(line.utf8))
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
        let session: CaptionSession
        if let fixedLanguage {
            session = CaptionSession(
                recognizer: recognizer, translator: translators[fixedLanguage],
                emitTranslationPartials: emitTranslationPartials, onTiming: timingHandler
            )
        } else {
            session = CaptionSession(
                detecting: recognizer, translators: translators,
                emitTranslationPartials: emitTranslationPartials, onTiming: timingHandler
            )
        }
        let speakers = options.speakers ? storage.map { SpeakerAnalysis(state: state, storage: $0) } : nil
        let source = try startInput()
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
                throw STTError(message)
            }
        }
    }
}
