import XCTest
import JimakuCore
@testable import JimakuApp

final class RecordingPassTests: XCTestCase {
    private let rate = AudioWindows.sampleRate

    func testSpeakerCutsUseAbsoluteTokenTimesAndPreservePunctuation() {
        let line = RecordingAttempt.Line(start: 10*rate, stop: 13*rate, text: "確認。 Yes! 次です", speaker: nil)
        let turns = [SpeakerTurn(start: 10, end: 11, speaker: 1),
                     SpeakerTurn(start: 11, end: 12, speaker: nil),
                     SpeakerTurn(start: 12, end: 13, speaker: 2)]
        let tokens = [RecordingPiece.Token(word: "確認", start: 2, end: 2.5),
                      RecordingPiece.Token(word: " Yes", start: 3, end: 3.5),
                      RecordingPiece.Token(word: "次です", start: 4, end: 4.5)]
        let parts = line.split(tokens: tokens, offset: 8*rate, turns: turns)
        XCTAssertEqual(parts.map(\.text), ["確認。 ", "Yes! ", "次です"])
        XCTAssertEqual(parts.map(\.start), [10*rate, 11*rate, 12*rate])
        XCTAssertEqual(parts.last?.stop, line.stop)
        XCTAssertEqual(line.split(tokens: tokens.reversed(), offset: 8*rate, turns: turns).map(\.text), [line.text])
        XCTAssertEqual(line.split(tokens: tokens, offset: 8*rate, turns: []).count, 1)
    }

    func testSingleCharacterAtHandoffDoesNotBecomeAnIsolatedLine() {
        let line = RecordingAttempt.Line(start: 0, stop: 2*rate, text: "あ次です", speaker: nil)
        let turns = [SpeakerTurn(start: 0, end: 1, speaker: 1), SpeakerTurn(start: 1, end: 2, speaker: 2)]
        let tokens = [RecordingPiece.Token(word: "あ", start: 0, end: 0.5),
                      RecordingPiece.Token(word: "次です", start: 1, end: 2)]
        XCTAssertEqual(line.split(tokens: tokens, offset: 0, turns: turns).map(\.text), [line.text])
    }

    func testOnlyContextOverlapsAndFinalSampleIsAccountedFor() throws {
        let plan = try RecordingPlan(window: 24, context: 3)
        let length = 48 * rate + 1
        let regions = plan.regions(total: length)
        XCTAssertEqual(regions.map(\.owned), [0..<(24 * rate), (24 * rate)..<(48 * rate), (48 * rate)..<length])
        XCTAssertEqual(regions[1].input, 21 * rate..<length)
        XCTAssertEqual(regions[0].retries().map(\.input), [0..<(12 * rate), (12 * rate)..<(24 * rate)])
        XCTAssertEqual(regions[2].retries().count, 1)
        XCTAssertTrue(plan.regions(total: 0).isEmpty)
        XCTAssertThrowsError(try RecordingPlan(window: 0, context: 0))
        XCTAssertThrowsError(try RecordingPlan(window: 25, context: 3))
        XCTAssertEqual(RecordingPlan.longForm.regions(total: 3600 * rate + 1).count, 2)
    }

    func testOnlyDigitalSilenceSkipsAnEmptyRetryWithoutUsingNeighbouringContext() {
        let region = RecordingPlan.Region(input: 0..<(30 * rate), owned: (3 * rate)..<(27 * rate))
        var samples = Array(repeating: Float.zero, count: 30 * rate)
        samples[3 * rate - 1] = 1
        samples[27 * rate] = 1
        XCTAssertTrue(region.repairs(warning: "empty", samples: samples).isEmpty)
        XCTAssertEqual(region.repairs(warning: "repetition", samples: samples), region.retries())
        samples[15 * rate] = 1e-9
        XCTAssertEqual(region.repairs(warning: "empty", samples: samples).map(\.owned),
                       [(15 * rate)..<(27 * rate)])
    }

    func testBadAlignmentCannotSilentlyRemoveWordsAndNeverSpillsIntoContext() {
        let region = RecordingPlan.Region(input: 0..<(6 * rate), owned: rate..<(4 * rate))
        let pieces = [RecordingPiece(word: "first", start: 0.9, end: 1.3),
                      RecordingPiece(word: "last", start: 3.4, end: 4.2)]
        let complete = RecordingAttempt(region, reply: .init(speech: .init(text: "first last", language: .english), pieces: pieces))
        XCTAssertTrue(complete.aligned)
        XCTAssertEqual(complete.lines.map(\.span), [16_000..<20_800, 54_400..<64_000])
        let missing = RecordingAttempt(region, reply: .init(speech: .init(text: "first and last", language: .english), pieces: pieces))
        XCTAssertFalse(missing.aligned)
        XCTAssertEqual(missing.lines.map(\.text), ["first and last"])
        XCTAssertEqual(missing.lines.first?.span, region.owned)
    }

    func testRetryRecoveryAndSignalReviewAreIndependentOfCoverage() {
        let region = RecordingPlan.Region(input: 0..<(24 * rate), owned: 0..<(24 * rate))
        let primary = RecordingAttempt(region, reply: .init(speech: .init(text: String(repeating: "反復", count: 8), language: .japanese)))
        let silent = RecordingReply(speech: .init(text: "", language: nil))
        let retries = region.retries()
        let first = RecordingAttempt(retries[0], reply: .init(speech: .init(text: "はい", language: .japanese)))
        let second = RecordingAttempt(retries[1], reply: silent)
        var samples = [Float](repeating: 0, count: region.input.count)
        XCTAssertEqual(primary.warning, "repetition")
        let recovered = RecordingWindow(primary: primary, retries: [first, second], samples: samples)
        XCTAssertTrue(recovered.useRetries)
        XCTAssertTrue(recovered.review.isEmpty)
        samples.replaceSubrange(16 * rate..<17 * rate, with: repeatElement(0.001, count: rate))
        let missed = RecordingWindow(primary: primary, retries: [first, second], samples: samples)
        XCTAssertEqual(missed.review, [16 * rate..<17 * rate])
        XCTAssertFalse(RecordingWindow(primary: primary, retries: [second], samples: samples).useRetries)
    }

    func testBoundaryEditsRequireBothContextDecodesAndUniqueSpelling() {
        func attempt(_ left: Bool, _ text: String, _ untrimmed: String) -> RecordingAttempt {
            let region = left ? RecordingPlan.Region(input: 0..<64_000, owned: 0..<48_000)
                              : RecordingPlan.Region(input: 32_000..<96_000, owned: 48_000..<96_000)
            let piece = RecordingPiece(word: text, start: left ? 2 : 1, end: left ? 3 : 2)
            return RecordingAttempt(region, reply: .init(speech: .init(text: text, language: .japanese),
                                                        pieces: [piece], untrimmed: untrimmed))
        }
        let left = attempt(true, "次に赤", "次に赤い箱を")
        let right = attempt(false, "箱を隣に", "次に赤い箱を隣に")
        XCTAssertEqual(BoundaryEdit.between(left, right), BoundaryEdit(insert: "い", skip: 0))
        let duplicated = attempt(true, "次に赤い", "次に赤い箱を")
        XCTAssertEqual(BoundaryEdit.between(duplicated, attempt(false, "い箱を", "次に赤い箱を")),
                       BoundaryEdit(insert: "", skip: 1))
        XCTAssertNil(BoundaryEdit.between(duplicated, right))
        XCTAssertNil(BoundaryEdit.between(left, attempt(false, "箱を隣に", "次に白い箱を隣に")))
        XCTAssertNil(BoundaryEdit.between(attempt(true, "はいはい", "はいはいはいはい"),
                                          attempt(false, "はいはい", "はいはいはいはい")))
    }

    func testCoarseMixedLanguageTimestampsCauseAShorterRetryWithoutLosingInput() {
        let input = 0..<(30 * rate)
        let region = RecordingPlan.Region(input: input, owned: (3 * rate)..<(27 * rate))
        let piece = RecordingPiece(word: "会議ですWe", start: 3, end: 13, suspect: true)
        let attempt = RecordingAttempt(region, reply: .init(speech: .init(text: piece.word, language: .japanese), pieces: [piece]))
        XCTAssertEqual(attempt.warning, "suspect_timing")
        let retries = region.alignmentRetries([Float](repeating: 0, count: input.count))
        XCTAssertEqual(retries.first?.input.lowerBound, input.lowerBound)
        XCTAssertEqual(retries.last?.input.upperBound, input.upperBound)
        XCTAssertEqual(retries.reduce(0) { $0 + $1.owned.count }, region.owned.count)
        for (a, b) in zip(retries, retries.dropFirst()) {
            XCTAssertEqual(a.owned.upperBound, b.owned.lowerBound)
            XCTAssertEqual(a.input.upperBound, b.input.lowerBound)
        }
    }

    @MainActor
    func testOverlapIsUnknownAndNewModelCallHasFreshLabels() async {
        let lines: [RecordingAttempt.Line] = [
            .init(start: 0, stop: 32_000, text: "one", speaker: 1),
            .init(start: 16_000, stop: 48_000, text: "two", speaker: 2)
        ]
        let turns = RecordingPass.turns(lines, window: 0)
        XCTAssertEqual(turns.map(\.speaker), [1, nil, 2])
        XCTAssertEqual(turns.map(\.start), [0, 1, 2])
        XCTAssertEqual(turns.map(\.end), [1, 2, 3])
        XCTAssertNotEqual(RecordingPass.turns(lines, window: 1).first?.speaker, 1)
    }
}
