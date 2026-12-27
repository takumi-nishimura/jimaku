import AVFoundation
import Foundation

/// Audio travels through the pipe. Only fixed status codes return from the worker.
@MainActor
final class VoiceProfileWorker {
    static let help = """
    jimaku voice register [--file AUDIO]   Register only your own voice for local speaker matching
    jimaku voice status                    Check whether a local profile is registered
    jimaku voice forget                    Delete the local profile (does not edit past sessions)

    jimaku voice tts register --file WAV --transcript TEXT_FILE
    jimaku voice tts status | forget       Manage a separate link for Japanese to English synthesis

    Registration captures 30 seconds from the default microphone unless --file is given.
    Keep one voice, at least 3 seconds of speech, and no music. No reference audio is saved.
    """

    private let process = Process()
    private let input: FileHandle
    private var replies: WorkerLines.Replies.Iterator
    private static let unavailable = JimakuError("声の登録情報と ./jimaku setup profile の準備状況を確認する．")

    init(state: URL, action: String) throws {
        let files = FileManager.default
        let python = ["voice-python", "python"].map { state.appendingPathComponent($0 + "/bin/python") }
            .first { files.isExecutableFile(atPath: $0.path) }
        guard let python, let script = Bundle.main.url(forResource: "voice_profile", withExtension: "py")
        else { throw Self.unavailable }
        let requests = Pipe(), responses = Pipe()
        process.executableURL = python
        process.arguments = ["-B", script.path, action]
        var env = ProcessInfo.processInfo.environment
        env["JIMAKU_STATE"] = state.path
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        process.environment = env
        process.standardError = FileHandle.nullDevice
        process.standardInput = requests
        process.standardOutput = responses
        input = requests.fileHandleForWriting
        try process.run()
        replies = WorkerLines.records(responses.fileHandleForReading).makeAsyncIterator()
    }

    func stop() {
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    func exchange(_ pcm: [Float]? = nil, liveSpeaker: UInt8? = nil) async throws -> String {
        var packet = Data()
        if let pcm {
            var size = UInt32(pcm.count * 4).littleEndian
            if let liveSpeaker { packet.append(liveSpeaker) }
            packet.append(Data(bytes: &size, count: 4))
            pcm.withUnsafeBytes { packet.append(contentsOf: $0) }
        }
        return try await exchange(packet: packet)
    }

    private func exchange(packet: Data) async throws -> String {
        let worker = process
        let timeout = DispatchWorkItem { if worker.isRunning { worker.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
        defer { timeout.cancel() }
        if !packet.isEmpty {
            let destination = input
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                DispatchQueue.global().async { [packet] in
                    done.resume(with: Result { try destination.write(contentsOf: packet) })
                }
            }
        }
        var iterator = replies
        guard let body = try await iterator.next() else { throw Self.unavailable }
        replies = iterator
        return String(decoding: body, as: UTF8.self)
    }

    static func command(_ args: [String], state: URL) async throws {
        if args.isEmpty || args == ["--help"] || args == ["-h"] {
            print(help)
            return
        }
        if args.first == "tts" {
            try await synthesisLink(Array(args.dropFirst()), state: state)
            return
        }
        let file = args.count == 3 && args[1] == "--file" && !args[2].isEmpty && !args[2].hasPrefix("-")
        guard (args[0] == "register" && (args.count == 1 || file)) || args == ["status"] || args == ["forget"]
        else { throw JimakuError(help) }
        let worker = try VoiceProfileWorker(state: state, action: args[0])
        defer { worker.stop() }
        let result = try await worker.exchange()
        if args[0] != "register" {
            guard result == "absent" || (args[0] == "status" && result == "registered") else { throw unavailable }
            print(result)
            return
        }
        if result == "exists" {
            throw JimakuError("既に登録情報があります．再登録するには jimaku voice forget で削除する．")
        }
        guard result == "ready" else { throw unavailable }
        let pcm = try await capture(file: file ? URL(fileURLWithPath: args[2]) : nil)
        switch try await worker.exchange(pcm) {
        case "registered": print("registered")
        case "unsuitable": throw JimakuError("静かな場所で，自分だけが音割れせずに3秒以上話す音声を用意する．")
        default: throw unavailable
        }
    }

    private static func synthesisLink(_ args: [String], state: URL) async throws {
        let register = args.count == 5 && args[0] == "register" && args[1] == "--file" && args[3] == "--transcript"
            && [args[2], args[4]].allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") }
        guard register || args == ["status"] || args == ["forget"] else { throw JimakuError(help) }
        let worker = try VoiceProfileWorker(state: state, action: "tts-" + args[0])
        defer { worker.stop() }
        var result = try await worker.exchange()
        if register {
            if result == "exists" { throw JimakuError("音声合成用の登録を入れ替えるには jimaku voice tts forget で解除する．") }
            guard result == "ready" else { throw unavailable }
            var packet = try JSONEncoder().encode(["audio": URL(fileURLWithPath: args[2]).path,
                                                   "transcript": URL(fileURLWithPath: args[4]).path])
            packet.append(10)
            result = try await worker.exchange(packet: packet)
        }
        guard result == "registered" || (!register && result == "absent") else {
            throw JimakuError("音声合成用の参照音声・書き起こしの形式と，登録後の移動や変更を確認する．")
        }
        print(result)
    }

    private static func capture(file: URL?) async throws -> [Float] {
        let maximum = 30 * 16_000
        let source: any AudioInput
        if let file {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw JimakuError("自分の声だけを録音した通常ファイルを指定する．")
            }
            source = try FileAudio(url: file, realtime: false, alignEnd: true)
        } else {
            printError("既定のマイクで30秒間，自分の声だけを録音します．自然な声で数文話してください．中止は Ctrl+C．")
            source = try MicrophoneAudio()
        }
        defer { source.stop() }
        let deadline = Task { @MainActor in
            try await Task.sleep(for: .seconds(40))
            source.stop()
        }
        defer { deadline.cancel() }
        var pcm: [Float] = []
        for try await packet in source.samples {
            if file != nil && pcm.count + packet.samples.count > maximum {
                throw JimakuError("登録には30秒以内の音声を指定する．")
            }
            pcm.append(contentsOf: packet.samples.prefix(maximum - pcm.count))
            if file == nil && pcm.count == maximum { break }
        }
        guard pcm.count >= 3 * 16_000, file != nil || pcm.count == maximum else {
            throw JimakuError("声の登録に必要な長さの音声が届かなかった．")
        }
        return pcm
    }
}
