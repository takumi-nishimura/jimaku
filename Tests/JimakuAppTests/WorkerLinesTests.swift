import XCTest
@testable import JimakuApp

final class WorkerLinesTests: XCTestCase {
    private func read(_ data: Data) async throws -> [Data] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        var replies: [Data] = []
        for try await line in WorkerLines.records(try FileHandle(forReadingFrom: file)) {
            replies.append(line)
        }
        return replies
    }

    func testMaximumLengthRecordAndFollowingResponse() async throws {
        let record = Data(repeating: 65, count: 1 << 20)
        let replies = try await read(record + Data("\nOK\n".utf8))
        XCTAssertEqual(replies, [record, Data("OK".utf8)])
    }

    func testRejectsTruncatedLineAndLimitCrossedInTheReadContainingNewline() async throws {
        let oversized = Data(repeating: 65, count: (1 << 20) + 1) + Data([10])
        for sample in [oversized, Data("ready\npartial".utf8)] {
            do {
                _ = try await read(sample)
                XCTFail("Malformed replies must be rejected")
            } catch is JimakuError {}
        }
    }
}
