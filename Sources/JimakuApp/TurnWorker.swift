import CoreAudio
import Foundation

/// One request in flight. The CPU worker leaves the GPU available for translation.
@MainActor
final class TurnWorker {
    private struct Ready: Decodable {
        struct Model: Decodable {
            let task: String
            let sample_rate: Int
            let frame_samples: Int
        }
        enum CodingKeys: String, CodingKey {
            case type, version, model
            case revision = "protocol"
        }
        let type: String
        let revision: Int
        let version: String
        let model: Model
    }

    struct Change: Encodable {
        let sample: Int
        let waitFor: TurnCursor.Wait
        let reason: String
    }

    private let process = Process()
    private let input: FileHandle
    private var replies: WorkerLines.Replies.Iterator
    private var cursor = TurnCursor()
    private var previous: TurnCursor.Wait?
    private var expiry: Task<Void, Never>?
    private var stopped = false
    private let update: (Change) throws -> Void
    private let fail: (Error) -> Void

    init(state: URL, update: @escaping (Change) throws -> Void, fail: @escaping (Error) -> Void) throws {
        self.update = update
        self.fail = fail
        let directory = state.appendingPathComponent("speech/0.20.1")
        let binary = directory.appendingPathComponent("speech")
        let weights = directory.appendingPathComponent("vap-medium-mc-jp-kyoto.gguf")
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              FileManager.default.isReadableFile(atPath: weights.path) else {
            throw JimakuError("発話交替の予測には ./jimaku setup-speech vap-medium-mc-jp-kyoto を実行する．")
        }
        let commands = Pipe(), responses = Pipe()
        process.executableURL = binary
        process.arguments = ["worker", weights.path, "--device", "cpu", "--threads", "2"]
        process.standardInput = commands
        process.standardOutput = responses
        process.standardError = FileHandle.nullDevice
        input = commands.fileHandleForWriting
        try process.run()
        replies = WorkerLines.records(responses.fileHandleForReading).makeAsyncIterator()
    }

    private func send(_ fields: [String: Any]) throws {
        guard !stopped else { throw CancellationError() }
        var message = fields
        message["id"] = "turns"
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(10)
        try input.write(contentsOf: line)
    }

    private func read<T: Decodable>() async throws -> T {
        let watchdog = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(30))
            self?.stop()
        }
        defer { watchdog.cancel() }
        var iterator = replies
        guard let data = try await iterator.next(), !stopped else {
            throw JimakuError("発話交替ワーカーが停止した．")
        }
        replies = iterator
        return try JSONDecoder().decode(T.self, from: data)
    }

    func prepare() async throws {
        let hello: Ready = try await read()
        guard hello.type == "ready", hello.revision == 4, hello.version == "0.20.1",
              hello.model.task == "turn_taking", hello.model.sample_rate == AudioPair.rate,
              hello.model.frame_samples == TurnCursor.size else {
            throw JimakuError("発話交替予測のワーカーまたはモデルが対応していない．")
        }
        try send(["type": "turn_taking", "sample_rate": AudioPair.rate])
        try publish("initial")
    }

    private func publish(_ reason: String) throws {
        let state = cursor.wait
        if state == previous { return }
        previous = state
        try update(Change(sample: cursor.position, waitFor: state, reason: reason))
    }

    // A stalled microphone or a lagging worker must not leave a previous
    // permission open. Use host time, including time already spent in a queue.
    private func refresh(origin: Double?) -> Bool {
        expiry?.cancel()
        guard let origin else { return true }
        let now = Double(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())) / 1e9
        let age = now - origin - Double(cursor.position) / Double(AudioPair.rate)
        guard age.isFinite, (-0.08..<0.40).contains(age) else { return false }
        expiry = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(0.40 - age))
                guard let self, !self.stopped else { return }
                self.cursor.expire()
                try self.publish("stale")
            } catch is CancellationError {
                return
            } catch {
                self?.fail(error)
            }
        }
        return true
    }

    func append(_ pair: AudioPair, origin: Double?, gaps: PairGaps) async throws {
        var offset = 0
        while offset < pair.local.count {
            offset = try cursor.append(pair, offset: offset, unobserved: gaps)
            try publish("input")
            if cursor.full {
                try send(["type": "chunk", "seq": cursor.summary.predictions,
                          "pcm": try cursor.packet().base64EncodedString()])
                let prediction: TurnCursor.Response = try await read()
                let fresh = refresh(origin: origin)
                try cursor.predict(prediction, stale: !fresh)
                try publish(fresh ? "prediction" : "stale")
            }
        }
    }

    func finish(samples: Int, live: Bool) async throws -> TurnCursor.Summary {
        expiry?.cancel()
        if live {
            cursor.expire()
            try publish("end")
        }
        try send(["type": "hang_up"])
        let response: TurnCursor.Response = try await read()
        let summary = try cursor.finish(response, samples: samples)
        try input.close()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while process.isRunning, !stopped, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !process.isRunning, process.terminationStatus == 0, !stopped else {
            throw JimakuError("発話交替ワーカーを正常に終了できなかった．")
        }
        return summary
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        expiry?.cancel()
        try? input.close()
        if process.isRunning { process.terminate() }
    }
}
