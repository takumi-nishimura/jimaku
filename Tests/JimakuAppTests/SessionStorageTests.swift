import Foundation
import JimakuCore
import XCTest
@testable import JimakuApp

final class SessionStorageTests: XCTestCase {
    @MainActor
    private func makeStorage(
        in root: URL, name: String = "session", record: Bool = false
    ) throws -> (URL, SessionStorage) {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let storage = try SessionStorage(
            destination: .directory(directory),
            input: "file",
            language: "ja",
            target: nil,
            engine: .whispercpp,
            record: record,
            speakers: false,
            reprocessOf: nil,
            segmentation: nil
        )
        return (directory, storage)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jimaku-storage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func journalEvents(in directory: URL) throws -> [[String: Any]] {
        try String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .map { line in
                let data = Data(line.utf8)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
    }

    @MainActor
    func testGroupedTranslationPreservesOriginalUtteranceRangeInJournal() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)
        for json in [
            #"{"stage":"final","block":1,"revision":1,"start":0,"end":7,"source":"ゆ"}"#,
            #"{"stage":"final","block":2,"revision":2,"start":7,"end":11,"source":"っくり"}"#,
            #"{"stage":"final","block":2,"revision":3,"start":7,"end":11,"source":"っくり","translationStartBlock":1,"translation":"Slowly","translationComplete":true}"#
        ] {
            try storage.append(JSONDecoder().decode(Caption.self, from: Data(json.utf8)))
        }
        try storage.finish(status: "complete")
        let events = try journalEvents(in: directory)
        let translation = try XCTUnwrap(events.first { $0["kind"] as? String == "translation" })
        XCTAssertEqual(translation["translationStartBlock"] as? Int, 1)
        XCTAssertEqual(translation["utterance"] as? Int, 2)
        XCTAssertEqual(translation["translation"] as? String, "Slowly")
        XCTAssertEqual(events.compactMap { $0["source"] as? String }, ["ゆ", "っくり"])
    }

    @MainActor
    func testNewSessionsUseSchemaTwoWithStableProviderIdentity() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)

        let metadata = try SessionStorage.metadata(in: directory)
        XCTAssertEqual(metadata.schema, 2)
        XCTAssertEqual(metadata.provider, "jimaku")
        XCTAssertEqual(metadata.id, storage.id)
        XCTAssertEqual(metadata.engine, "whispercpp")
    }

    @MainActor
    func testSchemaOneAndUnknownSchemasAreRejected() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for schema in [1, 99] {
            let directory = root.appendingPathComponent("schema-\(schema)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let metadata: [String: Any] = [
                "schema": schema,
                "id": "legacy",
                "provider": "jimaku",
                "input": "file",
                "language": "ja",
                "target": "off",
                "engine": "whispercpp",
                "startedAt": "2026-01-01T00:00:00Z",
                "recording": false,
                "speakers": false,
            ]
            let data = try JSONSerialization.data(withJSONObject: metadata)
            try data.write(to: directory.appendingPathComponent("session.json"))
            XCTAssertThrowsError(try SessionStorage.metadata(in: directory)) { error in
                XCTAssertTrue(error.localizedDescription.contains("Unsupported session schema"))
            }
        }
    }

    @MainActor
    func testInputGapRemainsBoundaryPlusMissingSeconds() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)

        try storage.append(Array(repeating: Float(0), count: 16_000))
        try storage.append(SessionEvent(
            kind: "input_gap",
            start: storage.duration,
            missingSeconds: 0.5,
            startSample: 16_000,
            reason: "capture_loss"
        ))

        let event = try XCTUnwrap(journalEvents(in: directory).first { $0["kind"] as? String == "input_gap" })
        XCTAssertEqual(event["start"] as? Double, 1)
        XCTAssertEqual(event["startSample"] as? Int, 16_000)
        XCTAssertEqual(event["missingSeconds"] as? Double, 0.5)
        XCTAssertEqual(event["reason"] as? String, "capture_loss")
        XCTAssertNil(event["end"])
        XCTAssertNil(event["endSample"])
    }

    @MainActor
    func testCompleteEndUsesInputProcessedOnlyWhenCoverageAccountsForInput() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)
        let samples = 32_000

        try storage.append(Array(repeating: Float(0), count: samples))
        try storage.append(SessionEvent(
            kind: "asr_coverage",
            start: 0,
            end: 2,
            startSample: 0,
            endSample: samples
        ))
        let summary = try storage.finish(status: "complete")

        XCTAssertEqual(summary.reason, "input_processed")
        let end = try XCTUnwrap(journalEvents(in: directory).last)
        XCTAssertEqual(end["kind"] as? String, "end")
        XCTAssertEqual(end["status"] as? String, "complete")
        XCTAssertEqual(end["reason"] as? String, "input_processed")
        XCTAssertNil(end["message"])
    }

    @MainActor
    func testCompleteEndExplicitlyRepresentsUnaccountedInput() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)

        try storage.append(Array(repeating: Float(0), count: 32_000))
        let summary = try storage.finish(status: "complete")

        XCTAssertEqual(summary.reason, "unprocessed_input")
        let events = try journalEvents(in: directory)
        let unprocessed = events.filter { $0["kind"] as? String == "input_unprocessed" }
        XCTAssertEqual(unprocessed.count, 1)
        XCTAssertEqual((unprocessed.first?["reason"]) as? String, "unaccounted_input")
        XCTAssertEqual((unprocessed.first?["startSample"]) as? Int, 0)
        XCTAssertEqual((unprocessed.first?["endSample"]) as? Int, 32_000)
        let end = try XCTUnwrap(events.last)
        XCTAssertEqual(end["status"] as? String, "complete")
        XCTAssertEqual(end["reason"] as? String, "unprocessed_input")
    }

    @MainActor
    func testRecoverRefusesActiveWriterAndAlreadyClosedSession() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root, record: true)
        try storage.append(Array(repeating: Float(0.05), count: 16_000))

        XCTAssertThrowsError(try SessionStorage.recover(in: directory)) { error in
            XCTAssertEqual((error as? JimakuError)?.failureReason, "session_active")
        }
        let output = root.appendingPathComponent("snapshot")
        XCTAssertThrowsError(try SessionStorage.recover(in: directory, copyTo: output)) { error in
            XCTAssertEqual((error as? JimakuError)?.failureReason, "session_active")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))

        try storage.finish(status: "complete")
        XCTAssertThrowsError(try SessionStorage.recover(in: directory)) { error in
            XCTAssertEqual((error as? JimakuError)?.failureReason, "invalid_arguments")
        }
    }

    @MainActor
    private func writeInterruptedRecording(at directory: URL) throws {
        try autoreleasepool {
            var storage: SessionStorage? = try SessionStorage(
                destination: .directory(directory),
                input: "microphone",
                language: "ja",
                target: "en",
                engine: .whispercpp,
                record: true,
                speakers: false,
                reprocessOf: nil,
                segmentation: nil
            )
            try storage?.append(Array(repeating: Float(0.1), count: 48_000))
            try storage?.append(SessionEvent(
                kind: "asr_coverage",
                start: 0,
                end: 1,
                startSample: 0,
                endSample: 16_000
            ))
            let caption = try JSONDecoder().decode(
                Caption.self,
                from: Data(#"{"stage":"final","block":1,"revision":1,"start":0,"end":1,"source":"記録済み"}"#.utf8)
            )
            try storage?.append(caption)
            storage = nil
        }
    }

    @MainActor
    func testRecoverTrimsTruncatedTailAccountsForRecordedAudioAndSealsSession() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("interrupted", isDirectory: true)
        try writeInterruptedRecording(at: directory)

        let tornFragment = Data(#"{"kind":"utterance","seq":3"#.utf8)
        let journalHandle = try FileHandle(forWritingTo: directory.appendingPathComponent("events.jsonl"))
        try journalHandle.seekToEnd()
        try journalHandle.write(contentsOf: tornFragment)
        try journalHandle.close()

        let recovered = try SessionStorage.recover(in: directory)
        XCTAssertEqual(recovered.status, "failed")
        XCTAssertEqual(recovered.reason, "unexpected_termination")
        XCTAssertEqual(recovered.end, 3.0, accuracy: 1e-6)
        XCTAssertEqual(recovered.coverageSeconds, 1.0, accuracy: 1e-6)
        XCTAssertEqual(recovered.unprocessedSeconds, 2.0, accuracy: 1e-6)
        XCTAssertEqual(recovered.utterances, 1)
        XCTAssertEqual(recovered.unprocessedRanges, 1)
        XCTAssertEqual(recovered.truncatedBytes, tornFragment.count)
        let preserved = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("events.partial-") }
        XCTAssertEqual(preserved.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(XCTUnwrap(preserved.first))), tornFragment)

        let events = try journalEvents(in: directory)
        XCTAssertEqual(events.compactMap { $0["seq"] as? Int }, [1, 2, 3, 4])
        let unprocessed = try XCTUnwrap(events.first { $0["kind"] as? String == "input_unprocessed" })
        XCTAssertEqual(unprocessed["reason"] as? String, "unaccounted_input")
        XCTAssertEqual(unprocessed["startSample"] as? Int, 16_000)
        XCTAssertEqual(unprocessed["endSample"] as? Int, 48_000)

        let end = try XCTUnwrap(events.last)
        XCTAssertEqual(end["kind"] as? String, "end")
        XCTAssertEqual(end["status"] as? String, "failed")
        XCTAssertEqual(end["reason"] as? String, "unexpected_termination")
        XCTAssertEqual(end["endSample"] as? Int, 48_000)

        let endData = try Data(contentsOf: directory.appendingPathComponent("end.json"))
        let endMarker = try XCTUnwrap(JSONSerialization.jsonObject(with: endData) as? [String: Any])
        XCTAssertEqual(endMarker["seq"] as? Int, 4)
        XCTAssertEqual(endMarker["reason"] as? String, "unexpected_termination")
    }

    @MainActor
    func testRecoverKeepsACompleteFinalEventWithoutLineFeed() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("interrupted")
        try writeInterruptedRecording(at: directory)
        let events = directory.appendingPathComponent("events.jsonl")
        let original = try Data(contentsOf: events)
        try original.dropLast().write(to: events)
        let recovered = try SessionStorage.recover(in: directory)
        XCTAssertEqual(recovered.utterances, 1)
        XCTAssertEqual(recovered.truncatedBytes, 0)
        XCTAssertTrue(try Data(contentsOf: events).starts(with: original))
    }

    @MainActor
    func testOlderWriterCanOnlyBeRecoveredToANewCopy() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("older")
        try writeInterruptedRecording(at: source)
        let info = source.appendingPathComponent("session.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: info)) as? [String: Any])
        metadata.removeValue(forKey: "journalLock")
        try JSONSerialization.data(withJSONObject: metadata).write(to: info)
        let events = source.appendingPathComponent("events.jsonl")
        let original = try Data(contentsOf: events)
        XCTAssertThrowsError(try SessionStorage.recover(in: source))
        let copy = root.appendingPathComponent("recovered")
        let recovered = try SessionStorage.recover(in: source, copyTo: copy)
        XCTAssertEqual(recovered.end, 3.0)
        XCTAssertEqual(try journalEvents(in: copy).last?["kind"] as? String, "end")
        XCTAssertThrowsError(try SessionStorage.recover(in: source, copyTo: copy, opened: { _ in
            XCTFail("An existing destination must be rejected before starting recovery")
        })) { error in
            XCTAssertEqual((error as? JimakuError)?.failureReason, "invalid_arguments")
        }
        XCTAssertEqual(try Data(contentsOf: events), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("end.json").path))
    }

    @MainActor
    func testRecoveryFailuresNeverModifyTheJournalOrPublishAnEnd() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("interrupted")
        try writeInterruptedRecording(at: source)
        let events = source.appendingPathComponent("events.jsonl")
        let original = try Data(contentsOf: events)
        for record in [
            "{broken\n",
            #"{"kind":"utterance","seq":3}"#,
            #"{"kind":"input_gap","seq":4,"startSample":46000}"#,
            #"{"kind":"asr_coverage","seq":3,"startSample":16000,"endSample":50000}"#,
            #"{"kind":"input_unprocessed","seq":3,"startSample":0,"endSample":500}"#,
            #"{"kind":"input_gap","seq":3,"start":1e300}"#,
            #"{"kind":"end","seq":3,"status":"failed","reason":"PRIVATE","end":3,"endSample":48000}"#,
        ] {
            let data = original + Data(record.utf8)
            try data.write(to: events)
            XCTAssertThrowsError(try SessionStorage.recover(in: source), record)
            XCTAssertEqual(try Data(contentsOf: events), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("end.json").path))
        }
        let outside = root.appendingPathComponent("other")
        try original.write(to: outside)
        try FileManager.default.removeItem(at: events)
        try FileManager.default.createSymbolicLink(at: events, withDestinationURL: outside)
        XCTAssertThrowsError(try SessionStorage.recover(in: source))
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    @MainActor
    func testRecoverRestoresMissingEndMarkerWithoutDuplicatingCommittedEndEvent() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (directory, storage) = try makeStorage(in: root)
        try storage.append(Array(repeating: Float(0), count: 16_000))
        try storage.finish(status: "stopped")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("end.json"))

        let recovered = try SessionStorage.recover(in: directory)
        XCTAssertEqual(recovered.status, "stopped")
        XCTAssertEqual(recovered.reason, "user_stop")
        let events = try journalEvents(in: directory)
        XCTAssertEqual(events.filter { $0["kind"] as? String == "end" }.count, 1)
        XCTAssertTrue(FileManager.default.isReadableFile(
            atPath: directory.appendingPathComponent("end.json").path
        ))
    }
}
