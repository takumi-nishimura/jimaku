import AVFoundation
import Darwin
import Foundation
import JimakuCore

struct SessionMetadata: Codable {
    let schema: Int
    let id: String
    let input: String
    let language: String
    let target: String
    let engine: String?
    let startedAt: Date
    let recording: Bool
    let speakers: Bool
    let reprocessOf: String?
    let segmentation: String?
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
    var committedSource: String?
    var committedTranslation: String?
    var turns: [SpeakerTurn]?
    var status: String?
    var message: String?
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
    private var sequence = 0
    private(set) var samples = 0
    var duration: Double { Double(samples) / Double(AudioWindows.sampleRate) }

    init(destination: SessionDestination, input: String, language: String, target: String?, engine: ASREngine,
         record: Bool, speakers: Bool, reprocessOf: String?, segmentation: String?) throws {
        let startedAt = Date()
        metadata = SessionMetadata(
            schema: 1, id: UUID().uuidString.lowercased(), input: input,
            language: language, target: target ?? "off", engine: engine.rawValue, startedAt: startedAt,
            recording: record, speakers: speakers, reprocessOf: reprocessOf, segmentation: segmentation
        )
        buffer = record ? AVAudioPCMBuffer(
            pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!,
            frameCapacity: 8192
        ) : nil
        guard !record || buffer != nil else { throw JimakuError("Cannot allocate the recording buffer.") }
        directory = try destination.create(startedAt: startedAt)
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
            translation: caption.translation,
            committedSource: caption.committedSource,
            committedTranslation: caption.committedTranslation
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
        guard result.schema == 1 else { throw JimakuError("Unsupported session schema.") }
        return result
    }
}
