import AVFoundation
import Foundation

/// Decide before loading a worker. Never run a second full pass to compare models.
struct ReplayResources {
    var mlxFull: Bool
    var cppFull: Bool
    var whisper: Bool
    var recordedModel: Bool
    var constrained: Bool
    var scratchSpace: Bool

    static func inspect(state: URL, audio: URL, options: LiveOptions) -> Self {
        let files = FileManager.default
        func ready(_ path: String) -> Bool {
            let url = state.appendingPathComponent(path).resolvingSymlinksInPath()
            guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) else { return false }
            return info.isRegularFile == true && (info.fileSize ?? 0) > 0 && files.isReadableFile(atPath: url.path)
        }
        func speechReady(_ model: SpeechModel) -> Bool {
            let directory = "speech/0.20.1/"
            return files.isExecutableFile(atPath: state.appendingPathComponent(directory + "jimaku-speech-worker").path)
                && ready(directory + model.rawValue + ".gguf")
        }
        let mlx = files.isExecutableFile(atPath: state.appendingPathComponent("python/bin/python").path)
            && Bundle.main.url(forResource: "cohere_asr_worker", withExtension: "py") != nil
            && ["config.json", "model.safetensors", "tokenizer.json", "alignment_tokenizer/tokenizer.json"]
                .allSatisfy { ready("models/cohere/" + $0) }
        let whisper = ASRWorkerRecognizer.resolveExecutable(state: state) != nil
            && ready("models/ggml-large-v3-turbo-q5_0.bin")
        let saved: Bool
        switch options.engine {
        case .whispercpp: saved = whisper
        case .cohere: saved = mlx
        case .speechcpp: saved = options.speech.map { speechReady($0.model) } ?? false
        }

        // WholeFileAudio spools mono Float32 at 16 kHz. Read only the header.
        var space = false
        if let file = try? AVAudioFile(forReading: audio), file.length > 0,
           let free = try? files.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity {
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            space = seconds * 64_000 + 128 * 1_024 * 1_024 < Double(free)
        }
        let system = ProcessInfo.processInfo
        return Self(mlxFull: mlx, cppFull: speechReady(.cohere), whisper: whisper, recordedModel: saved,
                    constrained: system.isLowPowerModeEnabled || system.thermalState == .serious
                        || system.thermalState == .critical, scratchSpace: space)
    }
}

extension LiveOptions {
    static func recordArguments(_ args: [String]) throws -> [String] {
        guard !args.contains("--save"), !args.contains("--record"), !args.contains("--auto-reprocess"),
              args.first?.isEmpty != true else {
            throw JimakuError("jimaku record に続けて保存先を1つだけ指定するか，省略する．")
        }
        return ["--to", "off", "--record", "--auto-reprocess", "--save"] + args
    }

    mutating func selectReplay(_ resources: ReplayResources) {
        let cpuOnly = speech?.device == "cpu"
        let full: ASREngine?
        if engine == .speechcpp && resources.cppFull { full = .speechcpp }
        else if resources.mlxFull && !cpuOnly { full = .cohere }
        else if resources.cppFull { full = .speechcpp }
        else { full = nil }

        func select(_ selected: ASREngine) {
            engine = selected
            speech = selected == .speechcpp
                ? SpeechOptions(model: .cohere, device: speech?.device ?? "auto", streaming: false)
                : nil
        }

        if target != nil {
            replayReason = "translation"
        } else if resources.constrained {
            replayReason = "power"
        } else if !resources.scratchSpace {
            replayReason = "scratch"
        } else if let full {
            select(full)
            recordingPlan = .fixed(seconds: 24, padding: 3)
            enableVad = false
            replayReason = "full_coverage"
            return
        } else {
            replayReason = "no_full_model"
        }
        // Prefer the original engine when streaming is required. If nothing
        // compatible is installed, preserve its actionable startup error.
        if !resources.recordedModel && !cpuOnly {
            if resources.whisper { select(.whispercpp) }
            else if let full { select(full) }
        }
    }

    @MainActor
    static func reprocessing(directory: URL, arguments: [String], state: URL) throws -> Self {
        let machine = arguments.contains("--machine-readable")
        if !machine { try SessionStorage.requireOrdinarySession(directory) }
        let metadata = try SessionStorage.metadata(in: directory, allowLegacy: !machine)
        let audio = directory.appendingPathComponent("audio.caf")
        guard metadata.recording, FileManager.default.isReadableFile(atPath: audio.path),
              FileManager.default.isReadableFile(atPath: directory.appendingPathComponent("end.json").path)
        else { throw JimakuError("Reprocessing requires a closed session with a recording.") }
        var options = try LiveOptions(arguments, defaults: metadata)
        if options.engine != .whispercpp, options.draftModel != nil {
            throw JimakuError("Cohere Nano の --draft-model はライブ認識で指定する．")
        }
        guard !options.mic, options.file == nil, options.save == nil, !options.record, !options.checkAudio
        else { throw JimakuError("Reprocessing uses the stored recording and its own output directory.") }
        // Never opt machine-readable or explicitly anonymous consumers into personalisation.
        if !machine, !options.skipProfile, !options.disableSpeakers,
           FileManager.default.fileExists(atPath: state.appendingPathComponent("voice-profile.json").path) {
            options.matchProfile = true
            options.speakers = true
        }
        if options.automaticReplay {
            options.selectReplay(.inspect(state: state, audio: audio, options: options))
        }
        let runs = directory.appendingPathComponent("reprocessed", isDirectory: true)
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        options.file = audio
        options.save = .directory(runs.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true))
        options.headless = true
        options.reprocessOf = metadata.id
        return options
    }
}
