import XCTest
@testable import JimakuApp

final class TurnCursorTests: XCTestCase {
    private func input(_ start: Int, count: Int = 1_280, a: Float = 0, b: Float = 0) -> AudioPair {
        AudioPair(start: start, local: Array(repeating: a, count: count), peer: Array(repeating: b, count: count))
    }

    private func response(_ index: Int, _ fields: [String: Any] = [:], id: String = "turns") throws -> TurnCursor.Response {
        var frame: [String: Any] = ["time_sec": Double(index + 1) * 0.08, "vad": [0.1, 0.1],
                                    "p_bins_now": [0.4, 0.1], "p_bins_future": [0.2, 0.7],
                                    "p_now": [0.999, 0.001], "p_future": [0.9, 0.1],
                                    "p_bins": Array(repeating: [0.1, 0.2, 0.3, 0.4], count: 2)]
        frame.merge(fields) { _, new in new }
        let json: [String: Any] = ["type": "prediction", "seq": index, "id": id, "frame": frame]
        return try JSONDecoder().decode(TurnCursor.Response.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func advance(_ cursor: inout TurnCursor, _ fields: [String: Any] = [:], gaps: PairGaps = PairGaps(),
                         stale: Bool = false) throws {
        let position = cursor.position
        _ = try cursor.append(input(position), offset: 0, unobserved: gaps)
        try cursor.predict(response(cursor.summary.predictions, fields), stale: stale)
    }

    func testQuietIsIndependentAndRelativeProbabilitiesCannotOpenOrCloseEitherSide() throws {
        var cursor = TurnCursor()
        for i in 0..<3 {
            try advance(&cursor)
            XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: i != 2, peer: i != 2))
        }
        try advance(&cursor, ["vad": [0.5, 0.01]])
        XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: true, peer: false))
        try advance(&cursor, ["p_bins_now": [0.2, 0.5]])
        XCTAssertEqual(cursor.wait, TurnCursor.Wait())
        try advance(&cursor)
        try advance(&cursor)
        XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: false, peer: true))
        try advance(&cursor)
        XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: false, peer: false))
    }

    func testEnergyHoldsBeforePredictionAndQuietRestartsAfterMissingAudioOrExpiry() throws {
        var cursor = TurnCursor()
        for _ in 0..<3 { try advance(&cursor) }
        let first = input(cursor.position, count: 320, b: 0.01)
        for split in [1, 319] {
            _ = try cursor.append(input(cursor.position, count: split, b: 0.01), offset: 0, unobserved: PairGaps())
        }
        XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: false, peer: true))
        let next = input(cursor.position, count: 960)
        _ = try cursor.append(next, offset: 0, unobserved: PairGaps())
        XCTAssertEqual(try cursor.packet(), first.pcm + next.pcm)
        try cursor.predict(response(3), stale: false)
        for _ in 0..<2 { try advance(&cursor) }
        XCTAssertTrue(cursor.wait.peer)
        try advance(&cursor, gaps: PairGaps(localUntil: cursor.position + 1))
        XCTAssertEqual(cursor.wait, TurnCursor.Wait(local: true, peer: false))
        try advance(&cursor, stale: true)
        XCTAssertEqual(cursor.summary.stale, 1)
        XCTAssertEqual(cursor.wait, TurnCursor.Wait())
        for _ in 0..<3 { try advance(&cursor) }
        XCTAssertFalse(cursor.wait.peer)
        cursor.expire()
        XCTAssertEqual(cursor.wait, TurnCursor.Wait())
    }

    func testNoPartialPredictionOrSilencePaddingAtEnd() throws {
        var cursor = TurnCursor()
        _ = try cursor.append(input(0, count: 1279), offset: 0, unobserved: PairGaps())
        XCTAssertThrowsError(try cursor.packet())
        let pair = input(1279, count: 7)
        let offset = try cursor.append(pair, offset: 0, unobserved: PairGaps())
        XCTAssertEqual(offset, 1)
        let end = TurnCursor.Response(type: "end", id: "turns", seq: nil, frame: nil, frames: 1)
        XCTAssertThrowsError(try cursor.finish(end, samples: 1280))
        try cursor.predict(response(0), stale: false)
        XCTAssertEqual(try cursor.append(pair, offset: offset, unobserved: PairGaps()), 7)
        XCTAssertThrowsError(try cursor.finish(end, samples: 1280))
        let wrong = TurnCursor.Response(type: "end", id: "turns", seq: nil, frame: nil, frames: 2)
        XCTAssertThrowsError(try cursor.finish(wrong, samples: 1286))
        let summary = try cursor.finish(end, samples: 1286)
        XCTAssertEqual(summary.predictions, 1)
        XCTAssertEqual(summary.remainder, 6)
        XCTAssertThrowsError(try cursor.finish(end, samples: 1286))
        XCTAssertThrowsError(try cursor.append(input(1286), offset: 0, unobserved: PairGaps()))
    }

    func testRejectsMismatchedIDSequenceScoreTimestampAndAudioPosition() throws {
        var cursor = TurnCursor()
        XCTAssertThrowsError(try cursor.append(input(1), offset: 0, unobserved: PairGaps()))
        XCTAssertThrowsError(try cursor.predict(response(0), stale: false))
        _ = try cursor.append(input(0), offset: 0, unobserved: PairGaps())
        XCTAssertThrowsError(try cursor.predict(response(1), stale: false))
        XCTAssertThrowsError(try cursor.predict(response(0, id: "bad"), stale: false))
        for bad: [String: Any] in [["time_sec": 0.16], ["vad": [0.1]], ["p_bins_now": [0.4, -0.2]],
                                    ["p_bins": [[0.0], [0.0]]], ["p_now": [0.4, 1.1]]] {
            XCTAssertThrowsError(try cursor.predict(response(0, bad), stale: false))
        }
        XCTAssertEqual(cursor.summary.predictions, 0)
        XCTAssertEqual(cursor.wait, TurnCursor.Wait())
    }
}
