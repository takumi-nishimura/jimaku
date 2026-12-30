import AVFoundation
import Darwin
import Foundation
import JimakuCore

struct SessionMetadata: Codable {
    let schema: Int
    let id: String
    let provider: String
    let input: String
    let language: String
    let target: String
    let engine: String
    let startedAt: Date
    let recording: Bool
    let speakers: Bool
    let reprocessOf: String?
    let segmentation: String?
    var speechModel: String?
    var speechDevice: String?
    var speechStreaming: Bool?
    var windowSeconds: Int?
    var contextSeconds: Int?
    var transcriptMode: String?
    var journalLock: String?
    var replayReason: String?
}

struct SpeakerTurn: Codable {
    let start: Double
    let end: Double
    let speaker: Int?
}

struct SessionEvent: Codable {
    let kind: String
    var seq: Int = 0
    var utterance: Int?
    var revision: Int?
    var start: Double?
    var end: Double?
    var missingSeconds: Double?
    var startSample: Int?
    var endSample: Int?
    var reason: String?
    var source: String?
    var cleanup: CaptionCleanup?
    var language: String?
    var translation: String?
    var translationStartBlock: Int?
    var committedSource: String?
    var committedTranslation: String?
    var turns: [SpeakerTurn]?
    var status: String?
}

struct SessionEndSummary {
    let status: String
    let reason: String
    let end: Double
    let coverageSeconds: Double
    let unprocessedSeconds: Double
    let utterances: Int
    let translations: Int
    let inputGaps: Int
    let unprocessedRanges: Int
}

enum SessionDestination {
    case automatic(URL)
    case directory(URL)

    func create(startedAt: Date) throws -> URL {
        switch self {
        case .directory(let directory):
            // Never replace an existing session at a user-specified path.
            guard mkdir(directory.path, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return directory
        case .automatic(let parent):
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let timestamp = formatter.string(from: startedAt)
            var number = 1
            while true {
                let name = number == 1 ? timestamp : "\(timestamp)-\(number)"
                let directory = parent.appendingPathComponent(name, isDirectory: true)
                if mkdir(directory.path, 0o700) == 0 { return directory }
                let error = POSIXErrorCode(rawValue: errno) ?? .EIO
                guard error == .EEXIST else { throw POSIXError(error) }
                number += 1
            }
        }
    }
}

@MainActor
final class SessionStorage {
    let directory: URL
    private let metadata: SessionMetadata
    private let journal: FileHandle
    private let encoder = JSONEncoder()
    private var audio: AVAudioFile?
    private let buffer: AVAudioPCMBuffer?
    var voiceTimeline: VoiceTimeline?
    private var sequence = 0
    private var coverageIntervals: [Range<Int>] = []
    private var unprocessedIntervals: [Range<Int>] = []
    private var utteranceCount = 0
    private var translationCount = 0
    private var inputGapCount = 0
    private(set) var samples = 0
    var duration: Double { Double(samples) / Double(AudioWindows.sampleRate) }
    var id: String { metadata.id }

    init(destination: SessionDestination, input: String, language: String, target: String?, engine: ASREngine,
         record: Bool, speakers: Bool, reprocessOf: String?, segmentation: String?,
         speech: SpeechOptions? = nil, plan: RecordingPlan? = nil, transcriptMode: CohereTranscriptMode? = nil,
         replayReason: String? = nil) throws {
        let startedAt = Date()
        metadata = SessionMetadata(
            schema: 2, id: UUID().uuidString.lowercased(), provider: "jimaku", input: input,
            language: language, target: target ?? "off", engine: engine.rawValue, startedAt: startedAt,
            recording: record, speakers: speakers, reprocessOf: reprocessOf, segmentation: segmentation,
            speechModel: speech?.model.rawValue, speechDevice: speech?.device,
            speechStreaming: speech?.streaming, windowSeconds: plan?.seconds, contextSeconds: plan?.context,
            transcriptMode: engine == .cohere || speech?.model.isCohere == true ? (transcriptMode ?? .verbatim).rawValue : nil,
            journalLock: "flock", replayReason: replayReason
        )
        buffer = record ? AVAudioPCMBuffer(
            pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!,
            frameCapacity: 8192
        ) : nil
        guard !record || buffer != nil else { throw JimakuError("Cannot allocate the recording buffer.") }
        directory = try destination.create(startedAt: startedAt)
        let events = directory.appendingPathComponent("events.jsonl")
        let fd = open(events.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(code)
        }
        journal = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if let buffer {
            audio = try AVAudioFile(
                forWriting: directory.appendingPathComponent("audio.caf"), settings: buffer.format.settings
            )
        }
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }

    func append(_ pcm: [Float]) throws {
        if let audio, let buffer, let channel = buffer.floatChannelData?[0] {
            try pcm.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                for offset in stride(from: 0, to: source.count, by: Int(buffer.frameCapacity)) {
                    let count = min(Int(buffer.frameCapacity), source.count - offset)
                    buffer.frameLength = AVAudioFrameCount(count)
                    channel.update(from: base.advanced(by: offset), count: count)
                    try audio.write(from: buffer)
                    samples += count
                }
            }
        } else {
            samples += pcm.count
        }
    }

    func append(_ event: SessionEvent) throws {
        var event = event
        event.seq = sequence + 1
        try recordContract(for: event)
        var data = try encoder.encode(event)
        data.append(10)
        try journal.write(contentsOf: data)
        sequence = event.seq
    }

    private func recordContract(for event: SessionEvent) throws {
        switch event.kind {
        case "asr_coverage", "input_unprocessed":
            guard let start = event.startSample, let end = event.endSample,
                  0 <= start, start < end, end <= samples else {
                throw JimakuError("Invalid input accounting event.")
            }
            if event.kind == "asr_coverage" {
                coverageIntervals.append(start..<end)
            } else {
                unprocessedIntervals.append(start..<end)
            }
        case "speaker_window":
            if event.status == "ready" {
                voiceTimeline?.append(event.turns ?? [])
            } else {
                voiceTimeline?.unavailable = true
            }
        case "input_gap":
            inputGapCount += 1
        case "utterance":
            utteranceCount += 1
        case "translation":
            translationCount += 1
        default:
            break
        }
    }

    static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    static func seconds(_ samples: Int) -> Double {
        Double(samples) / Double(AudioWindows.sampleRate)
    }

    static func unaccountedRanges(
        samples: Int, coverage: [Range<Int>], unprocessed: [Range<Int>]
    ) -> [Range<Int>] {
        let accounted = merged(coverage + unprocessed)
        var missing: [Range<Int>] = []
        var cursor = 0
        for range in accounted {
            let lower = max(0, min(samples, range.lowerBound))
            let upper = max(0, min(samples, range.upperBound))
            if cursor < lower { missing.append(cursor..<lower) }
            cursor = max(cursor, upper)
        }
        if cursor < samples { missing.append(cursor..<samples) }
        return missing
    }

    private func unaccountedRanges() -> [Range<Int>] {
        Self.unaccountedRanges(
            samples: samples, coverage: coverageIntervals, unprocessed: unprocessedIntervals
        )
    }

    private func explicitUnprocessedEvent(for range: Range<Int>, reason: String) -> SessionEvent {
        SessionEvent(
            kind: "input_unprocessed",
            start: Self.seconds(range.lowerBound),
            end: Self.seconds(range.upperBound),
            startSample: range.lowerBound,
            endSample: range.upperBound,
            reason: reason
        )
    }

    func append(_ caption: Caption) throws {
        guard caption.stage == .final, !caption.source.isEmpty,
              caption.translation == nil || caption.translationComplete else { return }
        try append(SessionEvent(
            kind: caption.translation == nil ? "utterance" : "translation",
            utterance: caption.block, revision: caption.revision, start: caption.start, end: caption.end,
            source: caption.translation == nil ? caption.source : nil,
            cleanup: caption.translation == nil ? caption.cleanup : nil,
            language: caption.sourceLanguage?.rawValue ?? (metadata.language == "auto" ? nil : metadata.language),
            translation: caption.translation,
            translationStartBlock: caption.translationStartBlock,
            committedSource: caption.committedSource,
            committedTranslation: caption.committedTranslation
        ))
    }

    @discardableResult
    func finish(status: String, reason: String? = nil, message: String? = nil) throws -> SessionEndSummary {
        audio = nil
        for range in unaccountedRanges() {
            try append(explicitUnprocessedEvent(for: range, reason: "unaccounted_input"))
        }
        let terminalReason: String
        if let reason {
            terminalReason = reason
        } else {
            switch status {
            case "complete":
                terminalReason = unprocessedIntervals.isEmpty ? "input_processed" : "unprocessed_input"
            case "stopped":
                terminalReason = "user_stop"
            default:
                terminalReason = "processing_failure"
            }
        }
        let event = SessionEvent(
            kind: "end", seq: sequence + 1, end: duration,
            endSample: samples, reason: terminalReason, status: status
        )
        try append(event)
        try journal.synchronize()
        if let message, !message.isEmpty {
            let path = directory.appendingPathComponent("error.txt")
            try Data(message.utf8).write(to: path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
        let endPath = directory.appendingPathComponent("end.json")
        try encoder.encode(event).write(to: endPath, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: endPath.path)
        try? journal.close()
        return SessionEndSummary(
            status: status,
            reason: terminalReason,
            end: duration,
            coverageSeconds: Self.seconds(Self.merged(coverageIntervals).reduce(0) { $0 + $1.count }),
            unprocessedSeconds: Self.seconds(Self.merged(unprocessedIntervals).reduce(0) { $0 + $1.count }),
            utterances: utteranceCount,
            translations: translationCount,
            inputGaps: inputGapCount,
            unprocessedRanges: Self.merged(unprocessedIntervals).count
        )
    }

    // A local-minutes client reserves a sibling marker before starting the
    // provider. Its ordinary descendants must not print transcript content.
    static func requireOrdinarySession(_ directory: URL) throws {
        var path = directory.resolvingSymlinksInPath().standardizedFileURL
        let rejected = JimakuError("This recording is reserved for local minutes.")
        while path.path != "/" {
            if path.lastPathComponent == "jimaku-providers" { throw rejected }
            let parent = path.deletingLastPathComponent()
            for marker in [
                path.appendingPathComponent(".confidential"),
                parent.appendingPathComponent(".\(path.lastPathComponent).confidential"),
            ] {
                var info = stat()
                guard lstat(marker.path, &info) != 0, errno == ENOENT else { throw rejected }
            }
            path = parent
        }
    }

    static func metadata(in directory: URL, allowLegacy: Bool = false) throws -> SessionMetadata {
        struct Probe: Decodable { let schema: Int }
        let data = try Data(contentsOf: directory.appendingPathComponent("session.json"))
        let probe = try JSONDecoder().decode(Probe.self, from: data)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if allowLegacy, probe.schema == 1,
           var legacy = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           legacy["provider"] == nil {
            // Only ordinary readers may supply the original v1 defaults.
            // Never upgrade evidence or infer missing coverage in the source.
            legacy["provider"] = "jimaku"
            if legacy["engine"] == nil || legacy["engine"] is NSNull { legacy["engine"] = "whispercpp" }
            return try decoder.decode(SessionMetadata.self, from: JSONSerialization.data(withJSONObject: legacy))
        }
        guard probe.schema == 2 else {
            throw JimakuError("Unsupported session schema.", failureReason: "invalid_arguments")
        }
        let metadata = try decoder.decode(SessionMetadata.self, from: data)
        guard metadata.provider == "jimaku" else {
            throw JimakuError("Unsupported session provider.", failureReason: "invalid_arguments")
        }
        return metadata
    }
}
