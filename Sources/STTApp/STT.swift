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
    var headless = false
    var json = false
    var checkAudio = false
    var timing = false

    init(_ args: [String]) throws {
        var index = 0
        var targetSpecified = false
        while index < args.count {
            let option = args[index]
            index += 1
            switch option {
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
        let supported = ["en", "ja"]
        guard (source == "auto" || supported.contains(source)), target.map(supported.contains) ?? true else {
            throw STTError("認識言語は auto・en・ja，翻訳先は en・ja・off を指定する．")
        }
        if source == "auto", !targetSpecified {
            target = "auto"
        } else if source == target {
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
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "live" { arguments.removeFirst() }

        if arguments == ["--help"] || arguments == ["-h"] {
            print("""
            Live captions and two-way English–Japanese translation for macOS

            jimaku [--mic] [--from auto|en|ja] [--to en|ja|off] [--no-vad]
                   [--file PATH] [--headless] [--json] [--timing] [--check-audio]
            """)
            return
        }
        do {
            let options = try LiveOptions(arguments)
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
            source = try FileAudio(url: file)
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
        for try await samples in source.samples {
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
                for try await samples in source.samples {
                    if checkingInput, !samples.isEmpty {
                        receivedAudio = true
                        receivedSignal = receivedSignal || samples.contains { $0.isFinite && $0 != 0 }
                    }
                    await session.append(samples)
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
        for await event in session.events {
            switch event {
            case .caption(let caption):
                let expectsTranslation = (fixedLanguage ?? caption.sourceLanguage)
                    .map { translators[$0] != nil } ?? false
                overlay?.update(caption, expectsTranslation: expectsTranslation)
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
        try await feed.value
    }
}
