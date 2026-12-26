import Foundation
import JimakuCore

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

/// One warmed speech.cpp process per requested translation language. PCM
/// travels through a private pipe and never appears in caption stdout.
@MainActor
final class SpeechSynthesizer {
    private typealias Replies = AsyncThrowingStream<Data, Error>
    private let process: Process
    private let input: FileHandle
    private var replies: Replies.Iterator
    private let language: CaptionLanguage
    private var active: String?
    private(set) var stopped = false
    var pid: pid_t { process.processIdentifier }
    var rate: Int { language == .english ? 24_000 : 48_000 }

    init(state: URL, language: CaptionLanguage, errorOutput: FileHandle) throws {
        self.language = language
        let name = language == .english ? "qwen3-tts-0.6b" : "irodori-tts-v5-pdd4"
        let root = state.appendingPathComponent("speech/0.20.1")
        let binary = root.appendingPathComponent("speech")
        let weights = root.appendingPathComponent(name + ".gguf")
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              FileManager.default.isReadableFile(atPath: weights.path) else {
            throw JimakuError("読み上げ用モデルが見つからない．./jimaku setup-speech \(name) を実行する．")
        }
        let requests = Pipe()
        let responses = Pipe()
        let child = Process()
        child.executableURL = binary
        child.arguments = ["worker", weights.path, "--device", "auto"]
        child.standardInput = requests
        child.standardOutput = responses
        child.standardError = errorOutput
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
        let hello = try await read()
        guard hello.type == "ready", hello.protocol == 4, hello.version == "0.20.1",
              hello.model?.task == "synthesis", hello.model?.sample_rate == rate else {
            throw JimakuError("speech.cpp の音声合成ワーカーを初期化できなかった．")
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
            "voice": language == .english ? "ryan" : "none", "seed": 42,
        ]
        if language == .english { message["max_seconds"] = 60 }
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
