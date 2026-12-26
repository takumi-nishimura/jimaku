import Foundation
import JimakuCore
import XCTest
@testable import JimakuApp

final class SessionStorageTests: XCTestCase {
    @MainActor
    private func makeStorage(in root: URL, name: String = "session") throws -> (URL, SessionStorage) {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let storage = try SessionStorage(
            destination: .directory(directory),
            input: "file",
            language: "ja",
            target: nil,
            engine: .whispercpp,
            record: false,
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
}
