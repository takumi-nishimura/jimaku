import Darwin
import Foundation
import JimakuCore

private final class SpeakerWorker {
    struct Reply: Decodable {
        var ready: Bool?
        var start: Double?
        var end: Double?
        var turns: [SpeakerTurn]?
    }

    private let child: Process
    private let input: FileHandle
    private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator

    init(state: URL, offline: Bool, errorOutput: FileHandle = .standardError) throws {
        let python = state.appendingPathComponent("speaker-python/bin/python")
        let model = state.appendingPathComponent("models/diarization")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path),
              let script = Bundle.main.url(forResource: "speakers", withExtension: "py") else {
            throw JimakuError("Run ./jimaku setup speakers to prepare anonymous speaker labels.")
        }
        let requests = Pipe()
        let replies = Pipe()
        child = Process()
        child.executableURL = python
        child.arguments = ["-u", script.path, model.path] + (offline ? ["--offline"] : [])
        child.standardInput = requests
        child.standardOutput = replies
        child.standardError = errorOutput
        try child.run()
        input = requests.fileHandleForWriting
        lines = replies.fileHandleForReading.bytes.lines.makeAsyncIterator()
    }

    deinit { stop() }

    func stop() {
        if child.isRunning { child.terminate() }
    }

    func waitUntilReady() async throws {
        guard try await exchange(nil).ready == true else { throw JimakuError("Speaker worker not ready.") }
    }

    func analyze(_ samples: [Float], from: Double, through: Double) async throws -> Reply {
        var count = UInt32(samples.count * MemoryLayout<Float>.size).littleEndian
        var request = Data(bytes: &count, count: MemoryLayout<UInt32>.size)
        samples.withUnsafeBytes { request.append(contentsOf: $0) }
        let response = try await exchange(request)
        guard let start = response.start, let end = response.end,
              abs(start - from) < 0.000001, start <= end, end <= through + 0.000001,
              let turns = response.turns, turns.count <= 512 else {
            throw JimakuError("Missing speaker intervals.")
        }
        var previousEnd = start
        for turn in turns {
            guard previousEnd <= turn.start, turn.start < turn.end, turn.end <= end,
                  turn.speaker.map({ (1...8).contains($0) }) ?? true else {
                throw JimakuError("Invalid speaker interval.")
            }
            previousEnd = turn.end
        }
        return response
    }

    private func exchange(_ request: Data?) async throws -> Reply {
        let process = child
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
        defer { deadline.cancel() }
        if let request {
            let destination = input
            try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
                DispatchQueue.global().async {
                    do {
                        try destination.write(contentsOf: request)
                        written.resume()
                    } catch {
                        written.resume(throwing: error)
                    }
                }
            }
        }
        guard let line = try await lines.next() else { throw JimakuError("Speaker worker stopped responding.") }
        return try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
    }
}

@MainActor
final class SpeakerAnalysis {
    private struct Window {
        let start: Int
        let samples: [Float]
    }

    private let offlineMode: Bool
    private var finished = false
    private(set) var recordingTurns: [SpeakerTurn] = []
    private let windowSize: Int
    private let state: URL
    private let storage: SessionStorage?
    private let diagnostics: BackendDiagnostics?
    private let onLiveUpdate: ((LiveSpeakerUpdate) -> Void)?
    private let liveVoice: LiveVoiceMatcher?
    private var worker: SpeakerWorker?
    private var unavailable = false
    private var writeError: Error?
    private var backlog = false
    private var processedThrough = 0.0
    private var buffer: [Float] = []
    private var start = 0
    private var queue: [Window] = []
    private var pending: Task<Void, Never>?

    init(state: URL, storage: SessionStorage?, diagnostics: BackendDiagnostics? = nil,
         offlineMode: Bool = false, onLiveUpdate: ((LiveSpeakerUpdate) -> Void)? = nil, voiceMode: LiveVoiceMode? = nil) {
        self.offlineMode = offlineMode
        self.state = state
        self.storage = storage
        self.diagnostics = diagnostics
        self.onLiveUpdate = onLiveUpdate
        // Keep the five-second batches for saved-only and offline consumers.
        windowSize = onLiveUpdate == nil ? 5 * AudioWindows.sampleRate : 6 * AudioWindows.sampleRate / 5
        if let voiceMode, let onLiveUpdate {
            liveVoice = LiveVoiceMatcher(state: state, mode: voiceMode, update: onLiveUpdate)
        } else {
            liveVoice = nil
        }
    }

    func append(_ samples: [Float], offline: Bool) async {
        // Start loading on the first live packet instead of waiting for a
        // full window. Leave file reprocessing and saved-only sessions lazy.
        if onLiveUpdate != nil, start == 0, buffer.isEmpty, !samples.isEmpty {
            scheduleDrain()
        }
        var offset = 0
        while offset < samples.count {
            let count = min(windowSize - buffer.count, samples.count - offset)
            buffer.append(contentsOf: samples[offset..<offset + count])
            offset += count
            if buffer.count == windowSize {
                flush()
                if offline { await pending?.value }
            }
        }
    }

    func finish(interrupted: Bool = false) async throws {
        guard !finished else { return }
        finished = true
        if interrupted {
            liveVoice?.stop()
            // A display-only session has no journal to finish. Do not wait
            // for models still loading when the user closes the window.
            if storage == nil {
                unavailable = true
                pending?.cancel()
                worker?.stop()
                queue.removeAll()
                return
            }
        }
        flush()
        await pending?.value
        if let worker, !unavailable, !backlog {
            await analyze([], through: Double(start) / Double(AudioWindows.sampleRate), with: worker)
        }
        worker?.stop()
        await liveVoice?.finish()
        let end = Double(start) / Double(AudioWindows.sampleRate)
        if processedThrough < end {
            annotate(start: processedThrough, end: end, status: backlog ? "backlog_skipped" : "unavailable")
        }
        if let writeError { throw writeError }
    }

    private func flush() {
        guard !buffer.isEmpty else { return }
        let window = Window(start: start, samples: buffer)
        start += buffer.count
        buffer.removeAll(keepingCapacity: true)
        guard !unavailable, !backlog else { return }
        // Loading the live model once can take longer than a normal decode.
        // Bound the initial queue by the startup timeout, then keep ten seconds.
        let seconds = onLiveUpdate != nil && processedThrough == 0 ? 20 : 10
        guard queue.count < seconds * AudioWindows.sampleRate / windowSize else {
            backlog = true
            diagnostic("話者分離が追いつかないため，以降は話者表示なしで字幕を続けます．")
            return
        }
        queue.append(window)
        scheduleDrain()
    }

    private func scheduleDrain() {
        if pending == nil {
            pending = Task { await drain() }
        }
    }

    private func drain() async {
        defer { pending = nil }
        guard !unavailable else { return }
        if worker == nil {
            do {
                let launched = try SpeakerWorker(state: state, offline: offlineMode, errorOutput: diagnostics?.processStandardError ?? .standardError)
                worker = launched
                try await launched.waitUntilReady()
            } catch {
                disable(error)
                return
            }
        }
        guard let worker else { return }
        while !unavailable, !queue.isEmpty {
            let window = queue.removeFirst()
            let end = Double(window.start + window.samples.count) / Double(AudioWindows.sampleRate)
            await analyze(window.samples, through: end, with: worker)
        }
    }

    private func analyze(_ pcm: [Float], through limit: Double, with worker: SpeakerWorker) async {
        do {
            let response = try await worker.analyze(pcm, from: processedThrough, through: limit)
            guard !unavailable else { return }
            let turns = response.turns ?? []
            if let end = response.end, end > processedThrough {
                if offlineMode { recordingTurns.append(contentsOf: turns) }
                annotate(start: processedThrough, end: end, status: "ready", turns: turns)
                processedThrough = end
                onLiveUpdate?(.window(through: end, turns: turns))
            }
            liveVoice?.consume(pcm, turns: turns, through: processedThrough, final: pcm.isEmpty)
        } catch {
            disable(error)
        }
    }

    private func diagnostic(_ message: String) {
        if let diagnostics {
            diagnostics.write(message)
        } else {
            printError(message)
        }
    }

    private func disable(_ error: Error) {
        guard !unavailable else { return }
        diagnostic("Speaker analysis unavailable: \(error.localizedDescription)")
        unavailable = true
        worker?.stop()
        liveVoice?.stop()
        queue.removeAll()
    }

    private func annotate(start: Double, end: Double, status: String, turns: [SpeakerTurn] = []) {
        do {
            try storage?.append(SessionEvent(kind: "speaker_window", start: start, end: end,
                                             turns: turns, status: status))
        } catch {
            writeError = error
        }
    }
}
