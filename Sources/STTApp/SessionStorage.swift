import AVFoundation
import Darwin
import Foundation
import STTCore

struct SessionMetadata: Codable {
    let schema: Int
    let id: String
    let input: String
    let language: String
    let target: String
    let startedAt: Date
    let recording: Bool
    let speakers: Bool
    let reprocessOf: String?
}

struct SpeakerTurn: Codable {
    let start: Double
    let end: Double
    let speaker: Int?
}

struct SessionEvent: Encodable {
    let kind: String
    var seq: Int = 0
    var utterance: Int?
    var revision: Int?
    var start: Double?
    var end: Double?
    var missingSeconds: Double?
    var source: String?
    var language: String?
    var translation: String?
    var turns: [SpeakerTurn]?
    var status: String?
    var message: String?
}

@MainActor
final class SessionStorage {
    let directory: URL
    private let metadata: SessionMetadata
    private let journal: FileHandle
    private let encoder = JSONEncoder()
    private var audio: AVAudioFile?
    private let buffer: AVAudioPCMBuffer?
    private var sequence = 0
    private(set) var samples = 0
    var duration: Double { Double(samples) / Double(AudioWindows.sampleRate) }

    init(directory: URL, input: String, language: String, target: String?,
         record: Bool, speakers: Bool, reprocessOf: String?) throws {
        self.directory = directory
        metadata = SessionMetadata(
            schema: 1, id: UUID().uuidString.lowercased(), input: input,
            language: language, target: target ?? "off", startedAt: .now,
            recording: record, speakers: speakers, reprocessOf: reprocessOf
        )
        buffer = record ? AVAudioPCMBuffer(
            pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!,
            frameCapacity: 8192
        ) : nil
        guard !record || buffer != nil else { throw STTError("Cannot allocate the recording buffer.") }
        // Refuse to overwrite other sessions, including a concurrent invocation at this path.
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let events = directory.appendingPathComponent("events.jsonl")
        let fd = open(events.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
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
        var data = try encoder.encode(event)
        data.append(10)
        try journal.write(contentsOf: data)
        sequence = event.seq
    }

    func append(_ caption: Caption) throws {
        guard caption.stage == .final, !caption.source.isEmpty,
              caption.translation == nil || caption.translationComplete else { return }
        try append(SessionEvent(
            kind: caption.translation == nil ? "utterance" : "translation",
            utterance: caption.block, revision: caption.revision, start: caption.start, end: caption.end,
            source: caption.translation == nil ? caption.source : nil,
            language: caption.sourceLanguage?.rawValue ?? (metadata.language == "auto" ? nil : metadata.language),
            translation: caption.translation
        ))
    }

    func finish(status: String, message: String? = nil) throws {
        audio = nil
        let event = SessionEvent(kind: "end", seq: sequence + 1, end: duration, status: status, message: message)
        try append(event)
        try journal.synchronize()
        try encoder.encode(event).write(to: directory.appendingPathComponent("end.json"), options: .atomic)
    }

    static func metadata(in directory: URL) throws -> SessionMetadata {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let result = try decoder.decode(SessionMetadata.self, from: Data(contentsOf: directory.appendingPathComponent("session.json")))
        guard result.schema == 1 else { throw STTError("Unsupported session schema.") }
        return result
    }
}
