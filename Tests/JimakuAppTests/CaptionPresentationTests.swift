import XCTest
@testable import JimakuApp

final class CaptionPresentationTests: XCTestCase {
    func testRevisionDeadlineTrailsUpdatesUpToBurstLimit() {
        let start = ContinuousClock.now
        var window = CaptionRevisionWindow()

        XCTAssertEqual(window.deferRevision(at: start), start + .milliseconds(150))
        XCTAssertEqual(window.deferRevision(at: start + .milliseconds(40)), start + .milliseconds(190))
        XCTAssertEqual(window.deferRevision(at: start + .milliseconds(130)), start + .milliseconds(250))
        XCTAssertEqual(window.deferRevision(at: start + .milliseconds(230)), start + .milliseconds(250))
    }

    func testPresentingOrClearingRestartsTheRevisionWindow() {
        let start = ContinuousClock.now
        var window = CaptionRevisionWindow()
        _ = window.deferRevision(at: start)

        window.reset()

        let next = start + .milliseconds(130)
        XCTAssertEqual(window.deferRevision(at: next), next + .milliseconds(150))
    }

    func testOnlyVisibleReplacementsAndNewTranslationFade() {
        XCTAssertFalse(CaptionTextTransition.shouldFade(from: "A", to: "AB", finalized: false))
        XCTAssertFalse(CaptionTextTransition.shouldFade(from: "A", to: "A", finalized: true))
        XCTAssertFalse(CaptionTextTransition.shouldFade(from: "A", to: "", finalized: true))
        XCTAssertTrue(CaptionTextTransition.shouldFade(from: "AB", to: "AC", finalized: false))
        XCTAssertTrue(CaptionTextTransition.shouldFade(from: "AB", to: "A", finalized: false))
        XCTAssertTrue(CaptionTextTransition.shouldFade(from: "A", to: "AB", finalized: true))
        XCTAssertTrue(CaptionTextTransition.shouldFade(from: "", to: "訳", finalized: false))
    }
}
