import AVFoundation
import Darwin
import Foundation
import JimakuCore

struct SessionRecoverySummary: Encodable {
    let session: String
    let status: String
    let reason: String
    let end: Double
    let coverageSeconds: Double
    let unprocessedSeconds: Double
    let utterances: Int
    let translations: Int
    let inputGaps: Int
    let unprocessedRanges: Int
    let truncatedBytes: Int

    var endSummary: SessionEndSummary {
        SessionEndSummary(
            status: status,
            reason: reason,
            end: end,
            coverageSeconds: coverageSeconds,
            unprocessedSeconds: unprocessedSeconds,
            utterances: utterances,
            translations: translations,
            inputGaps: inputGaps,
            unprocessedRanges: unprocessedRanges
        )
    }
}

/// Reconstruct only the accounting needed for the end marker. Never hold the
/// transcript in memory or feed text from the journal to the status reporter.
private struct RecoveryJournal {
    static let invalid = JimakuError("イベント記録の内容や順序が不正だった．", failureReason: "storage_failure")
    static let maxLine = 1 << 20

    var sequence = 0
    var samples = 0
    var coverage: [Range<Int>] = []
    var unprocessed: [Range<Int>] = []
    var utterances = 0
    var translations = 0
    var gaps = 0
    var terminal: SessionEvent?
    var fragment = Data()
    var needsNewline = false

    private static func sample(_ seconds: Double) throws -> Int {
        guard seconds.isFinite, seconds >= 0,
              let n = Int(exactly: (seconds * Double(AudioWindows.sampleRate)).rounded()) else { throw invalid }
        return n
    }

    private static func validTerminal(_ event: SessionEvent, schema: Int) -> Bool {
        // Machine-readable output must contain only Jimaku's fixed codes.
        switch event.status {
        case "complete":
            return event.reason == "input_processed" || event.reason == "unprocessed_input"
                || (schema == 1 && event.reason == nil)
        case "stopped":
            return event.reason == "user_stop" || (schema == 1 && event.reason == nil)
        case "failed":
            guard let reason = event.reason else { return schema == 1 }
            return CaptionFailureReason(rawValue: reason) != nil || [
                "asr_worker_unavailable", "translator_unavailable", "input_unavailable",
                "storage_failure", "processing_failure", "unexpected_termination",
            ].contains(reason)
        default:
            return false
        }
    }

    private mutating func accept(_ event: SessionEvent, schema: Int) throws {
        guard terminal == nil, event.seq == sequence + 1 else { throw Self.invalid }
        var greatest = samples
        for (time, position) in [(event.start, event.startSample), (event.end, event.endSample)] {
            if let position {
                guard position >= 0 else { throw Self.invalid }
                greatest = max(greatest, position)
            }
            if let time {
                let n = try Self.sample(time)
                if let position, position != n { throw Self.invalid }
                greatest = max(greatest, n)
            }
        }
        if let a = event.start, let b = event.end, a > b { throw Self.invalid }
        switch event.kind {
        case "asr_coverage", "input_unprocessed":
            guard let start = event.startSample, let end = event.endSample, start < end else {
                throw Self.invalid
            }
            if event.kind == "asr_coverage" { coverage.append(start..<end) }
            else { unprocessed.append(start..<end) }
        case "input_gap":
            gaps += 1
        case "utterance", "translation":
            guard let block = event.utterance, block >= 1, event.start != nil, event.end != nil else {
                throw Self.invalid
            }
            if event.kind == "utterance" {
                guard event.source != nil else { throw Self.invalid }
                utterances += 1
            } else {
                guard event.translation != nil else { throw Self.invalid }
                translations += 1
            }
        case "speaker_window", "speaker_match", "recognition_review":
            break
        case "end":
            guard Self.validTerminal(event, schema: schema), let duration = event.end,
                  try Self.sample(duration) >= samples, schema == 1 || event.endSample != nil else {
                throw Self.invalid
            }
            terminal = event
        default:
            throw Self.invalid
        }
        samples = greatest
        sequence = event.seq
    }

    init(_ handle: FileHandle, schema: Int) throws {
        let decoder = JSONDecoder()
        while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
                guard fragment.count + end - start < Self.maxLine else { throw Self.invalid }
                fragment.append(bytes[start..<end])
                if end == bytes.endIndex { break }
                guard let event = try? decoder.decode(SessionEvent.self, from: fragment) else { throw Self.invalid }
                try accept(event, schema: schema)
                fragment.removeAll(keepingCapacity: true)
                start = end + 1
            }
        }
        // A complete final JSON object lacking only the LF is a real event.
        if !fragment.isEmpty, (try? JSONSerialization.jsonObject(with: fragment, options: .fragmentsAllowed)) != nil {
            guard let event = try? decoder.decode(SessionEvent.self, from: fragment) else { throw Self.invalid }
            try accept(event, schema: schema)
            fragment.removeAll()
            needsNewline = true
        }
        guard terminal == nil || fragment.isEmpty else { throw Self.invalid }
    }
}

@MainActor
extension SessionStorage {
    private static let unsafeSession = JimakuError("セッションの保存状態を確認できなかった．", failureReason: "storage_failure")

    private static func regularFile(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw unsafeSession
        }
        return info
    }

    private static func requireNoEnd(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.appendingPathComponent("end.json").path, &info) != 0, errno == ENOENT else {
            throw JimakuError("このセッションはすでに終了しているか，終了状態を確認できない．", failureReason: "invalid_arguments")
        }
    }

    private static func requireUnchanged(_ url: URL, _ original: stat) throws {
        let current = try regularFile(url)
        guard current.st_dev == original.st_dev, current.st_ino == original.st_ino,
              current.st_size == original.st_size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { throw unsafeSession }
    }

    /// Older writers never locked their journals. Recover those only to a new
    /// private snapshot, leaving the original active or incomplete session intact.
    @discardableResult
    static func recover(in source: URL, copyTo destination: URL? = nil, machineReadable: Bool = false,
                        opened: ((String) -> Void)? = nil) throws -> SessionRecoverySummary {
        let directory = source.resolvingSymlinksInPath().standardizedFileURL
        try requireOrdinarySession(directory)
        try requireNoEnd(directory)
        let infoURL = directory.appendingPathComponent("session.json")
        let info = try regularFile(infoURL)
        guard info.st_size <= RecoveryJournal.maxLine else { throw unsafeSession }
        let metadata = try metadata(in: directory, allowLegacy: !machineReadable)
        if machineReadable, UUID(uuidString: metadata.id) == nil { throw unsafeSession }
        let events = directory.appendingPathComponent("events.jsonl")
        let journalInfo = try regularFile(events)
        let mode = destination == nil ? O_RDWR : O_RDONLY
        let fd = open(events.path, mode | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unsafeSession }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                throw JimakuError("このセッションは実行中です．停止してから復旧してください．", failureReason: "session_active")
            }
            throw unsafeSession
        }
        var locked = stat()
        guard fstat(fd, &locked) == 0, locked.st_dev == journalInfo.st_dev, locked.st_ino == journalInfo.st_ino else {
            throw unsafeSession
        }
        try requireNoEnd(directory)
        try requireUnchanged(infoURL, info)
        let audio = directory.appendingPathComponent("audio.caf")
        let audioInfo = metadata.recording ? try regularFile(audio) : nil
        if let destination {
            var existing = stat()
            guard lstat(destination.path, &existing) != 0, errno == ENOENT else {
                throw JimakuError("復旧先には未作成のフォルダを指定してください．", failureReason: "invalid_arguments")
            }
            try requireOrdinarySession(destination)
            let parent = destination.deletingLastPathComponent()
            let temporary = parent.appendingPathComponent(".jimaku-recover-\(UUID().uuidString)", isDirectory: true)
            _ = try SessionDestination.directory(temporary).create(startedAt: Date())
            let files = FileManager.default
            var published = false
            defer { if !published { try? files.removeItem(at: temporary) } }
            var paths = [infoURL, events]
            if audioInfo != nil { paths.append(audio) }
            for url in paths {
                let target = temporary.appendingPathComponent(url.lastPathComponent)
                try files.copyItem(at: url, to: target)
                _ = try regularFile(target)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            }
            try requireUnchanged(infoURL, info)
            try requireUnchanged(events, journalInfo)
            if let audioInfo { try requireUnchanged(audio, audioInfo) }
            try requireNoEnd(directory)
            let copy = try FileHandle(forUpdating: temporary.appendingPathComponent("events.jsonl"))
            defer { try? copy.close() }
            opened?(metadata.id)
            let result = try seal(temporary, metadata: metadata, handle: copy, original: nil)
            try requireOrdinarySession(directory)
            try requireOrdinarySession(destination)
            guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw JimakuError("復旧先に新規フォルダを作成できませんでした．", failureReason: "storage_failure")
            }
            published = true
            return result
        }
        guard metadata.journalLock == "flock" else {
            throw JimakuError("旧版の記録は停止後に --copy-to で新規の復旧先を指定してください．", failureReason: "invalid_arguments")
        }
        opened?(metadata.id)
        return try seal(directory, metadata: metadata, handle: handle, original: journalInfo)
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw unsafeSession }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
    }

    private static func seal(_ directory: URL, metadata: SessionMetadata, handle: FileHandle,
                             original: stat?) throws -> SessionRecoverySummary {
        var journal = try RecoveryJournal(handle, schema: metadata.schema)
        let byteCount = try handle.offset()
        var total = journal.samples
        if metadata.recording {
            let url = directory.appendingPathComponent("audio.caf")
            guard let file = try? AVAudioFile(forReading: url), file.fileFormat.channelCount == 1,
                  file.fileFormat.sampleRate == Double(AudioWindows.sampleRate), file.length >= 0,
                  file.length >= total, journal.terminal == nil || file.length == total else {
                throw JimakuError("録音ファイルと保存済みの区間が一致しないため復旧を中止しました．", failureReason: "storage_failure")
            }
            total = Int(file.length)
        }

        let coverage = merged(journal.coverage)
        var unprocessed = merged(journal.unprocessed)
        let coveredCount = coverage.reduce(0) { $0 + $1.count }
        let unprocessedCount = unprocessed.reduce(0) { $0 + $1.count }
        let missing = unaccountedRanges(samples: total, coverage: coverage, unprocessed: unprocessed)
        // Overlapping coverage and unprocessed intervals contradict each other.
        guard total - coveredCount - unprocessedCount == missing.reduce(0, { $0 + $1.count }),
              journal.terminal == nil || metadata.schema == 1 || missing.isEmpty else { throw RecoveryJournal.invalid }

        let encoder = JSONEncoder()
        var suffix = journal.needsNewline ? Data([10]) : Data()
        func encode(_ event: SessionEvent) throws {
            suffix.append(try encoder.encode(event))
            suffix.append(10)
        }
        let terminal: SessionEvent
        if let existing = journal.terminal {
            terminal = existing
        } else {
            if metadata.schema >= 2 {
                for range in missing {
                    journal.sequence += 1
                    try encode(SessionEvent(
                        kind: "input_unprocessed", seq: journal.sequence,
                        start: seconds(range.lowerBound), end: seconds(range.upperBound),
                        startSample: range.lowerBound, endSample: range.upperBound, reason: "unaccounted_input"
                    ))
                }
                unprocessed = merged(unprocessed + missing)
            }
            terminal = SessionEvent(
                kind: "end", seq: journal.sequence + 1, end: seconds(total),
                endSample: metadata.schema >= 2 ? total : nil,
                reason: "unexpected_termination", status: "failed"
            )
            try encode(terminal)
        }

        // Validate and prepare the marker before touching any bytes in the journal.
        let marker = directory.appendingPathComponent(".end-\(UUID().uuidString)")
        try writePrivate(encoder.encode(terminal), to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        try requireOrdinarySession(directory)
        try requireNoEnd(directory)
        if let original {
            try requireUnchanged(directory.appendingPathComponent("events.jsonl"), original)
        }
        if !journal.fragment.isEmpty {
            let preserved = directory.appendingPathComponent("events.partial-\(UUID().uuidString)")
            try writePrivate(journal.fragment, to: preserved)
            let offset = byteCount - UInt64(journal.fragment.count)
            try handle.truncate(atOffset: offset)
            try handle.seek(toOffset: offset)
        }
        try handle.write(contentsOf: suffix)
        try handle.synchronize()
        let end = directory.appendingPathComponent("end.json")
        guard renamex_np(marker.path, end.path, UInt32(RENAME_EXCL)) == 0 else { throw unsafeSession }
        return SessionRecoverySummary(
            session: metadata.id, status: terminal.status ?? "failed",
            reason: terminal.reason ?? "unexpected_termination", end: seconds(total),
            coverageSeconds: seconds(coveredCount),
            unprocessedSeconds: seconds(unprocessed.reduce(0) { $0 + $1.count }),
            utterances: journal.utterances, translations: journal.translations, inputGaps: journal.gaps,
            unprocessedRanges: unprocessed.count, truncatedBytes: journal.fragment.count
        )
    }
}
