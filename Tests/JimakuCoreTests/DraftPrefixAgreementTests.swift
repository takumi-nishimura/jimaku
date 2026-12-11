import XCTest
@testable import JimakuCore

final class DraftPrefixAgreementTests: XCTestCase {
    func testAgreementDoesNotCommitInsideWordsOrNumbers() {
        var words = DraftPrefixAgreement()
        _ = words.observe("hello wor", requiresPhraseBoundary: false)
        XCTAssertEqual(words.committed, "")
        _ = words.observe("hello world", requiresPhraseBoundary: false)
        XCTAssertEqual(words.committed, "hello")

        var numbers = DraftPrefixAgreement()
        _ = numbers.observe("The total is 12", requiresPhraseBoundary: false)
        _ = numbers.observe("The total is 123", requiresPhraseBoundary: false)
        XCTAssertEqual(numbers.committed, "The total is")
        XCTAssertFalse(numbers.committed.contains("12"))
    }

    func testPhraseBoundaryRequirementSuppressesUnsafeTranslationCommit() {
        var phraseRequired = DraftPrefixAgreement()
        _ = phraseRequired.observe("My father bought me a watch but", requiresPhraseBoundary: true)
        _ = phraseRequired.observe("My father bought me a watch but I", requiresPhraseBoundary: true)
        XCTAssertEqual(phraseRequired.committed, "")

        var wordBoundaryAllowed = DraftPrefixAgreement()
        _ = wordBoundaryAllowed.observe("My father bought me a watch but", requiresPhraseBoundary: false)
        _ = wordBoundaryAllowed.observe("My father bought me a watch but I", requiresPhraseBoundary: false)
        XCTAssertEqual(wordBoundaryAllowed.committed, "My father bought me a watch")
    }

    func testCanonicallyEquivalentUnicodeIsNotExactAgreement() {
        var agreement = DraftPrefixAgreement()
        _ = agreement.observe("cafe\u{301},", requiresPhraseBoundary: false)
        _ = agreement.observe("caf\u{e9},", requiresPhraseBoundary: false)
        XCTAssertEqual(agreement.committed, "")
    }

    func testIncompleteStreamingPrefixIsSuppressedRatherThanMerged() {
        var agreement = DraftPrefixAgreement()
        _ = agreement.observe("My father bought me a watch, but", requiresPhraseBoundary: true)
        _ = agreement.observe("My father bought me a watch, but I", requiresPhraseBoundary: true)
        XCTAssertEqual(agreement.committed, "My father bought me a watch,")

        XCTAssertNil(agreement.enforcingPartial("My"))
        XCTAssertNil(agreement.enforcingPartial("My father"))
        XCTAssertEqual(
            agreement.enforcingPartial("My father bought me a watch, but"),
            "My father bought me a watch, but"
        )
    }

    func testCompletedHypothesisShrinkingToCommittedPrefixDoesNotDuplicateIt() {
        var agreement = DraftPrefixAgreement()
        _ = agreement.observe("My father bought me a watch, but", requiresPhraseBoundary: true)
        _ = agreement.observe("My father bought me a watch, but I", requiresPhraseBoundary: true)
        let committed = agreement.committed

        XCTAssertEqual(agreement.observe("My father", requiresPhraseBoundary: true), committed)
    }

    func testBlockCommitmentsRemainAvailableAfterNextBlockStarts() {
        var agreement = DraftBlockAgreement()
        _ = agreement.observeSource(block: 1, hypothesis: "My father bought me a watch, but")
        _ = agreement.observeSource(block: 1, hypothesis: "My father bought me a watch, but I")
        let committed = "My father bought me a watch,"

        _ = agreement.observeSource(block: 2, hypothesis: "Next block")

        XCTAssertEqual(agreement.committedSource(for: 1), committed)
        XCTAssertNil(agreement.committedSource(for: 2))
    }
}
