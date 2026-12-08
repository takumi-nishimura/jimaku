import XCTest
@testable import JimakuCore

final class OfflineUtterancesTests: XCTestCase {
    func testMergesAt420MillisecondsAndPadsWithinRecording() {
        let speech = [800..<16_000, 22_720..<32_000, 38_721..<47_000]
        XCTAssertEqual(
            OfflineUtterances.paddedRanges(speech: speech, sampleCount: 48_000),
            [0..<34_400, 36_321..<48_000]
        )
    }

    func testDurationLimitPreventsMergeAndPaddingMeetsAtMidpoint() {
        let speech = [0..<220_000, 223_201..<240_000]
        XCTAssertEqual(
            OfflineUtterances.paddedRanges(speech: speech, sampleCount: 256_000),
            [0..<221_600, 221_600..<242_400]
        )
    }

    func testSingleLongDetectionIsSplitWithoutDroppingSamples() {
        let speech = [16_000..<480_000]
        XCTAssertEqual(
            OfflineUtterances.paddedRanges(speech: speech, sampleCount: 480_000),
            [13_600..<240_000, 240_000..<464_000, 464_000..<480_000]
        )
        XCTAssertTrue(OfflineUtterances.paddedRanges(speech: [], sampleCount: 480_000).isEmpty)
    }
}
