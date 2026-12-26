import Foundation
import JimakuCore

struct ReferenceVoice {
    let audio: URL
    let transcript: URL
}

struct SpeechRequest: Equatable {
    let block: Int
    let language: CaptionLanguage
    let text: String
}

/// Final translations arrive in order. Ignore repeated revisions and late
/// completions of earlier blocks after a requested interruption.
struct SpeechGate {
    private var lastAccepted = 0
    private var heardThrough = 0

    mutating func observe(_ caption: Caption, target: CaptionLanguage?, interrupt: Bool) -> SpeechRequest? {
        if interrupt && !caption.source.isEmpty {
            heardThrough = max(heardThrough, caption.block)
        }
        guard caption.stage == .final, caption.translationComplete, caption.block > lastAccepted,
              caption.block >= heardThrough, let target,
              let text = caption.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        lastAccepted = caption.block
        return SpeechRequest(block: caption.block, language: target, text: text)
    }
}

struct SpeechResponse {
    struct Message: Decodable {
        struct Model: Decodable {
            let task: String
            let sample_rate: Int
        }
        let type: String
        let id: String?
        let seq: Int?
        let pcm: String?
        let samples: Int?
        let stop: String?
        let reason: String?
        let model: Model?
        let version: String?
        let `protocol`: Int?
    }

    enum Event: Equatable {
        case progress
        case audio(Data)
        case complete
        case cancelled
    }

    let id: String
    let rate: Int
    private(set) var count = 0
    private(set) var sequence = 0

    mutating func accept(_ reply: Message) throws -> Event {
        guard reply.id == id else { throw JimakuError("音声合成の応答IDが一致しない．") }
        switch reply.type {
        case "progress": return .progress
        case "chunk":
            guard reply.seq == sequence, let encoded = reply.pcm,
                  let pcm = Data(base64Encoded: encoded), !pcm.isEmpty, pcm.count.isMultiple(of: 2),
                  count + pcm.count / 2 <= 60 * rate else {
                throw JimakuError("音声合成のPCMまたは順序が不正だった．")
            }
            sequence += 1
            count += pcm.count / 2
            return .audio(pcm)
        case "end":
            guard reply.stop == "complete", reply.samples == count, count > 0 else {
                throw JimakuError("音声合成が途中で終了した．")
            }
            return .complete
        case "cancelled": return .cancelled
        default: throw JimakuError("音声合成ワーカーの応答が不正だった．")
        }
    }
}

/// One warmed process per requested translation language. PCM
/// travels through a private pipe and never appears in caption stdout.
@MainActor
final class SpeechSynthesizer {
    private typealias Replies = AsyncThrowingStream<Data, Error>
    private let process: Process
    private let input: FileHandle
    private var replies: Replies.Iterator
    private let language: CaptionLanguage
    private let reference: ReferenceVoice?
    private var active: String?
    private(set) var stopped = false
    var pid: pid_t { process.processIdentifier }
    var rate: Int { language == .english ? 24_000 : 48_000 }

    init(state: URL, language: CaptionLanguage, reference: ReferenceVoice?, errorOutput: FileHandle) throws {
        self.language = language
        self.reference = reference
        let child = Process()
        let files = FileManager.default
        if reference != nil {
            let isolated = state.appendingPathComponent("voice-python/bin/python")
            let python = files.isExecutableFile(atPath: isolated.path) ? isolated : state.appendingPathComponent("python/bin/python")
            let model = state.appendingPathComponent("models/qwen3-tts-base")
            guard language == .english, files.isExecutableFile(atPath: python.path),
                  files.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path),
                  let script = Bundle.main.url(forResource: "reference_voice", withExtension: "py") else {
                throw JimakuError("参照音声を使うには ./jimaku setup-voice を実行する．")
            }
            child.executableURL = python
            child.arguments = ["-B", script.path, model.path]
            child.standardError = FileHandle.nullDevice
        } else {
            let name = language == .english ? "qwen3-tts-0.6b" : "irodori-tts-v5-pdd4"
            let root = state.appendingPathComponent("speech/0.20.1")
            let binary = root.appendingPathComponent("speech")
            let weights = root.appendingPathComponent(name + ".gguf")
            guard files.isExecutableFile(atPath: binary.path), files.isReadableFile(atPath: weights.path) else {
                throw JimakuError("読み上げ用モデルが見つからない．./jimaku setup-speech \(name) を実行する．")
            }
            child.executableURL = binary
            child.arguments = ["worker", weights.path, "--device", "auto"]
            child.standardError = errorOutput
        }
        let requests = Pipe()
        let responses = Pipe()
        child.standardInput = requests
        child.standardOutput = responses
        try child.run()
        process = child
        input = requests.fileHandleForWriting
        replies = Self.records(responses.fileHandleForReading).makeAsyncIterator()
    }

    nonisolated private static func records(_ file: FileHandle) -> Replies {
        Replies { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var pending = Data()
                defer { try? file.close() }
                do {
                    // Foundation's length-based reads can wait for the rest
                    // of a buffer. A worker waits for our reply after ready.
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while true {
                        let count = Darwin.read(file.fileDescriptor, &buffer, buffer.count)
                        if count < 0 && errno == EINTR { continue }
                        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        if count == 0 { break }
                        pending.append(contentsOf: buffer.prefix(count))
                        while let lf = pending.firstIndex(of: 10) {
                            if case .terminated = continuation.yield(Data(pending[..<lf])) { return }
                            pending.removeSubrange(...lf)
                        }
                        guard pending.count <= 1 << 20 else { throw JimakuError("音声合成の応答が長すぎる．") }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func read() async throws -> SpeechResponse.Message {
        var iterator = replies
        let watchdog = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(120))
            self?.stop()
        }
        defer { watchdog.cancel() }
        guard let data = try await iterator.next() else { throw JimakuError("音声合成ワーカーが終了した．") }
        replies = iterator
        return try JSONDecoder().decode(SpeechResponse.Message.self, from: data)
    }

    func ready() async throws {
        if let reference {
            try send(["type": "configure", "audio": reference.audio.path, "transcript": reference.transcript.path])
        }
        let hello = try await read()
        if reference != nil && hello.reason == "invalid_reference" {
            throw JimakuError("参照音声は1～30秒のモノラルPCM16 WAV，書き起こしはUTF-8のテキストファイルを指定する．")
        }
        guard hello.type == "ready", hello.protocol == (reference == nil ? 4 : 1),
              hello.version == (reference == nil ? "0.20.1" : "jimaku-mlx-1"),
              hello.model?.task == "synthesis", hello.model?.sample_rate == rate else {
            throw JimakuError("音声合成ワーカーを初期化できなかった．jimaku doctor でモデルを確認する．")
        }
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.write(contentsOf: data)
    }

    func synthesize(_ request: SpeechRequest, receive: (Data) throws -> Void) async throws -> Bool {
        guard !stopped, active == nil, language == request.language else { throw JimakuError("音声合成の状態が不正だった．") }
        let id = String(request.block)
        var response = SpeechResponse(id: id, rate: rate)
        active = id
        defer { active = nil }
        var message: [String: Any] = [
            "type": "synthesize", "id": id, "text": request.text, "language": language.rawValue,
        ]
        if reference == nil {
            message["voice"] = language == .english ? "ryan" : "none"
            message["seed"] = 42
            if language == .english { message["max_seconds"] = 60 }
        }
        try send(message)
        while !stopped {
            switch try response.accept(await read()) {
            case .audio(let pcm): try receive(pcm)
            case .complete: return true
            case .cancelled: return false
            case .progress: break
            }
        }
        return false
    }

    func cancel() throws {
        if let active { try send(["type": "cancel", "id": active]) }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        try? input.close()
        if process.isRunning { process.terminate() }
    }
}
