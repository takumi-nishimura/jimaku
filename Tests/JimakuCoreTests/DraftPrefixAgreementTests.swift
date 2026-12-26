import XCTest
@testable import JimakuCore

final class DraftPrefixAgreementTests: XCTestCase {
    func testSettledPrefixIsImmediatelyStableAndIncompleteMarkersAreNotCommitted() {
        var agreement = DraftPrefixAgreement()
        XCTAssertEqual(agreement.observeSettled("会議"), "会議")
        XCTAssertEqual(agreement.committed, "会議")
        XCTAssertEqual(agreement.observeSettled("会議 [noise"), "会議 [noise")
        XCTAssertEqual(agreement.committed, "会議")
        XCTAssertEqual(agreement.observeSettled("会議です"), "会議です")
        XCTAssertEqual(agreement.committed, "会議です")
    }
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

    func testPunctuationChangePreservesTheNextClause() {
        XCTAssertEqual(DraftPrefixAgreement.enforcing(
            committed: "The price is $10,",
            hypothesis: "The price is $10. Please pay by Friday, thank you."
        ), "The price is $10, Please pay by Friday, thank you.")
        XCTAssertEqual(DraftPrefixAgreement.enforcing(
            committed: "明日は雨、", hypothesis: "明日は雨。傘を持って、出発。"
        ), "明日は雨、傘を持って、出発。")
    }

    func testDivergentHypothesisDoesNotRepeatCommittedClause() {
        XCTAssertEqual(
            DraftPrefixAgreement.enforcing(
                committed: "My father bought me a watch,",
                hypothesis: "My father bought me the watch, but I was"
            ),
            "My father bought me a watch, but I was"
        )
        XCTAssertEqual(
            DraftPrefixAgreement.enforcing(
                committed: "認識も、翻訳も、",
                hypothesis: "認識も翻訳も、話者分離も。"
            ),
            "認識も、翻訳も、話者分離も。"
        )
        XCTAssertEqual(
            DraftPrefixAgreement.enforcing(
                committed: "My father bought me a watch,",
                hypothesis: "I received a watch from my father, but I was in a hurry."
            ),
            "My father bought me a watch, but I was in a hurry."
        )
    }

    func testIncompleteMultiScalarGraphemePrefixIsSuppressed() {
        var agreement = DraftPrefixAgreement()
        _ = agreement.observe("cafe\u{301} ordered", requiresPhraseBoundary: false)
        _ = agreement.observe("cafe\u{301} ordered quickly", requiresPhraseBoundary: false)
        XCTAssertEqual(agreement.committed, "cafe\u{301}")

        XCTAssertNil(agreement.enforcingPartial("cafe"))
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
