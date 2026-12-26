import Foundation
import JimakuCore

enum ASREngine: String {
    case whispercpp
    case cohere
    case speechcpp

    var displayName: String {
        switch self {
        case .whispercpp: "whisper.cpp"
        case .cohere: "Cohere"
        case .speechcpp: "speech.cpp"
        }
    }
}

enum SpeechModel: String, CaseIterable {
    case cohere = "cohere-transcribe-2.0"
    case nano = "cohere-transcribe-2.0-nano"
    case haas = "haas-ja-v1.5"
    case nemotron = "nemotron-3.5-asr-streaming-0.6b"
    case transcribe = "nemotron-3.5-transcribe"
    case kanaria = "kanaria-v1.0"

    var japaneseOnly: Bool { self == .kanaria || self == .haas }
    var isCohere: Bool { self == .cohere || self == .nano }
}

struct SpeechOptions {
    let model: SpeechModel
    let device: String
    var streaming = false
    var keywords = Data()

    func process(
        state: URL, language: String, mode: CohereTranscriptMode, nano: Bool = false
    ) throws -> Process {
        let selected: SpeechModel = nano ? .nano : model
        let directory = state.appendingPathComponent("speech/0.20.1")
        let worker = directory.appendingPathComponent("jimaku-speech-worker")
        let weights = directory.appendingPathComponent(selected.rawValue + ".gguf")
        guard FileManager.default.isExecutableFile(atPath: worker.path),
              FileManager.default.isReadableFile(atPath: weights.path) else {
            throw JimakuError("speech.cpp の準備が必要です．./jimaku setup-speech \(selected.rawValue) を実行する．")
        }
        let child = Process()
        child.executableURL = worker
        var args = ["--model", weights.path, "--language", selected.japaneseOnly ? "ja" : language, "--device", device]
        if selected.isCohere { args += ["--transcript-mode", mode.rawValue] }
        if streaming { args += ["--stream", selected == .haas ? "haas" : "nemotron"] }
        if selected == .transcribe { args += ["--long-form", "true"] }
        child.arguments = args
        return child
    }
}

/// Count only audio actually sent. CaptionSession can coalesce queued drafts.
struct StreamCursor {
    private var active: (block: Int, start: Int, count: Int)?
    private(set) var sentSamples = 0

    mutating func advance(_ window: AudioWindow) throws -> Int {
        let offset = active?.count ?? 0
        if let active, active.block != window.block || active.start != window.audioStart {
            throw JimakuError("認識中の音声区間が変わった．")
        }
        guard !window.hasBoundaryContext && window.samples.count >= offset &&
                (window.stage == .final || window.samples.count > offset) else {
            throw JimakuError("逐次認識の音声が前の位置に戻った．")
        }
        active = window.stage == .final ? nil : (window.block, window.audioStart, window.samples.count)
        sentSamples += window.samples.count - offset
        return offset
    }
}

enum CohereTranscriptMode: String {
    case verbatim
    case clean
}

actor ASRWorkerRecognizer: ContextualSpeechRecognizer, ForcedBoundarySpeechRecognizer, LanguageDetectionResetting {
    private struct Event: Decodable {
        let type: String
        let vad_loaded: Bool?
        let raw_text: String?
        let job_id: UInt32?
        let language: String?
        let continuation_text: String?
        let continuation_end_ms: Int?
        let pieces: [RecordingPiece]?
        let untrimmed: String?
    }

    private final class Connection {
        let name: String
        let process: Process
        let input: FileHandle
        var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator

        init(_ process: Process, name: String, errorOutput: FileHandle) throws {
            let requests = Pipe()
            let replies = Pipe()
            process.standardInput = requests
            process.standardOutput = replies
            process.standardError = errorOutput
            try process.run()
            self.name = name
            self.process = process
            input = requests.fileHandleForWriting
            lines = replies.fileHandleForReading.bytes.lines.makeAsyncIterator()
        }

        func stop() {
            var sentinel = Data(capacity: 24)
            sentinel.append(contentsOf: [0x4F, 0x50, 0x41, 0x53]) // "OPAS"
            sentinel.append(Data(count: 20))
            try? input.write(contentsOf: sentinel)
            try? input.close()
            if process.isRunning { process.terminate() }
        }
    }

    private static let flagDraft: UInt32 = 1 << 0
    private static let flagBoundaryContext: UInt32 = 1 << 1
    private static let flagUseVad: UInt32 = 1 << 2
    private static let flagRedetectLanguage: UInt32 = 1 << 3
    private static let flagCohereJapanese: UInt32 = 1 << 4
    private static let flagCohereEnglish: UInt32 = 1 << 5
    private static let flagCompleteForcedBoundary: UInt32 = 1 << 6
    private static let flagRecording: UInt32 = 1 << 7
    private static let flagSpeakers: UInt32 = 1 << 8
    private static let maxPromptBytes = 4096

    private let primary: Connection
    private let nano: Connection?
    private let shareDetectedLanguage: Bool
    private let speechCPP: Bool
    private let incremental: Bool
    private let keywords: Data
    private var streamCursor = StreamCursor()
    private(set) var submittedSamples = 0
    private var nextJobID: UInt32 = 1
    private var useVad: Bool
    private var redetectLanguage = false
    private var detectedLanguage: CaptionLanguage?
    private var stopped = false

    var processIDs: [pid_t] {
        [primary.process.processIdentifier, nano?.process.processIdentifier].compactMap { $0 }
    }

    static func defaultModelURL(in models: URL) -> URL {
        models.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    }

    static func defaultVadModelURL(in models: URL) -> URL? {
        for name in ["ggml-silero-v6.2.0.bin", "ggml-silero-v5.1.2.bin", "silero-vad.bin"] {
            let candidate = models.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static func resolveDraftModelURL(_ specification: String, in models: URL) throws -> URL {
        let direct = URL(fileURLWithPath: specification)
        var directIsDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &directIsDirectory),
           !directIsDirectory.boolValue {
            return direct
        }
        guard !specification.contains("/") else {
            throw JimakuError("ドラフトモデルが見つからない: \(specification)")
        }
        let filename: String
        switch specification {
        case "tiny", "tiny-q5_1": filename = "ggml-tiny-q5_1.bin"
        case "base", "base-q5_1": filename = "ggml-base-q5_1.bin"
        case "small", "small-q5_1": filename = "ggml-small-q5_1.bin"
        default:
            guard specification.hasSuffix(".bin") else {
                throw JimakuError("ドラフトモデル名は tiny・base・small，または .bin ファイル名・パスを指定する．")
            }
            filename = specification
        }
        let candidate = models.appendingPathComponent(filename)
        var candidateIsDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &candidateIsDirectory),
              !candidateIsDirectory.boolValue else {
            let remedy = filename == "ggml-base-q5_1.bin"
                ? "./jimaku setup を実行する．"
                : "対応するモデルファイルを配置するか，モデルファイルへのパスを指定する．"
            throw JimakuError("ドラフトモデル \(filename) が \(models.path) に見つからない．\(remedy)")
        }
        return candidate
    }

    static func resolveExecutable(state: URL) -> URL? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jimaku-whisper-worker"),
            state.appendingPathComponent("jimaku.app/Contents/Helpers/jimaku-whisper-worker"),
            state.appendingPathComponent("jimaku-whisper-worker"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func whisperProcess(
        state: URL, models: URL, language: String, enableVad: Bool, draftModel: String?
    ) throws -> (Process, Bool) {
        guard let workerURL = Self.resolveExecutable(state: state) else {
            throw JimakuError("The whisper.cpp worker is missing. Run ./jimaku setup from the source directory.")
        }
        let modelURL = Self.defaultModelURL(in: models)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw JimakuError("Missing GGML model \(modelURL.lastPathComponent). Run ./jimaku setup from the source directory.")
        }
        var args = ["--model", modelURL.path, "--language", language]
        if let draftModel {
            let draftURL = try Self.resolveDraftModelURL(draftModel, in: models)
            if draftURL.resolvingSymlinksInPath().path != modelURL.resolvingSymlinksInPath().path {
                args += ["--draft-model", draftURL.path]
            }
        }
        // Even when internal VAD segmentation is disabled, pass the model to the
        // worker so it can use speech activity as hallucination evidence.
        let vadURL = Self.defaultVadModelURL(in: models)
        if let vadURL {
            args += ["--vad-model", vadURL.path]
        }
        let child = Process()
        child.executableURL = workerURL
        child.arguments = args
        return (child, enableVad && vadURL != nil)
    }

    private static func cohereProcess(
        state: URL, model: URL, language: String, transcriptMode: CohereTranscriptMode
    ) throws -> Process {
        let executable = state.appendingPathComponent("python/bin/python")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.isReadableFile(atPath: model.appendingPathComponent("config.json").path),
              FileManager.default.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path),
              let worker = Bundle.main.url(forResource: "cohere_asr_worker", withExtension: "py") else {
            let isNano = model.lastPathComponent == "cohere-nano"
            let name = isNano ? "Cohere Nano" : "Cohere"
            let setup = "./jimaku setup --with-cohere"
            throw JimakuError("\(name) の音声認識に必要なファイルが見つからない．\(setup) を実行する．")
        }
        let child = Process()
        child.executableURL = executable
        child.arguments = [
            "-u", worker.path, "--model", model.path, "--language", language,
            "--transcript-mode", transcriptMode.rawValue,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TRANSFORMERS_OFFLINE"] = "1"
        child.environment = environment
        return child
    }

    init(
        engine: ASREngine, state: URL, models: URL, language: String, enableVad: Bool,
        draftModel: String?, cohereTranscriptMode: CohereTranscriptMode,
        speech: SpeechOptions? = nil,
        errorOutput: FileHandle = .standardError
    ) throws {
        let child: Process
        var nanoChild: Process?
        let useVad: Bool
        switch engine {
        case .whispercpp:
            (child, useVad) = try Self.whisperProcess(
                state: state, models: models, language: language, enableVad: enableVad, draftModel: draftModel
            )
        case .speechcpp:
            guard let speech else { throw JimakuError("Missing --speech-model.") }
            child = try speech.process(state: state, language: language, mode: cohereTranscriptMode)
            if draftModel == "nano" {
                nanoChild = try speech.process(state: state, language: language, mode: cohereTranscriptMode, nano: true)
            }
            useVad = false
        case .cohere:
            child = try Self.cohereProcess(
                state: state, model: models.appendingPathComponent("cohere"), language: language,
                transcriptMode: cohereTranscriptMode
            )
            if draftModel == "nano" {
                nanoChild = try Self.cohereProcess(
                    state: state, model: models.appendingPathComponent("cohere-nano"), language: language,
                    transcriptMode: cohereTranscriptMode
                )
            }
            useVad = false
        }
        let primary = try Connection(child, name: engine.displayName, errorOutput: errorOutput)
        do {
            nano = try nanoChild.map { try Connection($0, name: "Cohere Nano", errorOutput: errorOutput) }
        } catch {
            primary.stop()
            throw error
        }
        self.primary = primary
        speechCPP = engine == .speechcpp
        incremental = speech?.streaming == true
        keywords = speech?.keywords ?? Data()
        shareDetectedLanguage = (nanoChild != nil || engine == .speechcpp) && language == "auto"
        self.useVad = useVad
    }

    func waitUntilReady() async throws {
        let event = try await readReady(from: primary)
        if event.vad_loaded == false {
            useVad = false
        }
        if let nano { _ = try await readReady(from: nano) }
    }

    private func readReady(from connection: Connection) async throws -> Event {
        let event = try await readEvent(from: connection)
        guard event.type == "ready" else {
            throw JimakuError("\(connection.name) ワーカーの初期化応答が不正だった．")
        }
        return event
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        try await recognize(window, prompt: "")
    }

    func recognize(_ window: AudioWindow, prompt: String) async throws -> String {
        try await transcribe(window, prompt: prompt).speech.text
    }

    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        try await transcribe(window, prompt: "").speech
    }

    func recognizeCompletingForcedBoundary(_ window: AudioWindow) async throws -> DetectedSpeech {
        try await transcribe(window, prompt: "", completeForcedBoundary: true).speech
    }

    func recording(_ window: AudioWindow, speakers: Bool) async throws -> RecordingReply {
        resetLanguageDetection()
        return try await transcribe(window, prompt: "", recording: true, speakers: speakers)
    }

    func resetLanguageDetection() {
        detectedLanguage = nil
        redetectLanguage = true
    }

    private func transcribe(
        _ window: AudioWindow, prompt: String, completeForcedBoundary: Bool = false,
        recording: Bool = false, speakers: Bool = false
    ) async throws -> RecordingReply {
        let jobID = nextJobID
        nextJobID &+= 1
        if nextJobID == 0 { nextJobID = 1 }

        let samples = window.samples
        guard !samples.isEmpty else { return RecordingReply(speech: .init(text: "", language: nil)) }

        var flags: UInt32 = 0
        if recording { flags |= Self.flagRecording }
        if speakers { flags |= Self.flagSpeakers }
        if window.stage == .draft { flags |= Self.flagDraft }
        if window.hasBoundaryContext { flags |= Self.flagBoundaryContext }
        if completeForcedBoundary { flags |= Self.flagCompleteForcedBoundary }
        if useVad, !window.requiresWholeWindowDecoding { flags |= Self.flagUseVad }
        if shareDetectedLanguage && !incremental {
            // Both models decode with the session's language lock. With no lock,
            // ignore either worker's previous hypothesis and detect again.
            switch detectedLanguage {
            case .japanese: flags |= Self.flagCohereJapanese
            case .english: flags |= Self.flagCohereEnglish
            case nil: flags |= Self.flagRedetectLanguage
            }
        } else if redetectLanguage {
            flags |= Self.flagRedetectLanguage
            redetectLanguage = false
        }

        let rate = Double(AudioWindows.sampleRate)
        let spanStartMs: UInt32
        let spanEndMs: UInt32
        if window.hasBoundaryContext {
            let startSec = max(0.0, Double(window.span.lowerBound - window.audioStart) / rate)
            let endSec = max(startSec, Double(window.span.upperBound - window.audioStart) / rate)
            spanStartMs = UInt32((startSec * 1000.0).rounded())
            // The final recording span can end just one sample after a whole
            // millisecond. Round it outwards and clip to real samples on read.
            spanEndMs = recording
                ? UInt32((window.span.upperBound - window.audioStart + 15) / 16)
                : UInt32((endSec * 1000.0).rounded())
        } else {
            spanStartMs = 0
            spanEndMs = 0
        }

        let offset = incremental ? try streamCursor.advance(window) : 0
        let sanitizedPrompt = prompt.replacingOccurrences(of: "\0", with: "")
        var promptBytes = speechCPP ? (offset == 0 ? keywords : Data()) : Data(sanitizedPrompt.utf8)
        if promptBytes.count > Self.maxPromptBytes {
            promptBytes = Self.truncateUTF8Prefix(sanitizedPrompt, maxBytes: Self.maxPromptBytes)
        }

        let payloadCount = samples.count - offset
        var frame = Data(capacity: 48 + promptBytes.count + payloadCount * 4)
        frame.append(contentsOf: [0x4F, 0x50, 0x41, 0x4C]) // "OPAL"
        Self.appendLE(&frame, jobID)
        Self.appendLE(&frame, incremental ? UInt32(clamping: window.block) : 0)
        Self.appendLE(&frame, UInt32(payloadCount))
        let startNs = UInt64(max(0.0, Double(window.audioStart) / rate * 1_000_000_000.0))
        Self.appendLE(&frame, startNs)
        // 24-byte LiveMetadata
        Self.appendLE(&frame, flags)
        Self.appendLE(&frame, UInt32(0)) // audio_ctx_hint (auto)
        Self.appendLE(&frame, spanStartMs)
        Self.appendLE(&frame, spanEndMs)
        Self.appendLE(&frame, UInt32(promptBytes.count))
        Self.appendLE(&frame, UInt32(offset)) // Reserved for the private incremental transport.
        frame.append(promptBytes)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress, payloadCount > 0 {
                let raw = UnsafeRawBufferPointer(start: base + offset, count: payloadCount * MemoryLayout<Float>.stride)
                frame.append(raw.bindMemory(to: UInt8.self))
            }
        }
        let connection = window.stage == .draft ? nano ?? primary : primary
        try connection.input.write(contentsOf: frame)
        submittedSamples += payloadCount

        var texts: [String] = []
        var pieces: [RecordingPiece] = []
        var untrimmed: String?
        var continuation: DetectedSpeech.Continuation?
        while true {
            let event = try await readEvent(from: connection)
            if speechCPP && (event.job_id != jobID || !["segment", "chunk_done"].contains(event.type)) {
                throw JimakuError("speech.cpp の認識応答が要求と一致しない．")
            }
            if event.type == "segment" {
                if recording, let part = event.pieces { pieces += part }
                if recording { untrimmed = event.untrimmed }
                if let text = event.raw_text, !text.isEmpty {
                    texts.append(text)
                }
                if completeForcedBoundary,
                   let text = event.continuation_text, let milliseconds = event.continuation_end_ms,
                   milliseconds > 0, milliseconds <= samples.count / (AudioWindows.sampleRate / 1000) {
                    let endSample = window.audioStart + milliseconds * (AudioWindows.sampleRate / 1000)
                    continuation = .init(text: text, endSample: endSample)
                }
                continue
            }
            if event.type == "chunk_done" {
                var language = event.language.flatMap(CaptionLanguage.init(rawValue:))
                if speechCPP && language == nil && shareDetectedLanguage {
                    // Some backends return text without a detected language tag.
                    let text = texts.joined()
                    if text.range(of: "[ぁ-ヿ一-鿿]", options: .regularExpression) != nil {
                        language = .japanese
                    } else if (!incremental || window.stage == .final || text.split(whereSeparator: \.isWhitespace).count >= 3),
                              text.range(of: "[a-zA-Z]", options: .regularExpression) != nil {
                        language = .english
                    }
                }
                if shareDetectedLanguage, !incremental, detectedLanguage == nil {
                    detectedLanguage = language
                }
                let speech = DetectedSpeech(
                    text: texts.joined().trimmingCharacters(in: .whitespacesAndNewlines),
                    language: language,
                    continuation: continuation
                )
                return RecordingReply(speech: speech, pieces: pieces, untrimmed: untrimmed)
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        primary.stop()
        nano?.stop()
    }

    private func readEvent(from connection: Connection) async throws -> Event {
        var reader = connection.lines
        guard let line = try await reader.next() else {
            throw JimakuError("\(connection.name) ワーカーのプロセスが終了した．")
        }
        connection.lines = reader
        return try JSONDecoder().decode(Event.self, from: Data(line.utf8))
    }

    private static func appendLE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ data: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func truncateUTF8Prefix(_ text: String, maxBytes: Int) -> Data {
        var out = Data()
        for scalar in text.unicodeScalars {
            let encoded = Array(String(scalar).utf8)
            if out.count + encoded.count > maxBytes { break }
            out.append(contentsOf: encoded)
        }
        return out
    }
}

/// Identity wrapper used only when the worker really decodes draft and final
/// windows through the same model and same inference path.
struct FinalQualityDraftASRRecognizer: DraftRecognitionReusable, ContextualSpeechRecognizer,
    ForcedBoundarySpeechRecognizer, LanguageDetectionResetting {
    let base: ASRWorkerRecognizer

    func recognize(_ window: AudioWindow) async throws -> String {
        try await base.recognize(window)
    }

    func recognize(_ window: AudioWindow, prompt: String) async throws -> String {
        try await base.recognize(window, prompt: prompt)
    }

    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        try await base.recognizeWithLanguage(window)
    }

    func recognizeCompletingForcedBoundary(_ window: AudioWindow) async throws -> DetectedSpeech {
        try await base.recognizeCompletingForcedBoundary(window)
    }

    func resetLanguageDetection() async {
        await base.resetLanguageDetection()
    }
}

struct MLXCaptionTranslator: StreamingCaptionTranslator, CooperativelyCancellableCaptionTranslator {
    let worker: MLXTranslator
    let sourceLanguage: CaptionLanguage
    let targetLanguage: CaptionLanguage

    func translate(_ text: String, context: String) async throws -> String {
        try await worker.translate(text, context: context, from: sourceLanguage, to: targetLanguage)
    }

    func translateStreaming(
        _ text: String,
        context: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try await worker.translate(text, context: context, from: sourceLanguage, to: targetLanguage, onPartial: onPartial)
    }
}

actor MLXTranslator {
    var processID: pid_t { process.processIdentifier }
    private struct Request: Encodable {
        let requestId: Int
        let source: String
        let context: String
        let sourceLanguage: CaptionLanguage
        let targetLanguage: CaptionLanguage
        let stream: Bool
    }

    private struct CancellationRequest: Encodable {
        let cancel = true
        let requestId: Int
    }

    private struct Reply: Decodable {
        let ready: Bool?
        let requestId: Int?
        let partial: String?
        let translation: String?
        let cancelled: Bool?
        let error: String?
    }

    private let process: Process
    private let input: FileHandle
    private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator
    private var nextRequestID = 1

    init(state: URL, models: URL, errorOutput: FileHandle = .standardError) throws {
        let executable = state.appendingPathComponent("python/bin/python")
        let model = models.appendingPathComponent("plamo")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: model.appendingPathComponent("config.json").path) else {
            throw JimakuError("Run ./jimaku setup to prepare the PLaMo translation runtime.")
        }
        guard let worker = Bundle.main.url(forResource: "translate", withExtension: "py") else {
            throw JimakuError("The translation worker is missing. Run ./jimaku setup to rebuild the app.")
        }
        let requests = Pipe()
        let replies = Pipe()
        let child = Process()
        child.executableURL = executable
        child.arguments = ["-u", worker.path, model.path]
        child.standardInput = requests
        child.standardOutput = replies
        child.standardError = errorOutput
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TRANSFORMERS_OFFLINE"] = "1"
        child.environment = environment
        try child.run()
        process = child
        input = requests.fileHandleForWriting
        lines = replies.fileHandleForReading.bytes.lines.makeAsyncIterator()
    }

    func waitUntilReady() async throws {
        let reply = try await read()
        guard reply.ready == true else { throw JimakuError("PLaMo を初期化できなかった．") }
    }

    func translate(
        _ text: String,
        context: String,
        from sourceLanguage: CaptionLanguage,
        to targetLanguage: CaptionLanguage,
        onPartial: (@Sendable (String) async -> Void)? = nil
    ) async throws -> String {
        let requestID = nextRequestID
        nextRequestID += 1
        return try await withTaskCancellationHandler {
            try await performTranslation(
                requestID,
                text: text,
                context: context,
                from: sourceLanguage,
                to: targetLanguage,
                onPartial: onPartial
            )
        } onCancel: {
            Task { await self.cancelRequest(requestID) }
        }
    }

    private func performTranslation(
        _ requestID: Int,
        text: String,
        context: String,
        from sourceLanguage: CaptionLanguage,
        to targetLanguage: CaptionLanguage,
        onPartial: (@Sendable (String) async -> Void)?
    ) async throws -> String {
        try writeMessage(Request(
            requestId: requestID,
            source: text, context: context, sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage, stream: onPartial != nil
        ))
        while true {
            let reply = try await read()
            guard reply.requestId == requestID else { continue }
            if reply.cancelled == true {
                throw CancellationError()
            }
            if let partial = reply.partial {
                await onPartial?(partial)
                continue
            }
            if let translation = reply.translation {
                return translation
            }
            throw JimakuError("PLaMo から訳文が返らなかった．")
        }
    }

    private func cancelRequest(_ requestID: Int) {
        try? writeMessage(CancellationRequest(requestId: requestID))
    }

    private func writeMessage(_ message: some Encodable) throws {
        var body = try JSONEncoder().encode(message)
        body.append(10)
        try input.write(contentsOf: body)
    }

    private func read() async throws -> Reply {
        var reader = lines
        guard let line = try await reader.next() else {
            throw JimakuError("PLaMo のプロセスが終了した．")
        }
        lines = reader
        let reply = try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
        if let error = reply.error { throw JimakuError(error) }
        return reply
    }

    func stop() {
        try? input.close()
        if process.isRunning { process.terminate() }
    }
}
