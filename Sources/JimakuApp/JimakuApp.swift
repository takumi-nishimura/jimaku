import AppKit
import Darwin
import Foundation
import JimakuCore

private final class MachineReadableReporter {
    private struct Line: Encodable {
        let protocolName = "jimaku-machine-readable"
        let version = 1
        let provider = "jimaku"
        let state: String
        var session: String?
        var status: String?
        var reason: String?
        var inputSeconds: Double?
        var coverageSeconds: Double?
        var unprocessedSeconds: Double?
        var utterances: Int?
        var translations: Int?
        var inputGaps: Int?
        var unprocessedRanges: Int?

        enum CodingKeys: String, CodingKey {
            case protocolName = "protocol"
            case version, provider, state, session, status, reason
            case inputSeconds, coverageSeconds, unprocessedSeconds
            case utterances, translations, inputGaps, unprocessedRanges
        }
    }

    private let encoder = JSONEncoder()
    private var session: String?
    private var ended = false

    func state(_ state: String) {
        emit(Line(state: state, session: session))
    }

    func sessionOpened(_ session: String) {
        self.session = session
        emit(Line(state: "session_open", session: session))
    }

    func end(status: String, reason: String) {
        end(SessionEndSummary(
            status: status, reason: reason, end: 0, coverageSeconds: 0, unprocessedSeconds: 0,
            utterances: 0, translations: 0, inputGaps: 0, unprocessedRanges: 0
        ), includeCounts: false)
    }

    func end(_ summary: SessionEndSummary, includeCounts: Bool = true) {
        guard !ended else { return }
        ended = true
        emit(Line(
            state: "ended",
            session: session,
            status: summary.status,
            reason: summary.reason,
            inputSeconds: includeCounts ? summary.end : nil,
            coverageSeconds: includeCounts ? summary.coverageSeconds : nil,
            unprocessedSeconds: includeCounts ? summary.unprocessedSeconds : nil,
            utterances: includeCounts ? summary.utterances : nil,
            translations: includeCounts ? summary.translations : nil,
            inputGaps: includeCounts ? summary.inputGaps : nil,
            unprocessedRanges: includeCounts ? summary.unprocessedRanges : nil
        ))
    }

    private func emit(_ line: Line) {
        guard var data = try? encoder.encode(line) else { return }
        data.append(10)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}

struct LiveOptions {
    var source = "auto"
    var cleanup: JapaneseCleanup? = JapaneseCleanup()
    var target: String? = "ja"
    var engine: ASREngine = .whispercpp
    var speech: SpeechOptions?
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
    var autoReprocess = false
    var saveOnly = false
    var disableSpeakers = false
    var lowPower = false
    var speakers = false
    var matchProfile = false
    var skipProfile = false
    var reprocessOf: String?
    var wholeFile = false
    var automaticReplay = false
    var replayReason: String?
    var recordingPlan: RecordingPlan?
    var draftsOverride: Bool?
    var draftModel: String?
    var translateFinalOnly = false
    var machineReadable = false
    var benchmark: ReplayMode?
    var speak = false
    var speechOutput: String?
    var speechWAV: URL?
    var interruptSpeech = false
    var reference: ReferenceVoice?

    init(_ args: [String], defaults: SessionMetadata? = nil) throws {
        var index = 0
        var speechName: String?
        var speechDevice: String?
        var streaming: Bool?
        var keywords: URL?
        var linkedVoice = false
        var voiceAudio: URL?
        var voiceText: URL?
        var engineSpecified = false
        var segmentation: String?
        var window: Int?
        var context: Int?
        let recordingCommand = defaults == nil && args.first == "record"
        var targetSpecified = defaults != nil || recordingCommand
        if recordingCommand {
            index = 1
            target = nil
            record = true
            autoReprocess = true
            save = .automatic(RuntimePaths.resolveSessionsDirectory())
        }
        if let defaults {
            source = defaults.language
            target = defaults.target == "off" ? nil : defaults.target
            if let selected = ASREngine(rawValue: defaults.engine) {
                engine = selected
            }
            speakers = defaults.speakers
        }
        while index < args.count {
            let option = args[index]
            index += 1
            switch option {
            case "--save" where recordingCommand, "--record" where recordingCommand,
                 "--auto-reprocess" where recordingCommand:
                throw JimakuError("jimaku record は保存先を1つ指定するか省略する．再処理を省くには --no-reprocess を使う．")
            case "--no-cleanup":
                cleanup = nil
            case "--no-reprocess":
                guard recordingCommand && autoReprocess else {
                    throw JimakuError("--no-reprocess は jimaku record で1回だけ指定できる．")
                }
                autoReprocess = false
            case "--speak": speak = true
            case "--tts-profile":
                guard !linkedVoice else { throw JimakuError("--tts-profile の重複指定です．") }
                linkedVoice = true
            case "--speech-interrupt": interruptSpeech = true
            case "--speech-output", "--speech-wav":
                guard index < args.count, !args[index].isEmpty, !args[index].hasPrefix("--") else {
                    throw JimakuError("\(option) の値を指定する．")
                }
                if option == "--speech-output" {
                    guard speechOutput == nil else { throw JimakuError("出力先の指定が重複している．") }
                    speechOutput = args[index]
                } else {
                    guard speechWAV == nil else { throw JimakuError("音声保存先の指定が重複している．") }
                    speechWAV = URL(fileURLWithPath: args[index], isDirectory: true)
                }
                index += 1
            case "--speech-stream", "--no-speech-stream":
                guard streaming == nil else { throw JimakuError("逐次認識の指定が重複している．") }
                streaming = option == "--speech-stream"
            case "--auto-reprocess":
                autoReprocess = true
            case "--record":
                record = true
            case "--speakers":
                speakers = true
                disableSpeakers = false
            case "--no-profile":
                skipProfile = true
            case "--no-speakers":
                speakers = false
                disableSpeakers = true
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
            case "--machine-readable":
                machineReadable = true
                headless = true
            case "--timing":
                timing = true
            case "--benchmark":
                guard benchmark == nil, index < args.count, let mode = ReplayMode(rawValue: args[index]) else {
                    throw JimakuError("--benchmark には realtime または offline を一度指定する．")
                }
                index += 1
                benchmark = mode
                headless = true
            case "--translate-final-only":
                translateFinalOnly = true
            case "--low-power":
                lowPower = true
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
            case "--dictionary", "--from", "--to", "--file", "--engine", "--draft-model", "--cohere-transcript-mode",
                 "--voice-reference", "--voice-transcript",
                 "--speech-model", "--speech-device", "--speech-keywords", "--segmentation", "--window", "--context":
                guard index < args.count, !args[index].hasPrefix("--") else {
                    throw JimakuError("\(option) の値を指定する．")
                }
                let value = args[index]
                index += 1
                switch option {
                case "--dictionary":
                    cleanup = try JapaneseCleanup.loadDictionary(value)
                case "--from": source = value
                case "--to":
                    targetSpecified = true
                    target = value == "off" ? nil : value
                case "--engine":
                    guard let selected = ASREngine(rawValue: value) else {
                        throw JimakuError("認識エンジンは whispercpp，cohere，speechcpp を指定する．")
                    }
                    engine = selected
                    engineSpecified = true
                case "--speech-model": speechName = value
                case "--speech-device": speechDevice = value
                case "--speech-keywords": keywords = URL(fileURLWithPath: value)
                case "--voice-reference":
                    guard voiceAudio == nil, !value.isEmpty else { throw JimakuError("--voice-reference を一度指定する．") }
                    voiceAudio = URL(fileURLWithPath: value)
                case "--voice-transcript":
                    guard voiceText == nil, !value.isEmpty else { throw JimakuError("--voice-transcript を一度指定する．") }
                    voiceText = URL(fileURLWithPath: value)
                case "--segmentation":
                    guard segmentation == nil else { throw JimakuError("--segmentation の指定が重複している．") }
                    segmentation = value
                case "--window", "--context":
                    guard let seconds = Int(value), (0...30).contains(seconds) else {
                        throw JimakuError("\(option) には30以下の非負の整数秒を指定する．")
                    }
                    if option == "--window" { window = seconds } else { context = seconds }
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
                guard recordingCommand, !option.isEmpty, !option.hasPrefix("-"),
                      case .automatic = save else {
                    throw JimakuError("Unknown argument \(option). See jimaku \(recordingCommand ? "record" : "live") --help.")
                }
                save = .directory(URL(fileURLWithPath: option, isDirectory: true))
            }
        }
        if recordingCommand && (machineReadable || checkAudio) {
            throw JimakuError("jimaku record と --machine-readable，--check-audio は併用できない．")
        }
        if autoReprocess {
            guard defaults == nil, save != nil, record, !machineReadable, !checkAudio else {
                throw JimakuError("--auto-reprocess は通常の --save --record 専用です．")
            }
        }
        if skipProfile && defaults == nil && !autoReprocess && !speakers {
            throw JimakuError("--no-profile は --speakers または再処理と一緒に使います．")
        }
        if speakers && defaults == nil && headless && save == nil {
            throw JimakuError("--headless で --speakers を使う場合は，話者区間の保存先に --save を指定してください．")
        }
        if args.contains("--no-cleanup") && args.contains("--dictionary") {
            throw JimakuError("--dictionary と --no-cleanup は併用できません．")
        }
        if mic && file != nil {
            throw JimakuError("--mic と --file は同時に指定できない．")
        }
        if lowPower {
            guard draftsOverride != true, draftModel == nil, streaming != true, keywords == nil else {
                throw JimakuError("--low-power は暫定認識・逐次認識・辞書と同時に指定できない．")
            }
            draftsOverride = false
            translateFinalOnly = true
        }
        if let benchmark {
            guard file != nil, defaults == nil, !machineReadable, !json, !checkAudio, save == nil else {
                throw JimakuError("--benchmark は --file 専用で，--json，--machine-readable，--check-audio，--save と併用できない．")
            }
            if benchmark == .offline && (draftsOverride == true || draftModel != nil) {
                throw JimakuError("--benchmark offline は確定認識のみを計測する．")
            }
        }
        if segmentation == "long-form", engine == .speechcpp, speechName == nil {
            speechName = SpeechModel.transcribe.rawValue
        }
        if engine == .speechcpp {
            guard let name = speechName ?? defaults?.speechModel,
                  let selected = SpeechModel(rawValue: name) else {
                let list = SpeechModel.allCases.map(\.rawValue).joined(separator: "，")
                throw JimakuError("--speech-model には \(list) のいずれかを指定する．")
            }
            let device = speechDevice ?? defaults?.speechDevice ?? "auto"
            guard ["auto", "cpu", "gpu"].contains(device) else {
                throw JimakuError("--speech-device には auto，cpu，gpu を指定する．")
            }
            guard !selected.japaneseOnly || source != "en" else {
                throw JimakuError("\(name) は日本語専用です．--from ja または auto を指定する．")
            }
            if let draftModel, selected != .cohere || draftModel != "nano" {
                throw JimakuError("speech.cpp の --draft-model nano は cohere-transcribe-2.0 専用です．")
            }
            let inherited = defaults?.speechModel == name && defaults?.speechStreaming == true
            let incremental = !lowPower && (streaming ?? inherited)
            guard !incremental || selected == .haas || selected == .nemotron else {
                throw JimakuError("--speech-stream には Haas または Nemotron Streaming を指定する．")
            }
            var dictionary = Data()
            if let keywords {
                guard incremental, selected == .haas else {
                    throw JimakuError("--speech-keywords は Haas の --speech-stream で利用できる．")
                }
                guard (try? keywords.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let handle = try? FileHandle(forReadingFrom: keywords) else {
                    throw JimakuError("--speech-keywords のファイルを開けなかった．")
                }
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: 4097), data.count <= 4096,
                      !data.contains(0), let text = String(data: data, encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw JimakuError("--speech-keywords は空でない4096バイト以内のUTF-8で指定する．")
                }
                dictionary = data
            }
            speech = SpeechOptions(model: selected, device: device, streaming: incremental, keywords: dictionary)
        } else if speechName != nil || speechDevice != nil || streaming != nil || keywords != nil {
            throw JimakuError("--speech-model と --speech-device には --engine speechcpp を指定する．")
        }
        if cohereTranscriptMode != nil, engine != .cohere, speech?.model.isCohere != true {
            throw JimakuError("--cohere-transcript-mode には --engine cohere を指定する．")
        }
        if engine == .cohere, let draftModel, draftModel != "nano" {
            throw JimakuError("Cohere の --draft-model には nano を指定する．")
        }
        let supported = ["en", "ja"]
        guard (source == "auto" || supported.contains(source)), target.map({ $0 == "auto" || supported.contains($0) }) ?? true else {
            throw JimakuError("認識言語は auto・en・ja，翻訳先は auto・en・ja・off を指定する．")
        }
        if segmentation == "live" {
            guard defaults != nil, !wholeFile else {
                throw JimakuError("--segmentation live は reprocess 専用で，--whole-file と同時に指定できない．")
            }
        } else if let segmentation {
            guard defaults != nil, !wholeFile, !record, !mic, file == nil, save == nil, !checkAudio,
                  draftsOverride != true, draftModel == nil, !translateFinalOnly, target == nil else {
                throw JimakuError("--segmentation は reprocess 専用です．--to off を指定し，--whole-file，暫定認識，入力・保存先の指定を外す．")
            }
            switch segmentation {
            case "fixed":
                guard engine == .cohere || speech?.model == .cohere else {
                    throw JimakuError("--segmentation fixed には Cohere Full を指定する．")
                }
                recordingPlan = try RecordingPlan(window: window ?? 24, context: context ?? 3)
            case "long-form":
                guard speech?.model == .transcribe else {
                    throw JimakuError("--segmentation long-form には --engine speechcpp を指定する．")
                }
                recordingPlan = .longForm
            default:
                throw JimakuError("--segmentation には live，fixed または long-form を指定する．")
            }
            enableVad = false
        }
        if segmentation != "fixed", window != nil || context != nil {
            throw JimakuError("--window と --context は --segmentation fixed 専用です．")
        }
        if speech?.model == .transcribe, segmentation != "long-form" {
            throw JimakuError("Nemotron Transcribe は reprocess --segmentation long-form 専用です．")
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
        if machineReadable {
            guard !json else { throw JimakuError("--machine-readable と --json は同時に指定できない．") }
            guard !timing else { throw JimakuError("--machine-readable と --timing は同時に指定できない．") }
            guard !checkAudio else { throw JimakuError("--machine-readable と --check-audio は同時に指定できない．") }
        }
        if source == "auto", !targetSpecified {
            target = "auto"
        } else if source != "auto", source == target {
            target = nil
        }
        automaticReplay = defaults != nil && segmentation == nil && !wholeFile && !engineSpecified
            && speechName == nil && speechDevice == nil && streaming == nil && keywords == nil
            && draftModel == nil && draftsOverride != true && enableVad && !translateFinalOnly
            && cohereTranscriptMode == nil
        if linkedVoice {
            guard speak, source == "ja", target == "en", voiceAudio == nil, voiceText == nil else {
                throw JimakuError("--tts-profile は --speak --from ja --to en 専用です．参照ファイルとの併用はできない．")
            }
            reference = .linked
        } else if voiceAudio != nil || voiceText != nil {
            guard speak, source == "ja", target == "en", let voiceAudio, let voiceText else {
                throw JimakuError("--voice-reference WAV と --voice-transcript FILE には --speak --from ja --to en を指定する．")
            }
            reference = .files(audio: voiceAudio, transcript: voiceText)
        }
        if speak {
            guard target != nil, defaults == nil, !machineReadable, !checkAudio else {
                throw JimakuError("--speak にはライブまたはファイル入力と翻訳先が必要です．機械可読モードでは使用できない．")
            }
            guard speechWAV == nil || (file != nil && speechOutput == nil && !interruptSpeech) else {
                throw JimakuError("--speech-wav は --file 専用です．デバイス出力・割り込みとは併用できない．")
            }
            guard benchmark == nil || (speechOutput == nil && !interruptSpeech) else {
                throw JimakuError("--benchmark は音声デバイス出力・割り込みとは併用できない．")
            }
            // Do not carry draft translation commitments into spoken output.
            translateFinalOnly = true
        } else if speechOutput != nil || speechWAV != nil || interruptSpeech {
            throw JimakuError("音声出力の指定には --speak が必要です．")
        }
    }

    var showsLiveSpeakers: Bool {
        speakers && !headless && !machineReadable && reprocessOf == nil
    }

    func liveVoiceMode(in state: URL) -> LiveVoiceMode? {
        guard showsLiveSpeakers, !skipProfile else { return nil }
        let files = FileManager.default
        if files.fileExists(atPath: state.appendingPathComponent("voice-profile.json").path) {
            return .registered
        }
        // Speaker-only installs still work without the optional ECAPA model.
        let model = state.appendingPathComponent("models/ecapa-voxceleb/model.safetensors")
        return files.isReadableFile(atPath: model.path) ? .anonymous : nil
    }

    var enableDrafts: Bool {
        draftsOverride ?? (!headless || benchmark == .realtime)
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
        // Restrict recordings, journals and diagnostics from creation, including child workers.
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "live" { arguments.removeFirst() }

        if arguments == ["--help"] || arguments == ["-h"] {
            print("""
            Live captions and two-way English–Japanese translation for macOS

            jimaku live [--mic] [--from auto|en|ja] [--to auto|en|ja|off] [--no-vad]
                   [--engine whispercpp|cohere|speechcpp] [--draft-model MODEL] [--file PATH]
                   [--speech-model MODEL] [--speech-device auto|cpu|gpu]
                   [--speech-stream|--no-speech-stream] [--speech-keywords FILE]
                   [--cohere-transcript-mode verbatim|clean]
                   [--headless] [--drafts] [--no-drafts] [--low-power]
                   [--json] [--timing] [--check-audio] [--translate-final-only]
                   [--benchmark realtime|offline]
                   [--speak [--speech-output UID | --speech-wav NEW_DIRECTORY] [--speech-interrupt]]
                   [--tts-profile | --voice-reference WAV --voice-transcript TEXT_FILE]
                   [--speakers [--no-profile]] [--machine-readable] [--save [DIRECTORY] [--record]]
                   [--auto-reprocess [--no-profile]]
            jimaku record [DIRECTORY] [--mic | --file AUDIO] [--no-reprocess] [--speakers] [--no-profile]
            jimaku audio inputs | outputs | check [--mic]
            jimaku voice tts register --file WAV --transcript TEXT_FILE | status | forget
            jimaku voice register [--file AUDIO] | status | forget
            jimaku duplex --help
            jimaku session recover DIRECTORY [--copy-to NEW_DIRECTORY] [--json | --machine-readable]
            jimaku session reprocess DIRECTORY [--engine whispercpp|cohere|speechcpp] [--from auto|en|ja]
                   [--to auto|en|ja|off] [--speakers|--no-speakers] [--no-profile] [--json] [--timing]
                   [--machine-readable] [--whole-file] [--cohere-transcript-mode verbatim|clean]
                   [--segmentation live|fixed|long-form] [--window SECONDS] [--context SECONDS]

            Japanese final captions use rule-based cleanup. Use --no-cleanup or --dictionary FILE.
            Use --engine cohere --draft-model nano for Nano drafts.
            Cohere transcript mode defaults to verbatim.
            Drafts are enabled in the overlay and require --drafts with --headless.
            Reprocess selects a local method automatically. Use --segmentation live for the original pipeline.
            Whole-file reprocessing requires Cohere with translation and drafts disabled.
            """)
            return
        }
        do {
            if arguments == ["--list-output-devices"] || arguments == ["--list-input-devices"] {
                let devices = try arguments[0] == "--list-input-devices" ? SpeechDevice.inputs() : SpeechDevice.outputs()
                var result = try JSONEncoder().encode(devices)
                result.append(10)
                try FileHandle.standardOutput.write(contentsOf: result)
                return
            }
            if arguments == ["record", "--help"] || arguments == ["record", "-h"] {
                print("""
                jimaku record [DIRECTORY] [--mic | --file AUDIO] [--from auto|en|ja] [--to auto|en|ja|off]
                              [--no-reprocess] [--no-profile] [--speakers | --no-speakers]
                              [--no-cleanup | --dictionary FILE]
                Save audio and captions, then reprocess once unless --no-reprocess is set.
                Default input is system audio, translation off. Use Ctrl+C to stop each step.
                """)
                return
            }
            if arguments.first == "review-cleanup" {
                try CleanupReview.run(Array(arguments.dropFirst()))
                return
            }
            if arguments.first == "voice" {
                let args = Array(arguments.dropFirst())
                Task { @MainActor in
                    do {
                        try await VoiceProfileWorker.command(args, state: RuntimePaths.resolveStateDirectory())
                        exit(0)
                    } catch {
                        printError(error.localizedDescription)
                        exit(1)
                    }
                }
                dispatchMain()
            }
            if arguments.first == "duplex" {
                if arguments == ["duplex", "--help"] || arguments == ["duplex", "-h"] {
                    print(DuplexOptions.help)
                    return
                }
                let runner = try DuplexRun(DuplexOptions(Array(arguments.dropFirst())))
                Task { @MainActor in exit(await runner.run()) }
                dispatchMain()
            }
            if arguments.first == "recover" {
                if arguments == ["recover", "--help"] || arguments == ["recover", "-h"] {
                    print("""
                    Usage: jimaku session recover DIRECTORY [--copy-to NEW_DIRECTORY] [--json | --machine-readable]
                    Close an interrupted saved session. Stop recording first.
                    --copy-to keeps the original untouched and is required for older sessions.
                    Omitting it updates the interrupted session in place.
                    --json prints the recovery summary. --machine-readable emits status events.
                    """)
                    return
                }
                var directoryArgument: String?
                var jsonOutput = false
                var machineReadable = false
                var destination: URL?
                var remaining = arguments.dropFirst().makeIterator()
                while let argument = remaining.next() {
                    switch argument {
                    case "--copy-to":
                        guard destination == nil, let path = remaining.next(), !path.isEmpty, !path.hasPrefix("-") else {
                            throw JimakuError("--copy-to には未作成の復旧先を1つ指定してください．")
                        }
                        destination = URL(fileURLWithPath: path, isDirectory: true)
                    case "--json":
                        jsonOutput = true
                    case "--machine-readable":
                        machineReadable = true
                    default:
                        guard !argument.hasPrefix("-"), directoryArgument == nil else {
                            throw JimakuError("Usage: jimaku session recover DIRECTORY [--copy-to NEW_DIRECTORY] [--json | --machine-readable]")
                        }
                        directoryArgument = argument
                    }
                }
                guard !(jsonOutput && machineReadable) else {
                    throw JimakuError("--machine-readable と --json は同時に指定できない．")
                }
                guard let directoryArgument, !directoryArgument.isEmpty else {
                    throw JimakuError("Specify the saved session directory.")
                }
                let directory = URL(fileURLWithPath: directoryArgument, isDirectory: true)
                let reporter = machineReadable ? MachineReadableReporter() : nil
                reporter?.state("starting")
                do {
                    let recovered = try SessionStorage.recover(in: directory, copyTo: destination, machineReadable: machineReadable) {
                        reporter?.sessionOpened($0)
                    }
                    if let reporter {
                        reporter.end(recovered.endSummary)
                    } else if jsonOutput {
                        var line = try JSONEncoder().encode(recovered)
                        line.append(10)
                        try FileHandle.standardOutput.write(contentsOf: line)
                    } else {
                        let seconds = String(format: "%.2f", recovered.end)
                        print("\((destination ?? directory).path) を復旧しました（\(seconds) 秒，発話 \(recovered.utterances) 件）．")
                        if recovered.truncatedBytes > 0 {
                            print("書きかけの末尾 \(recovered.truncatedBytes) バイトを events.partial-* に保存しました．")
                        }
                    }
                    return
                } catch {
                    if let reporter {
                        let reason = (error as? JimakuError)?.failureReason ?? "storage_failure"
                        reporter.end(status: "failed", reason: reason)
                        exit(1)
                    }
                    throw error
                }
            }
            var options: LiveOptions
            if arguments.first == "reprocess" {
                guard arguments.count >= 2, !arguments[1].hasPrefix("--") else {
                    throw JimakuError("Specify the saved session directory.")
                }
                let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
                options = try LiveOptions.reprocessing(
                    directory: directory, arguments: Array(arguments.dropFirst(2)), state: RuntimePaths.resolveStateDirectory()
                )
            } else {
                options = try LiveOptions(arguments)
            }
            guard !options.record || options.save != nil,
                  !options.checkAudio || options.save == nil else {
                throw JimakuError("--record requires --save, which cannot be used with --check-audio.")
            }
            guard !options.machineReadable || options.save != nil else {
                throw JimakuError("--machine-readable requires --save.")
            }
            // Only the status-only protocol may write into local-minutes storage.
            if !options.machineReadable, let destination = options.save {
                switch destination {
                case .directory(let directory), .automatic(let directory):
                    try SessionStorage.requireOrdinarySession(directory)
                }
            }
            let state = RuntimePaths.resolveStateDirectory()
            let application = options.headless ? nil : NSApplication.shared
            application?.setActivationPolicy(.accessory)
            weak var runnerRef: LiveSession?
            let overlay: CaptionOverlay? = options.headless ? nil : CaptionOverlay(
                stateDirectory: state,
                expectsTranslation: options.target != nil,
                showsSpeakers: options.showsLiveSpeakers,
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
            if arguments.contains("--machine-readable") {
                MachineReadableReporter().end(status: "failed", reason: "invalid_arguments")
            } else {
                printError(error.localizedDescription)
            }
            exit(1)
        }
    }
}

func printError(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data(("jimaku: " + message + "\n").utf8))
}

@MainActor
private final class LiveSession {
    private let options: LiveOptions
    private let stateDirectory: URL
    private let overlay: CaptionOverlay?
    private var input: (any AudioInput)?
    private var interrupted = false
    private var userQuit = false
    private var shutdown = false
    private var closedRecording: URL?
    private var replay: LiveSession?
    private var signals: [DispatchSourceSignal] = []
    private var asrWorker: ASRWorkerRecognizer?
    private var mlx: MLXTranslator?
    private var wholeFileAudio: WholeFileAudio?
    private var diagnostics: BackendDiagnostics?
    private var benchmark: Benchmark?
    private var speechQueue: SpeechQueue?
    private let machineReporter: MachineReadableReporter?

    init(options: LiveOptions, stateDirectory: URL, overlay: CaptionOverlay?) {
        self.options = options
        self.stateDirectory = stateDirectory
        self.overlay = overlay
        machineReporter = options.machineReadable ? MachineReadableReporter() : nil
    }

    private func diagnostic(_ message: String) {
        if let diagnostics {
            diagnostics.write(message)
        } else if !options.machineReadable {
            printError(message)
        }
    }

    private func failureReason(for error: Error) -> String {
        (error as? JimakuError)?.failureReason ?? "processing_failure"
    }

    private func finishStorage(
        _ storage: SessionStorage?, status: String, reason: String? = nil, message: String? = nil
    ) throws {
        guard let storage else {
            if machineReporter != nil {
                machineReporter?.end(status: status, reason: reason ?? (status == "stopped" ? "user_stop" : "processing_failure"))
            }
            return
        }
        do {
            let summary = try storage.finish(status: status, reason: reason, message: message)
            machineReporter?.end(summary)
            if options.autoReprocess, status != "failed", summary.end > 0 {
                closedRecording = storage.directory
            }
        } catch {
            machineReporter?.end(status: "failed", reason: "storage_failure")
            throw error
        }
    }

    func requestStop() {
        if let replay { replay.requestStop(); return }
        if interrupted { exit(0) }
        userQuit = true
        interrupted = true
        speechQueue?.stop()
        input?.stop()
        if input == nil || options.recordingPlan != nil {
            if let worker = mlx { Task { await worker.stop() } }
            if let asr = asrWorker { Task { await asr.stop() } }
        }
    }

    func run() async -> Int32 {
        installSignals()
        machineReporter?.state("starting")
        let status: Int32
        do {
            if options.checkAudio {
                try await checkAudio()
            } else {
                try await stream()
            }
            status = 0
        } catch {
            if !interrupted { diagnostic(error.localizedDescription) }
            status = userQuit ? 0 : (interrupted ? 130 : 1)
            if status != 0 {
                machineReporter?.end(status: "failed", reason: failureReason(for: error))
            }
        }
        input?.stop()
        await stopModels()
        diagnostics?.close()
        signals.forEach { $0.cancel() }
        defer { overlay?.close() }
        guard status == 0, !shutdown, let closedRecording else { return status }
        return await reprocessAfterRecording(closedRecording)
    }

    private func reprocessAfterRecording(_ directory: URL) async -> Int32 {
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious, thermal != .critical else {
            printError("高温のため録音だけを保存しました．冷却後に jimaku session reprocess で再処理できます．")
            return 1
        }
        do {
            var args: [String] = []
            if options.skipProfile { args.append("--no-profile") }
            if options.disableSpeakers { args.append("--no-speakers") }
            if options.lowPower { args.append("--low-power") }
            var next = try LiveOptions.reprocessing(directory: directory, arguments: args, state: stateDirectory)
            next.cleanup = options.cleanup
            next.saveOnly = true
            next.cohereTranscriptMode = next.engine == .cohere || next.speech?.model.isCohere == true
                ? options.cohereTranscriptMode : nil
            overlay?.status("録音を保存しました．再文字起こし中（終了で中止）")
            printError("録音を保存しました．再処理を開始します．中止は Ctrl+C．")
            let child = LiveSession(options: next, stateDirectory: stateDirectory, overlay: nil)
            replay = child
            defer { replay = nil }
            let status = await child.run()
            if status != 0 || child.interrupted {
                printError("再処理は完了していません．元の録音と字幕は保存済みです．")
                return status == 0 ? 130 : status
            }
            printError("再処理が完了しました．")
            return 0
        } catch {
            printError("録音は保存済みです．再処理を開始できませんでした．\(error.localizedDescription)")
            return 1
        }
    }

    private func stopModels() async {
        if let asr = asrWorker { await asr.stop() }
        if let mlx { await mlx.stop() }
        asrWorker = nil
        mlx = nil
    }

    private var alignedReplay: Bool {
        options.recordingPlan != nil || (options.wholeFile && options.speakers && options.source == "auto"
            && ProcessInfo.processInfo.environment["JIMAKU_ANDROID_BILINGUAL"] == "1")
    }

    private func matchProfile(storage: SessionStorage, audio: URL) async throws {
        // Fixed and long-form passes have already populated the voice timeline.
        if !alignedReplay {
            let analysis = SpeakerAnalysis(state: stateDirectory, storage: storage, diagnostics: diagnostics, offlineMode: true)
            do {
                let reader = try FileAudio(url: audio, realtime: false)
                input = reader
                defer { reader.stop() }
                for try await packet in reader.samples {
                    if interrupted { break }
                    await analysis.append(packet.samples, offline: true)
                }
            } catch {
                diagnostic("話者分離用の録音を最後まで読み込めなかった．")
                storage.voiceTimeline?.unavailable = true
            }
            try await analysis.finish()
        }
        guard !interrupted, let timeline = storage.voiceTimeline else { return }
        let matches: [SpeakerTurn]
        do {
            matches = try await timeline.match(audio: audio, state: stateDirectory, interrupted: { self.interrupted })
        } catch {
            if let hint = error as? JimakuError { diagnostic(hint.message) }
            diagnostic("自分の声を照合できなかったため，匿名の話者番号を保持します．")
            try storage.append(SessionEvent(kind: "speaker_match", status: "unavailable"))
            return
        }
        if interrupted { return }
        for turn in matches {
            try storage.append(SessionEvent(kind: "speaker_match", start: turn.start, end: turn.end,
                                            turns: [turn], status: "self"))
        }
        try storage.append(SessionEvent(kind: "speaker_match", status: timeline.unavailable ? "partial" : "complete"))
    }

    private func installSignals() {
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let watcher = DispatchSource.makeSignalSource(signal: number, queue: .main)
            watcher.setEventHandler { [weak self] in
                guard let self else { return }
                if self.interrupted { exit(130) }
                self.shutdown = number != SIGINT
                self.interrupted = true
                self.speechQueue?.stop()
                self.input?.stop()
                self.wholeFileAudio?.stopSegmentation()
                if self.input == nil || self.options.recordingPlan != nil {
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
            source = try FileAudio(url: file, realtime: options.reprocessOf == nil && options.benchmark != .offline)
        } else if options.mic {
            source = try MicrophoneAudio()
        } else {
            source = try SystemAudio(excludePlayback: options.speak)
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
                segmentation: options.wholeFile ? "whole-file" : options.recordingPlan?.name,
                speech: options.speech, plan: options.recordingPlan,
                transcriptMode: options.cohereTranscriptMode, replayReason: options.replayReason
            )
        }
        if options.matchProfile { storage?.voiceTimeline = VoiceTimeline() }
        diagnostics = BackendDiagnostics(sessionDirectory: storage?.directory, machineReadable: options.machineReadable)
        if let storage {
            machineReporter?.sessionOpened(storage.id)
            if let reason = options.replayReason {
                let method = options.recordingPlan?.name ?? "live"
                diagnostic("再処理の自動選択 \(options.engine.displayName) / \(method) (\(reason))")
            }
            diagnostic("Session: \(storage.directory.path)")
        }
        do {
            try await stream(storage: storage)
            if options.matchProfile, !interrupted, let storage, let audio = options.file {
                await stopModels()
                try await matchProfile(storage: storage, audio: audio)
            }
        } catch {
            try finishStorage(
                storage,
                status: "failed",
                reason: failureReason(for: error),
                message: error.localizedDescription
            )
            throw error
        }
        try finishStorage(storage, status: interrupted ? "stopped" : "complete")
    }

    private func stream(storage: SessionStorage?) async throws {
        let state = stateDirectory
        let models = state.appendingPathComponent("models")
        defer {
            speechQueue?.stop()
            speechQueue = nil
        }
        if options.speak {
            let queue = SpeechQueue(interrupt: options.interruptSpeech, report: { [weak self] measurement in
                self?.benchmark?.synthesized(measurement)
                if self?.options.timing == true {
                    let first = Int(measurement.firstChunkMs.rounded())
                    let total = Int(measurement.synthesisMs.rounded())
                    self?.diagnostic("[timing] synthesis block=\(measurement.block) first_ms=\(first) total_ms=\(total)")
                }
            }, cancelled: { [weak self] block in
                if self?.options.timing == true {
                    self?.diagnostic("[timing] speech interrupted block=\(block)")
                }
            }, fail: { [weak self] in self?.input?.stop() })
            speechQueue = queue
            let sources = [CaptionLanguage.english, .japanese].filter { language in
                options.source == language.rawValue || (options.source == "auto" &&
                    (options.speech?.model.japaneseOnly != true || language == .japanese))
            }
            let targets = Set(sources.compactMap { options.targetLanguage(for: $0) })
            do {
                try await queue.prepare(state: state, languages: targets, device: options.speechOutput,
                                        wav: options.speechWAV, benchmark: options.benchmark != nil,
                                        reference: options.reference,
                                        errorOutput: diagnostics?.processStandardError ?? .standardError)
            } catch {
                if interrupted { return }
                throw error
            }
            if interrupted { return }
        }
        if options.wholeFile || options.recordingPlan != nil {
            wholeFileAudio = try WholeFileAudio(
                state: state, models: models, useSilero: options.wholeFile,
                errorOutput: diagnostics?.processStandardError ?? .standardError
            )
        }
        defer {
            wholeFileAudio?.close()
            wholeFileAudio = nil
        }
        overlay?.status(options.target != nil ? "音声認識・翻訳モデルを準備中" : "音声認識モデルを準備中")

        // Launch translator subprocess concurrently with ASR engine loading.
        if options.target != nil {
            do {
                mlx = try MLXTranslator(
                    state: state, models: models,
                    errorOutput: diagnostics?.processStandardError ?? .standardError
                )
            } catch {
                throw JimakuError(error.localizedDescription, failureReason: "translator_unavailable")
            }
        }

        let draftModel = options.engine != .whispercpp && !options.enableDrafts ? nil : options.draftModel
        let recognizer: ASRWorkerRecognizer
        do {
            recognizer = try ASRWorkerRecognizer(
                engine: options.engine,
                state: state,
                models: models,
                language: options.source,
                enableVad: options.enableVad,
                draftModel: draftModel,
                cohereTranscriptMode: options.cohereTranscriptMode ?? .verbatim,
                speech: options.speech,
                errorOutput: diagnostics?.processStandardError ?? .standardError
            )
            asrWorker = recognizer
            try await recognizer.waitUntilReady()
        } catch {
            if interrupted { return }
            throw JimakuError(error.localizedDescription, failureReason: "asr_worker_unavailable")
        }
        guard !interrupted else { return }
        if let worker = mlx {
            overlay?.status("翻訳モデルの準備完了を待っています")
            do {
                try await worker.waitUntilReady()
            } catch {
                if interrupted { return }
                throw error
            }
        }
        guard !interrupted else { return }

        let timingHandler: (@Sendable (CaptionTiming) -> Void)?
        if options.timing {
            let cohere = options.engine == .cohere
            let speech = options.speech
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
                } else if let speech, timing.kind == .recognition {
                    let model: SpeechModel = timing.stage == .draft && draftModel == "nano" ? .nano : speech.model
                    message += " model=\(model.rawValue)"
                }
                try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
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
        let emitTranslationPartials = !options.headless || options.json || options.benchmark == .realtime
        let translationSettings = CaptionTranslationSettings(
            translateDrafts: !options.translateFinalOnly, joinForcedTranslations: options.speak
        )
        // Keep context on both sides of a closure. Even a long quiet run can be
        // inside a word. Timed backends assign each token to the owning span.
        let incremental = options.speech?.streaming == true
        let hasAlignedContinuations = options.engine == .cohere || (options.engine == .speechcpp && !incremental)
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
                completeForcedBoundaries: hasAlignedContinuations,
                incrementalRecognition: incremental,
                translationSettings: translationSettings, onTiming: timingHandler
            )
        } else {
            session = CaptionSession(
                detecting: detectingRecognizer, translators: translators,
                detectEachUtterance: options.wholeFile && ProcessInfo.processInfo.environment["JIMAKU_ANDROID_BILINGUAL"] == "1",
                emitTranslationPartials: emitTranslationPartials,
                enableDrafts: options.enableDrafts,
                previewForcedContinuations: hasAlignedContinuations,
                completeForcedBoundaries: hasAlignedContinuations,
                incrementalRecognition: incremental,
                translationSettings: translationSettings, onTiming: timingHandler
            )
        }
        let speakers: SpeakerAnalysis?
        if options.speakers, !options.matchProfile || alignedReplay, options.recordingPlan != .longForm {
            let update: ((LiveSpeakerUpdate) -> Void)?
            if options.showsLiveSpeakers, let overlay {
                update = { overlay.updateSpeakers($0) }
            } else {
                update = nil
            }
            speakers = SpeakerAnalysis(
                state: state, storage: storage, diagnostics: diagnostics,
                offlineMode: options.reprocessOf != nil, onLiveUpdate: update,
                voiceMode: options.liveVoiceMode(in: state)
            )
        } else {
            speakers = nil
        }
        var children: [pid_t] = []
        if options.benchmark != nil {
            children = await recognizer.processIDs
            if let mlx { children.append(await mlx.processID) }
            children.append(contentsOf: speechQueue?.processIDs ?? [])
        }
        let source: any AudioInput
        do {
            source = try startInput()
        } catch {
            throw JimakuError(error.localizedDescription, failureReason: "input_unavailable")
        }
        if let mode = options.benchmark, let file = source as? FileAudio {
            benchmark = Benchmark(mode: mode, start: file.started, children: children)
        }
        machineReporter?.state("running")
        if let wholeFileAudio {
            do {
                try await processWholeFile(
                    wholeFileAudio, source: source, session: session, storage: storage, speakers: speakers,
                    recognizer: recognizer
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
        diagnostic("字幕を開始した．停止は Ctrl+C またはメニューバーの「終了」．")
        var receivedAudio = false
        var receivedSignal = false
        var checkingInput = true
        let checkAudioCmd = options.mic ? "jimaku audio check --mic" : "jimaku audio check"
        let startupCheck = Task { @MainActor in
            try await Task.sleep(for: .seconds(5))
            checkingInput = false
            guard !interrupted, !receivedSignal else { return }
            let message = receivedAudio ? "無音データを受信しています" : "音声データが届いていません"
            overlay?.status(message)
            diagnostic("\(message)．\(checkAudioCmd) で取得状況を確認できる．")
        }
        let feed = Task { @MainActor in
            do {
                for try await packet in source.samples {
                    let samples = packet.samples
                    if let storage, let gap = packet.missingSeconds {
                        try storage.append(SessionEvent(
                            kind: "input_gap", start: storage.duration, missingSeconds: gap,
                            startSample: storage.samples, reason: "capture_loss"
                        ))
                    }
                    if checkingInput, !samples.isEmpty {
                        receivedAudio = true
                        receivedSignal = receivedSignal || samples.contains { $0.isFinite && $0 != 0 }
                    }
                    try storage?.append(samples)
                    benchmark?.append(samples: samples.count)
                    if options.reprocessOf != nil || options.benchmark == .offline {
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
            try await speechQueue?.finish()
            if let benchmark, !interrupted {
                try benchmark.finish(submittedSamples: await recognizer.submittedSamples)
            }
        } catch {
            source.stop()
            feed.cancel()
            _ = await feed.result
            try await speakers?.finish(interrupted: true)
            throw error
        }
        try await speakers?.finish(interrupted: interrupted)
    }

    private func processWholeFile(
        _ audio: WholeFileAudio, source: any AudioInput, session: CaptionSession,
        storage: SessionStorage?, speakers: SpeakerAnalysis?, recognizer: ASRWorkerRecognizer
    ) async throws {
        defer { source.stop() }
        diagnostic("録音全体を読み込み，発話区間を確定する．")
        for try await packet in source.samples {
            try audio.append(packet.samples)
            try storage?.append(packet.samples)
            await speakers?.append(packet.samples, offline: true)
        }
        guard !interrupted else { return }
        let started = ContinuousClock.now
        if alignedReplay, let storage {
            let plan = options.recordingPlan
            // Flush the right context before assigning words in the final window.
            try await speakers?.finish()
            let pass = try RecordingPass(
                audio: audio, recognizer: recognizer, storage: storage, plan: plan,
                speakers: plan == .longForm && options.speakers, turns: speakers?.recordingTurns ?? []
            )
            let encoder = JSONEncoder()
            do {
                try await pass.run(interrupted: { self.interrupted }) { raw in
                    let caption = raw.cleaned(using: self.options.cleanup, language: CaptionLanguage(rawValue: self.options.source))
                    try storage.append(caption)
                    if options.machineReadable || options.saveOnly { return }
                    if options.json {
                        var row = try encoder.encode(caption)
                        row.append(10)
                        try FileHandle.standardOutput.write(contentsOf: row)
                    } else {
                        if !caption.displaySource.isEmpty { print(caption.displaySource) }
                    }
                }
            } catch {
                if interrupted { return }
                throw error
            }
            if options.timing {
                diagnostic("[timing] segmentation \(plan?.name ?? "whole-file") elapsed=\(started.duration(to: .now))")
            }
            return
        }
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
            diagnostic("[timing] segmentation whole-file utterances=\(utterances.count) elapsed=\(milliseconds)ms")
        }

        // The utterance producer and caption consumer advance together, as in causal replay.
        let feed = Task { @MainActor in
            do {
                for (index, span) in utterances.enumerated() {
                    guard !Task.isCancelled, !interrupted else {
                        // Finish at the last submitted span, leaving the suffix unprocessed.
                        await session.finish()
                        return
                    }
                    let samples = try audio.samples(in: span)
                    await session.appendFinalUtterance(samples, block: index + 1, start: span.lowerBound)
                }
                await session.finish(inputEnd: audio.totalSamples)
            } catch {
                await session.finish()
                throw error
            }
        }
        do {
            try await deliver(session, fixedLanguage: CaptionLanguage(rawValue: options.source), translators: [:], storage: storage, encoder: JSONEncoder())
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
            case .caption(let raw):
                let caption = raw.cleaned(using: options.cleanup, language: fixedLanguage)
                let expectsTranslation = (fixedLanguage ?? caption.sourceLanguage)
                    .map { translators[$0] != nil } ?? false
                overlay?.update(caption, expectsTranslation: expectsTranslation)
                try storage?.append(caption)
                if let speechQueue {
                    let language = (fixedLanguage ?? caption.sourceLanguage).flatMap { options.targetLanguage(for: $0) }
                    try speechQueue.receive(caption, target: language)
                }
                if let benchmark {
                    try benchmark.emit(raw)
                } else if options.machineReadable || options.saveOnly {
                    break
                } else if options.json {
                    var json = try encoder.encode(caption)
                    json.append(10)
                    try FileHandle.standardOutput.write(contentsOf: json)
                } else if options.headless && caption.stage == .final &&
                    (!expectsTranslation || caption.translation != nil) {
                    let text = caption.translation ?? caption.displaySource
                    if !text.isEmpty {
                        print(text)
                    }
                }
            case .asrCoverage(let coverage):
                let rate = Double(AudioWindows.sampleRate)
                try storage?.append(SessionEvent(
                    kind: "asr_coverage",
                    start: Double(coverage.startSample) / rate,
                    end: Double(coverage.endSample) / rate,
                    startSample: coverage.startSample,
                    endSample: coverage.endSample
                ))
            case .inputUnprocessed(let unprocessed):
                let rate = Double(AudioWindows.sampleRate)
                benchmark?.skipped(unprocessed.endSample - unprocessed.startSample)
                try storage?.append(SessionEvent(
                    kind: "input_unprocessed",
                    start: Double(unprocessed.startSample) / rate,
                    end: Double(unprocessed.endSample) / rate,
                    startSample: unprocessed.startSample,
                    endSample: unprocessed.endSample,
                    reason: unprocessed.reason.rawValue
                ))
            case .failure(let failure):
                throw JimakuError(failure.message, failureReason: failure.reason.rawValue)
            }
        }
    }
}
