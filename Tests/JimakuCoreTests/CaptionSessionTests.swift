import Foundation
import XCTest
@testable import JimakuCore

final class CaptionSessionTests: XCTestCase {
    private func audio(_ seconds: Double, amplitude: Float = 0.1) -> [Float] {
        Array(repeating: amplitude, count: Int(seconds * Double(AudioWindows.sampleRate)))
    }

    private func immediateTranslationSettings() -> CaptionTranslationSettings {
        CaptionTranslationSettings(
            draftThrottleInterval: 0,
            draftMinimumCharacterDelta: 0,
            partialPublishInterval: 0
        )
    }

    func testSilenceDoesNotScheduleInference() {
        var windows = AudioWindows()
        XCTAssertTrue(windows.append(audio(4, amplitude: 0)).isEmpty)
        XCTAssertTrue(windows.finish().isEmpty)
    }

    func testQuietContinuationExtendsConfirmedSpeechWithoutOpeningNoiseOnlyTurns() {
        let phrase = audio(0.3, amplitude: 0.009)
        let pause = audio(0.3, amplitude: 0)
        let quiet = audio(0.08, amplitude: 0.004)
        let end = audio(1, amplitude: 0)
        let sequence = phrase + pause + quiet + pause + phrase + end
        var ordinary = AudioWindows(enableDrafts: false)
        XCTAssertEqual(ordinary.append(sequence).count, 2)
        var duplex = AudioWindows(enableDrafts: false, bridgeQuietSpeech: true)
        XCTAssertEqual(duplex.append(sequence).count, 1)
        XCTAssertTrue(duplex.finish().isEmpty)
        var noise = AudioWindows(enableDrafts: false, bridgeQuietSpeech: true)
        XCTAssertTrue(noise.append(audio(3, amplitude: 0.004)).isEmpty)
        XCTAssertTrue(noise.finish().isEmpty)
        var steady = AudioWindows(enableDrafts: false, bridgeQuietSpeech: true)
        let closed = steady.append(phrase + audio(3, amplitude: 0.004))
        XCTAssertEqual(closed.count, 1)
        XCTAssertTrue(steady.finish().isEmpty)
    }

    func testCannedClosingPhraseIsNotBlacklistedWithoutNonSpeechEvidence() {
        XCTAssertEqual(
            CaptionTextFilter.clean("ご視聴ありがとうございました。"),
            "ご視聴ありがとうございました。"
        )
    }

    func testLongSpeechCarriesAudioAcrossNonOverlappingFinalSpans() {
        var windows = AudioWindows()
        let input = windows.append(audio(18))
        let finals = (input + windows.finish()).filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 3)
        guard finals.count == 3 else { return }

        let firstBoundary = Int(7.8 * Double(AudioWindows.sampleRate))
        let secondBoundary = Int(15.6 * Double(AudioWindows.sampleRate))

        XCTAssertTrue(finals[0].retainsTail)
        XCTAssertEqual(finals[0].span, 0..<firstBoundary)
        XCTAssertGreaterThan(finals[0].audioEnd, finals[0].span.upperBound)

        XCTAssertTrue(finals[1].retainsTail)
        XCTAssertLessThan(finals[1].audioStart, finals[1].span.lowerBound)
        XCTAssertGreaterThan(finals[1].audioEnd, finals[1].span.upperBound)
        XCTAssertEqual(finals[0].span.upperBound, finals[1].span.lowerBound)
        XCTAssertEqual(finals[1].span, firstBoundary..<secondBoundary)

        XCTAssertFalse(finals[2].retainsTail)
        XCTAssertLessThan(finals[2].audioStart, finals[2].span.lowerBound)
        XCTAssertEqual(finals[1].span.upperBound, finals[2].span.lowerBound)
        XCTAssertEqual(finals[2].span.upperBound, 18 * AudioWindows.sampleRate)

        let block1Drafts = input.filter { $0.stage == .draft && $0.block == 1 }
        XCTAssertEqual(block1Drafts.count, 8)
        XCTAssertTrue(block1Drafts.allSatisfy { $0.audioStart == 0 && $0.span.lowerBound == 0 })
        XCTAssertEqual(block1Drafts.last?.samples.count, Int(7.8 * Double(AudioWindows.sampleRate)))
        XCTAssertTrue(input.filter { $0.stage == .draft }.allSatisfy {
            $0.samples.count <= 9 * AudioWindows.sampleRate
        })
        XCTAssertEqual(input.filter { $0.stage == .draft }.map(\.span.upperBound), [
            Int(0.6 * Double(AudioWindows.sampleRate)),
            Int(1.2 * Double(AudioWindows.sampleRate)),
            Int(1.8 * Double(AudioWindows.sampleRate)),
            Int(2.8 * Double(AudioWindows.sampleRate)),
            Int(3.8 * Double(AudioWindows.sampleRate)),
            Int(4.8 * Double(AudioWindows.sampleRate)),
            Int(6.3 * Double(AudioWindows.sampleRate)),
            Int(7.8 * Double(AudioWindows.sampleRate)),
            Int(10.5 * Double(AudioWindows.sampleRate)),
            Int(12.0 * Double(AudioWindows.sampleRate)),
            Int(13.5 * Double(AudioWindows.sampleRate)),
            Int(15.0 * Double(AudioWindows.sampleRate)),
            Int(16.5 * Double(AudioWindows.sampleRate)),
        ])
    }

    func testClosingSilenceIsMeasuredFromRawSpeechEndWithoutHangoverPadding() {
        var windows = AudioWindows()
        XCTAssertTrue(windows.append(audio(1.0) + audio(0.48, amplitude: 0)).filter { $0.stage == .final }.isEmpty)
        let events = windows.append(audio(0.02, amplitude: 0))
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals[0].diagnostics?.closeReason, .silence)
        XCTAssertEqual(finals[0].diagnostics?.closingSilence, 8_000)
        XCTAssertEqual(finals[0].diagnostics?.speechStart, 0)
        XCTAssertEqual(finals[0].diagnostics?.speechEnd, AudioWindows.sampleRate)
        XCTAssertEqual(finals[0].diagnostics?.decisionPosition, Int(1.5 * Double(AudioWindows.sampleRate)))
    }

    func testNaturalPauseShorterThanDefaultSilenceBudgetDoesNotSplitSpeech() {
        var windows = AudioWindows()
        let events = windows.append(audio(0.6) + audio(0.3, amplitude: 0) + audio(0.6))
        XCTAssertTrue(events.filter { $0.stage == .final }.isEmpty)
        let finals = windows.finish().filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 1)
    }

    func testTerminalPunctuationDraftClosesAfterShortSilence() {
        var windows = AudioWindows()
        XCTAssertFalse(windows.append(audio(0.6)).isEmpty)
        windows.updateDraftEndpoint(block: 1, source: "これで終わりです。", audioEnd: 9_600)
        XCTAssertTrue(windows.append(audio(0.22, amplitude: 0)).filter { $0.stage == .final }.isEmpty)
        let events = windows.append(audio(0.02, amplitude: 0))
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals[0].diagnostics?.closeReason, .terminalPunctuation)
        XCTAssertEqual(finals[0].diagnostics?.closingSilence, 3_840)
        XCTAssertEqual(finals[0].diagnostics?.decisionPosition, Int(0.84 * Double(AudioWindows.sampleRate)))
    }

    func testNonTerminalAndStaleDraftPunctuationDoNotShortenClosing() {
        var windows = AudioWindows()
        XCTAssertFalse(windows.append(audio(0.6)).isEmpty)
        windows.updateDraftEndpoint(block: 1, source: "まだ続きます", audioEnd: 9_600)
        XCTAssertTrue(windows.append(audio(0.24, amplitude: 0)).filter { $0.stage == .final }.isEmpty)

        var stale = AudioWindows()
        XCTAssertFalse(stale.append(audio(0.6) + audio(0.5, amplitude: 0) + audio(0.6)).isEmpty)
        stale.updateDraftEndpoint(block: 1, source: "前の文です。", audioEnd: 9_600)
        XCTAssertTrue(stale.append(audio(0.24, amplitude: 0)).filter { $0.stage == .final }.isEmpty)
    }

    func testLateTerminalDraftEvidenceFallsBackToDefaultClosing() {
        var windows = AudioWindows()
        XCTAssertFalse(windows.append(audio(0.6)).isEmpty)
        XCTAssertTrue(windows.append(audio(0.3, amplitude: 0)).filter { $0.stage == .final }.isEmpty)

        // The shortened 0.24s decision point has already passed. A terminal
        // result arriving now must not move the close decision retroactively.
        windows.updateDraftEndpoint(block: 1, source: "これで終わりです。", audioEnd: 9_600)
        XCTAssertTrue(windows.append(audio(0.1, amplitude: 0)).filter { $0.stage == .final }.isEmpty)
        let events = windows.append(audio(0.1, amplitude: 0))
        XCTAssertEqual(events.filter { $0.stage == .final }.count, 1)
    }

    func testOutdatedOrReplacedDraftPunctuationDoesNotShortenClosing() {
        var outdated = AudioWindows()
        XCTAssertFalse(outdated.append(audio(0.6)).isEmpty)
        outdated.updateDraftEndpoint(block: 1, source: "一区切りです。", audioEnd: 9_600)
        XCTAssertFalse(outdated.append(audio(0.7)).isEmpty)
        XCTAssertTrue(outdated.append(audio(0.24, amplitude: 0)).filter { $0.stage == .final }.isEmpty)

        var replaced = AudioWindows()
        XCTAssertFalse(replaced.append(audio(0.6)).isEmpty)
        replaced.updateDraftEndpoint(block: 1, source: "一区切りです。", audioEnd: 9_600)
        XCTAssertFalse(replaced.append(audio(0.6)).isEmpty)
        replaced.updateDraftEndpoint(block: 1, source: "しかし話は続き", audioEnd: 19_200)
        XCTAssertTrue(replaced.append(audio(0.24, amplitude: 0)).filter { $0.stage == .final }.isEmpty)
    }

    func testForcedBoundaryUsesNearbyLowEnergyPause() {
        var windows = AudioWindows()
        let pauseStart = Int(7.2 * Double(AudioWindows.sampleRate))
        let pauseEnd = pauseStart + Int(0.2 * Double(AudioWindows.sampleRate))
        let input = audio(7.2) + audio(0.2, amplitude: 0) + audio(1.6)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard finals.count == 2 else { return }
        let first = finals[0]
        let continuation = finals[1]
        XCTAssertFalse(first.retainsTail)
        XCTAssertGreaterThanOrEqual(first.span.upperBound, pauseStart)
        XCTAssertLessThanOrEqual(first.span.upperBound, pauseEnd)
        XCTAssertNotEqual(first.span.upperBound, Int(7.8 * Double(AudioWindows.sampleRate)))
        XCTAssertEqual(first.span.upperBound, continuation.span.lowerBound)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
        XCTAssertEqual(first.diagnostics?.forcedBoundaryFallback, Int(7.8 * Double(AudioWindows.sampleRate)))
        XCTAssertFalse(continuation.retainsTail)
        XCTAssertEqual(continuation.audioStart, continuation.span.lowerBound)
    }

    func testConfidentForcedPauseSplitsAudioSampleAccurately() {
        var windows = AudioWindows()
        let pauseStart = Int(7.2 * Double(AudioWindows.sampleRate))
        let pauseEnd = pauseStart + Int(0.2 * Double(AudioWindows.sampleRate))
        let input = audio(7.2, amplitude: 0.2) + audio(0.2, amplitude: 0) + audio(1.6, amplitude: 0.3)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard finals.count == 2 else { return }
        let first = finals[0]
        let continuation = finals[1]

        XCTAssertFalse(first.retainsTail)
        XCTAssertTrue(first.requiresWholeWindowDecoding)
        XCTAssertEqual(first.audioEnd, first.span.upperBound)
        XCTAssertGreaterThanOrEqual(first.span.upperBound, pauseStart)
        XCTAssertLessThanOrEqual(first.span.upperBound, pauseEnd)
        XCTAssertEqual(first.span.upperBound, continuation.span.lowerBound)
        XCTAssertEqual(first.audioEnd, continuation.audioStart)
        XCTAssertEqual(continuation.audioStart, continuation.span.lowerBound)
        XCTAssertTrue(continuation.requiresWholeWindowDecoding)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
    }

    func testForcedPauseAtFallbackSampleStillReportsForcedPause() {
        var windows = AudioWindows()
        let input = audio(7.7, amplitude: 0.2) + audio(0.2, amplitude: 0) + audio(1.1, amplitude: 0.3)
        let finals = (windows.append(input) + windows.finish()).filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard let first = finals.first else { return }

        XCTAssertFalse(first.retainsTail)
        XCTAssertTrue(first.requiresWholeWindowDecoding)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
        XCTAssertEqual(first.diagnostics?.forcedBoundaryFallback, Int(7.8 * Double(AudioWindows.sampleRate)))
    }

    func testOverlappedContinuationAfterHardSplitDoesNotInheritWholeWindowDecoding() {
        var windows = AudioWindows()
        let input = audio(7.2, amplitude: 0.2) + audio(0.2, amplitude: 0) + audio(9.0, amplitude: 0.3)
        let finals = (windows.append(input) + windows.finish()).filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 3)
        guard finals.count == 3 else { return }

        XCTAssertTrue(finals[0].requiresWholeWindowDecoding)
        XCTAssertTrue(finals[1].requiresWholeWindowDecoding)
        XCTAssertTrue(finals[1].retainsTail)
        XCTAssertFalse(finals[2].requiresWholeWindowDecoding)
        XCTAssertLessThan(finals[2].audioStart, finals[2].span.lowerBound)
    }

    func testMinimalCleanPauseWithQuietEdgesSplitsAudioSampleAccurately() {
        var windows = AudioWindows()
        let input = audio(7.2, amplitude: 0.2) +
            audio(0.02, amplitude: 0.008) +
            audio(0.1, amplitude: 0) +
            audio(0.04, amplitude: 0.008) +
            audio(1.64, amplitude: 0.3)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard finals.count == 2 else { return }

        XCTAssertFalse(finals[0].retainsTail)
        XCTAssertEqual(finals[0].span.upperBound, Int(7.27 * Double(AudioWindows.sampleRate)))
        XCTAssertEqual(finals[0].audioEnd, finals[0].span.upperBound)
        XCTAssertEqual(finals[1].audioStart, finals[1].span.lowerBound)
        XCTAssertEqual(finals[0].audioEnd, finals[1].audioStart)
    }

    func testRepeatedConfidentForcedPausesSplitEveryBoundarySampleAccurately() {
        var windows = AudioWindows()
        let input = audio(7.2, amplitude: 0.2) +
            audio(0.2, amplitude: 0) +
            audio(7.1, amplitude: 0.3) +
            audio(0.2, amplitude: 0) +
            audio(1.6, amplitude: 0.25)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 3)
        guard finals.count == 3 else { return }
        let first = finals[0]
        let second = finals[1]
        let third = finals[2]

        XCTAssertFalse(first.retainsTail)
        XCTAssertFalse(second.retainsTail)
        XCTAssertEqual(first.audioEnd, first.span.upperBound)
        XCTAssertEqual(second.audioStart, second.span.lowerBound)
        XCTAssertEqual(second.audioEnd, second.span.upperBound)
        XCTAssertEqual(first.span.upperBound, second.span.lowerBound)
        XCTAssertEqual(second.span.upperBound, third.span.lowerBound)
        XCTAssertEqual(third.audioStart, third.span.lowerBound)
    }

    func testShortLowEnergyPauseKeepsRetainedTailFallback() {
        var windows = AudioWindows()
        let input = audio(7.2, amplitude: 0.2) + audio(0.12, amplitude: 0) + audio(1.68, amplitude: 0.3)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard finals.count == 2 else { return }
        let first = finals[0]
        let continuation = finals[1]

        XCTAssertTrue(first.retainsTail)
        XCTAssertFalse(first.requiresWholeWindowDecoding)
        XCTAssertGreaterThan(first.audioEnd, first.span.upperBound)
        XCTAssertEqual(first.span.upperBound, continuation.span.lowerBound)
        XCTAssertLessThan(continuation.audioStart, continuation.span.lowerBound)
        XCTAssertLessThan(continuation.audioStart, first.audioEnd)
        XCTAssertFalse(continuation.requiresWholeWindowDecoding)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
    }

    func testNoisyLowEnergyPauseKeepsRetainedTailFallback() {
        var windows = AudioWindows()
        let input = audio(7.2, amplitude: 0.2) + audio(0.2, amplitude: 0.008) + audio(1.6, amplitude: 0.3)
        let events = windows.append(input) + windows.finish()
        let finals = events.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        guard finals.count == 2 else { return }
        let first = finals[0]
        let continuation = finals[1]

        XCTAssertTrue(first.retainsTail)
        XCTAssertGreaterThan(first.audioEnd, first.span.upperBound)
        XCTAssertLessThan(continuation.audioStart, continuation.span.lowerBound)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
    }

    func testCleanPauseForcedBoundaryFinalsLoseNoBoundaryWordsAndDoNotDuplicate() async {
        let session = CaptionSession(
            recognizer: BoundaryAmplitudeRecognizer(), translator: nil, enableDrafts: false
        )
        let input = audio(7.2, amplitude: 0.2) + audio(0.2, amplitude: 0) + audio(1.6, amplitude: 0.3)
        await session.append(input)
        await session.finish()

        var finals: [Caption] = []
        for await event in session.events {
            if let caption = caption(event), caption.stage == .final {
                finals.append(caption)
            }
        }
        XCTAssertEqual(finals.map(\.source), ["left", "right"])
    }

    func testDraftCadenceAdaptsAsUtteranceGetsLonger() {
        var windows = AudioWindows()
        let drafts = windows.append(audio(8.9)).filter { $0.stage == .draft }
        XCTAssertEqual(drafts.map(\.span.upperBound), [
            Int(0.6 * Double(AudioWindows.sampleRate)),
            Int(1.2 * Double(AudioWindows.sampleRate)),
            Int(1.8 * Double(AudioWindows.sampleRate)),
            Int(2.8 * Double(AudioWindows.sampleRate)),
            Int(3.8 * Double(AudioWindows.sampleRate)),
            Int(4.8 * Double(AudioWindows.sampleRate)),
            Int(6.3 * Double(AudioWindows.sampleRate)),
            Int(7.8 * Double(AudioWindows.sampleRate)),
        ])
    }

    func testForcedContinuationDraftUsesRetainedAudioAtSplitAndKeepsLaterCadence() throws {
        var windows = AudioWindows(previewForcedContinuations: true)
        let speech = audio(7.2) + audio(0.6, amplitude: 0.2) + audio(1.2, amplitude: 0.3)
        let events = windows.append(speech)
        let final = try XCTUnwrap(events.first { $0.stage == .final })
        let initialDraft = try XCTUnwrap(events.last)
        XCTAssertEqual(initialDraft.stage, .draft)
        XCTAssertEqual(initialDraft.block, final.block + 1)
        XCTAssertEqual(initialDraft.span, 124_800..<144_000)
        XCTAssertEqual(initialDraft.audioStart, 115_200)
        XCTAssertEqual(final.span.upperBound, initialDraft.span.lowerBound)
        XCTAssertEqual(final.audioEnd, initialDraft.audioEnd)
        XCTAssertTrue(initialDraft.samples.elementsEqual(speech.suffix(28_800)))

        XCTAssertTrue(windows.append(audio(1.48)).isEmpty)
        let nextDraft = try XCTUnwrap(windows.append(audio(0.02)).first)
        XCTAssertEqual(nextDraft.stage, .draft)
        XCTAssertEqual(nextDraft.span, 124_800..<168_000)
        XCTAssertEqual(nextDraft.audioStart, initialDraft.audioStart)
    }

    func testForcedContinuationPreviewsPreserveSilenceClosesAndDraftOptOut() {
        var windows = AudioWindows(previewForcedContinuations: true)
        XCTAssertTrue(windows.append(audio(10, amplitude: 0)).isEmpty)
        let events = windows.append(audio(1.6) + audio(0.8, amplitude: 0))
        XCTAssertEqual(events.map(\.stage), [.draft, .draft, .final])
        XCTAssertTrue(events.allSatisfy { $0.block == 1 && !$0.hasBoundaryContext })
        XCTAssertTrue(windows.finish().isEmpty)

        var finalOnly = AudioWindows(enableDrafts: false, previewForcedContinuations: true)
        XCTAssertEqual(finalOnly.append(audio(9)).map(\.stage), [.final])
    }

    func testForcedContinuationDraftAndFinalKeepBoundaryWordsInOrder() async {
        let session = CaptionSession(
            recognizer: BoundaryWordRecognizer(), translator: nil, previewForcedContinuations: true
        )
        let previewPublished = expectation(description: "Continuation draft published without additional audio")
        let collected = Task {
            var captions: [Caption] = []
            for await event in session.events {
                guard case let .caption(caption) = event else { continue }
                captions.append(caption)
                if caption.block == 2 && caption.stage == .draft {
                    previewPublished.fulfill()
                }
            }
            return captions
        }

        await session.append(audio(9))
        await fulfillment(of: [previewPublished], timeout: 2)
        await session.append(audio(0.4) + audio(0.8, amplitude: 0))
        await session.finish()
        let captions = await collected.value

        XCTAssertEqual(captions.map(\.block), [1, 2, 2])
        XCTAssertEqual(captions.map(\.stage), [.final, .draft, .final])
        XCTAssertEqual(captions.map(\.source), ["a good", "thing and", "thing and you"])
        XCTAssertEqual(captions.filter { $0.stage == .final }.map(\.source).joined(separator: " "), "a good thing and you")
        XCTAssertEqual(captions.map(\.start), [0, 7.8, 7.8])
        XCTAssertEqual(captions.map(\.revision), [1, 2, 3])
    }

    func testPendingDraftIsReplacedWhileRecognitionIsBusy() async {
        let recognizer = FirstDraftGatedRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)

        await session.append(audio(0.6))
        await recognizer.waitUntilStarted()
        await session.append(audio(0.6))
        await session.append(audio(0.6))
        await recognizer.releaseFirst()
        await recognizer.waitUntilSecondDraft()
        await session.finish()
        for await _ in session.events {}

        let calls = await recognizer.calls
        XCTAssertEqual(calls.filter { $0.stage == .draft }.map(\.audioEnd), [
            Int(0.6 * Double(AudioWindows.sampleRate)),
            Int(1.8 * Double(AudioWindows.sampleRate)),
        ])
    }

    func testDisabledDraftsRecognizesOnlyFinals() async {
        let recognizer = ScriptedRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil, enableDrafts: false)

        await session.append(audio(1.6) + audio(0.8, amplitude: 0))
        await session.finish()

        var stages: [CaptionStage] = []
        for await event in session.events {
            if let caption = caption(event) {
                stages.append(caption.stage)
            }
        }
        XCTAssertEqual(stages, [.final])
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.final])
    }

    func testCaptionSessionUsesTerminalDraftPunctuationToCloseAfterShortSilence() async {
        let recognizer = PunctuationEndpointRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        XCTAssertEqual(draft?.source, "これで終わりです。")

        await session.append(audio(0.24, amplitude: 0))
        for _ in 0..<20 {
            if await recognizer.submitted.contains(.final) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft, .final])

        await session.finish()
        while await events.next() != nil {}
    }

    func testWithinBlockOverlapRequiresWholeEnglishWordsOnBothSides() {
        for (previous, current, length) in [
            ("This is a good thing", "thing continues here", 5),
            ("カメラにフィルムを入れ", "入れます", 2),
            ("This is it", "it continues", 0), ("hello wo", "rld continues", 0),
            ("認識結果は違います", "違う文章です", 0), ("hello wor", "world continues", 0),
            ("We breathe", "the air", 0), ("This car", "carpet is blue", 0),
            ("Cost 1234", "234 units", 0), ("I can't", "n't wait", 0),
        ] {
            XCTAssertEqual(BoundaryTextReconciler.duplicatedPrefixCharacterCount(
                previous: previous, current: current
            ), length)
        }
    }

    func testLateDraftAgreementCannotClaimAudioAfterTheForcedSplit() async throws {
        let recognizer = BlockTextRecognizer(
            finals: ["First clause", "second clause continues"],
            draft: "First clause second clause continues"
        )
        let translator = DictionaryTranslator(translations: [
            recognizer.draft: "First clause, second clause, continues",
            recognizer.finals[0]: "First clause.",
            recognizer.finals[1]: "Second clause continues.",
        ])
        let session = CaptionSession(
            recognizer: recognizer, translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()
        await session.append(audio(1.8) + audio(0.4, amplitude: 0) + audio(4.3)
            + audio(0.16, amplitude: 0) + audio(0.7))
        _ = await nextCaption(&events)
        _ = await nextCaption(&events)
        await session.append(audio(1.5))
        let draft = await nextCaption(&events)
        let translated = await nextCaption(&events)
        XCTAssertNil(draft?.committedSource)
        XCTAssertNil(translated?.committedTranslation)
        await session.append(audio(0.14))
        await session.finish()
        var finals: [Caption] = []
        while let event = await events.next() {
            if let value = caption(event), value.stage == .final, value.translationComplete {
                finals.append(value)
            }
        }
        XCTAssertEqual(finals.map(\.source), recognizer.finals)
        XCTAssertEqual(finals.compactMap(\.translation), ["First clause.", "Second clause continues."])
        XCTAssertEqual(try XCTUnwrap(finals.first).end, 6.58, accuracy: 0.001)
    }

    func testForcedBoundaryPreservesRepeatedWordsOwnedByAdjacentSpans() async {
        for words in [
            ["Thank you.", "Thank you. Next question."],
            ["It is very", "very important"],
            ["はい。", "はい。次の質問です。"],
        ] {
            let session = CaptionSession(recognizer: BlockTextRecognizer(finals: words), translator: nil)
            await session.append(audio(9))
            await session.append(audio(0.4) + audio(0.8, amplitude: 0))
            await session.finish()
            var finals: [Caption] = []
            for await event in session.events {
                if let caption = caption(event), caption.stage == .final { finals.append(caption) }
            }
            XCTAssertEqual(finals.map(\.source), words)
            XCTAssertEqual(finals.first?.end, finals.last?.start)
        }
    }

    func testForcedBoundaryDraftsPreserveRepetitionsInTheirOwnSpan() async throws {
        let recognizer = OverlappingBoundaryRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(9.0))
        var firstFinal: Caption?
        while firstFinal == nil {
            let next = await nextCaption(&events)
            if next?.stage == .final, next?.block == 1 { firstFinal = next }
        }
        XCTAssertEqual(firstFinal?.source, "This is a good thing")

        await session.append(audio(1.5))
        var firstDraft: Caption?
        while firstDraft == nil {
            let next = await nextCaption(&events)
            if next?.stage == .draft, next?.block == 2 { firstDraft = next }
        }
        XCTAssertEqual(firstDraft?.source, "thing continues here")
        XCTAssertNil(firstDraft?.committedSource)

        await session.append(audio(1.5))
        var secondDraft: Caption?
        while secondDraft == nil {
            let next = await nextCaption(&events)
            if next?.stage == .draft, next?.block == 2, next?.revision != firstDraft?.revision {
                secondDraft = next
            }
        }
        XCTAssertEqual(secondDraft?.source, "thing continues here")
        XCTAssertEqual(secondDraft?.committedSource, "thing continues")

        await session.append(audio(0.5, amplitude: 0))
        await session.finish()
        var secondFinal: Caption?
        while secondFinal == nil {
            let next = await nextCaption(&events)
            if next?.stage == .final, next?.block == 2 { secondFinal = next }
        }
        XCTAssertEqual(secondFinal?.source, "thing continues here")
        while await events.next() != nil {}
    }

    func testNaturalBoundaryDoesNotReconcileLookalikeOverlapText() async {
        let recognizer = NaturalOverlapRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        await session.append(audio(0.6) + audio(0.5, amplitude: 0) + audio(0.6))
        await session.finish()

        var finals: [Caption] = []
        for await event in session.events {
            if let caption = caption(event), caption.stage == .final {
                finals.append(caption)
            }
        }
        XCTAssertEqual(finals.map(\.source), ["This is a good thing", "thing continues here"])
    }

    func testForcedCompletionKeepsRetainedTailAtConfidentPause() async throws {
        let recognizer = BoundaryCompletionRecognizer()
        let recorder = WindowRecorder()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: nil,
            enableDrafts: false,
            completeEnglishForcedBoundaries: true,
            onFinalWindow: { window in recorder.record(window) }
        )
        let input = audio(7.2, amplitude: 0.2) +
            audio(0.02, amplitude: 0.008) +
            audio(0.1, amplitude: 0) +
            audio(0.04, amplitude: 0.008) +
            audio(1.64, amplitude: 0.3)
        await session.append(input)
        await session.finish()
        for await _ in session.events {}

        let finals = recorder.snapshot().filter { $0.stage == .final }
        let first = try XCTUnwrap(finals.first)
        XCTAssertTrue(first.retainsTail)
        XCTAssertEqual(first.span.upperBound, Int(7.28 * Double(AudioWindows.sampleRate)))
        XCTAssertGreaterThan(first.audioEnd, first.span.upperBound)
        XCTAssertEqual(first.diagnostics?.closeReason, .forcedPause)
    }

    func testSpokenTranslationJoinsAForcedSplitWithoutChangingOriginalCaptions() async throws {
        let source = ["箱を持ち上げて，ゆ", "っくりと移動してください．"]
        for speak in [false, true] {
            let translator = ImmediateTranslator()
            let session = CaptionSession(
                recognizer: BlockTextRecognizer(finals: source), translator: translator,
                enableDrafts: false,
                translationSettings: .init(translateDrafts: false, joinForcedTranslations: speak)
            )
            await session.appendOffline(audio(10))
            await session.finish()
            var originals: [Caption] = []
            var spoken: [Caption] = []
            for await event in session.events {
                if case let .failure(error) = event { XCTFail(error.message) }
                guard case let .caption(caption) = event else { continue }
                if caption.translationComplete { spoken.append(caption) } else { originals.append(caption) }
            }
            let calls = await translator.calls
            XCTAssertEqual(originals.map(\.source), source)
            XCTAssertEqual(originals.first?.end, originals.last?.start)
            XCTAssertEqual(calls.map(\.source), speak ? [source.joined()] : source)
            XCTAssertEqual(spoken.map(\.block), speak ? [2] : [1, 2])
            XCTAssertEqual(spoken.compactMap(\.translationStartBlock), speak ? [1] : [])
            let last = try XCTUnwrap(spoken.last)
            XCTAssertEqual(try JSONDecoder().decode(Caption.self, from: JSONEncoder().encode(last)), last)
        }
    }

    func testSpokenTranslationFlushesAtEOFAndDoesNotCrossLanguagesOrSentenceEnds() async {
        for (first, second, expected) in [
            ("Do not", nil, ["Do not"]),
            ("Do not", "open it.", ["Do not open it."]),
            ("Do not.", "Open it.", ["Do not.", "Open it."]),
            ("Keep this", "次です", ["Keep this", "次です"]),
        ] as [(String, String?, [String])] {
            let translator = ImmediateTranslator()
            let recognizer = BilingualRecognizer { window in
                let text = window.block == 1 ? first : second ?? ""
                return DetectedSpeech(text: text, language: text == "次です" ? .japanese : .english)
            }
            let session = CaptionSession(
                detecting: recognizer, translators: [.english: translator, .japanese: translator],
                enableDrafts: false, incrementalRecognition: true, translationSettings: .init(joinForcedTranslations: true)
            )
            await session.appendOffline(audio(9))
            let atLimit = await translator.calls
            XCTAssertEqual(atLimit.count, first.hasSuffix(".") ? 1 : 0)
            if second != nil { await session.appendOffline(audio(1)) }
            await session.finish()
            for await event in session.events {
                if case let .failure(error) = event { XCTFail(error.message) }
            }
            let calls = await translator.calls
            XCTAssertEqual(calls.map(\.source), expected)
        }
    }

    func testForcedCompletionTrimsImmediateDraftAndFinalWithOrWithoutTranslation() async {
        for translate in [false, true] {
            let recognizer = BoundaryCompletionRecognizer()
            let translator = ImmediateTranslator()
            let session = CaptionSession(
                recognizer: recognizer, translator: translate ? translator : nil,
                previewForcedContinuations: true,
                completeEnglishForcedBoundaries: true,
                translationSettings: CaptionTranslationSettings(translateDrafts: false)
            )
            let preview = expectation(description: "Continuation draft before any further audio")
            let firstTranslation = translate ? expectation(description: "Translation before next final") : nil
            let collected = Task {
                var captions: [Caption] = []
                for await event in session.events {
                    if case let .failure(failure) = event { XCTFail(failure.message) }
                    guard case let .caption(caption) = event else { continue }
                    captions.append(caption)
                    if caption.block == 2 && caption.stage == .draft { preview.fulfill() }
                    if caption.block == 1 && caption.translationComplete { firstTranslation?.fulfill() }
                }
                return captions
            }

            await session.append(audio(9))
            await fulfillment(of: [preview] + [firstTranslation].compactMap { $0 }, timeout: 2)
            await session.append(audio(0.4) + audio(0.8, amplitude: 0))
            await session.finish()

            let captions = await collected.value
            let sources = captions.filter { $0.translation == nil }
            XCTAssertEqual(sources.map(\.block), [1, 2, 2])
            XCTAssertEqual(sources.map(\.stage), [.final, .draft, .final])
            XCTAssertEqual(sources.map(\.source), ["That is a good thing,", "and we agree.", "and we agree."])
            XCTAssertEqual(sources.map(\.start), [0, 8.1, 8.1])
            XCTAssertEqual(sources.map(\.end), [8.1, 9, 9.64])
            XCTAssertEqual(sources.map(\.sourceLanguage), [nil, nil, nil])
            let continuationWindows = await recognizer.windows.filter { $0.block == 2 }
            XCTAssertEqual(continuationWindows.map(\.audioStart), [115_200, 115_200])
            XCTAssertEqual(continuationWindows.map(\.span.lowerBound), [129_600, 129_600])

            let calls = await translator.calls
            XCTAssertEqual(calls.map(\.source), translate ? ["That is a good thing,", "and we agree."] : [])
            XCTAssertEqual(calls.map(\.context), translate ? ["", "That is a good thing,"] : [])
        }
    }

    func testForcedCompletionAcceptsJapaneseContinuation() async {
        let recognizer = BoundaryCompletionRecognizer(firstLanguage: .japanese)
        let session = CaptionSession(
            recognizer: recognizer, translator: nil,
            previewForcedContinuations: true,
            completeForcedBoundaries: true
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(9))
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.source, "それは良いですが、")

        await session.finish()
        while await events.next() != nil {}
    }

    func testCausalReprocessCompletesEnglishAndJapaneseAfterNaturalClose() async {
        for language in [CaptionLanguage.english, .japanese] {
            let recognizer = BoundaryCompletionRecognizer(firstLanguage: language)
            let session = CaptionSession(
                detecting: recognizer, translators: [:],
                previewForcedContinuations: true,
                completeEnglishForcedBoundaries: true
            )
            await session.appendOffline(audio(10, amplitude: 0))
            await session.appendOffline(audio(1.2) + audio(0.8, amplitude: 0))
            await session.appendOffline(audio(9))
            await session.appendOffline(audio(0.4) + audio(0.8, amplitude: 0))
            await session.finish()

            var sources: [Caption] = []
            for await event in session.events {
                if let source = caption(event) { sources.append(source) }
            }
            let completed = await recognizer.completed
            XCTAssertEqual(completed, [2])
            XCTAssertEqual(sources.map(\.sourceLanguage), [language, language, language])
            XCTAssertEqual(sources.map(\.stage), [.final, .final, .final])
            XCTAssertEqual(sources.map(\.source), language == .english
                ? ["First sentence.", "That is a good thing,", "and we agree."]
                : ["最初の文です。", "それは良いですが、", "次も確認します。"])
            XCTAssertEqual(sources.dropFirst().first?.end, sources.last?.start)
        }
    }

    func testPresegmentedAudioDoesNotRequestForcedCompletion() async {
        let recognizer = BoundaryCompletionRecognizer()
        let session = CaptionSession(
            detecting: recognizer, translators: [:],
            previewForcedContinuations: true,
            completeEnglishForcedBoundaries: true
        )
        await session.appendFinalUtterance(audio(14.3), block: 1, start: 20 * AudioWindows.sampleRate)
        await session.finish()

        var events = session.events.makeAsyncIterator()
        let final = await nextCaption(&events)
        let end = await nextTerminalEvent(&events)
        let completed = await recognizer.completed
        XCTAssertEqual(final?.source, "First sentence.")
        XCTAssertEqual(final?.start, 20)
        XCTAssertEqual(final?.end, 34.3)
        XCTAssertNil(end)
        XCTAssertTrue(completed.isEmpty)
    }

    func testSoftPauseClosesAfterSoftMaximumButNotEarly() {
        var windows = AudioWindows()
        // Short 1.5s speech + 0.30s silence: before the soft-maximum path the
        // explicit 0.50s closing budget must not close early.
        let early = windows.append(audio(1.5) + audio(0.30, amplitude: 0) + audio(2.2))
        XCTAssertTrue(early.filter { $0.stage == .final }.isEmpty)

        // Now total elapsed >= 3.5s (4.0s). A 0.36s silence exceeds the explicit
        // 0.26s soft closing budget and must close cleanly at the clause boundary.
        let closed = windows.append(audio(0.36, amplitude: 0))
        let finals = closed.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 1)
        XCTAssertFalse(finals[0].retainsTail)
    }

    func testContextualRecognizerReceivesPriorFinalPromptAndFiltersNonSpeech() async {
        let recognizer = RecordingContextualRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)

        // Block 1: real speech
        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        // Block 2: pure non-speech hallucination "[Music]" -> must NOT poison asrContext
        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        // Block 3: real speech -> should still receive Block 1's prompt
        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        await session.finish()

        var captions: [Caption] = []
        for await event in session.events {
            if case let .caption(c) = event { captions.append(c) }
        }

        let calls = await recognizer.calls
        let finalPrompts = calls.filter { $0.stage == .final }.map(\.prompt)
        XCTAssertEqual(finalPrompts.count, 3)
        XCTAssertEqual(finalPrompts[0], "")
        XCTAssertEqual(finalPrompts[1], "First sentence confirmed.")
        XCTAssertEqual(finalPrompts[2], "First sentence confirmed.")

        let block2Captions = captions.filter { $0.block == 2 }
        XCTAssertTrue(block2Captions.allSatisfy { $0.source.isEmpty })
        XCTAssertEqual(CaptionTextFilter.clean("[Music] ♪"), "")
        XCTAssertEqual(CaptionTextFilter.clean("[BLANK_AUDIO] Hello world (Music)"), "Hello world")
        XCTAssertEqual(
            CaptionTextFilter.clean("Using a magnifying glass to study the United States, the United States, the United States, the United States, the United States,"),
            "Using a magnifying glass to study the United States,"
        )
        XCTAssertEqual(
            CaptionTextFilter.clean("これはテストです。これはテストです。これはテストです。これはテストです。"),
            "これはテストです。"
        )
    }

    func testAdaptiveNoiseFloorClosesSpeechOverSteadyBackgroundNoise() {
        var windows = AudioWindows()
        let events = windows.append(
            audio(2.0, amplitude: 0.01) +
            audio(2.0, amplitude: 0.1) +
            audio(2.0, amplitude: 0.01)
        )
        let finals = events.filter { $0.stage == .final }
        let speechFinals = finals.filter { $0.span.upperBound > Int(3.5 * Double(AudioWindows.sampleRate)) }
        XCTAssertEqual(speechFinals.count, 1)
        guard let speechFinal = speechFinals.first else { return }
        XCTAssertFalse(speechFinal.retainsTail)
        let duration = Double(speechFinal.span.count) / Double(AudioWindows.sampleRate)
        XCTAssertGreaterThan(duration, 1.8)
        XCTAssertLessThan(duration, 3.0)
        // Remaining background noise should not have an open block when finishing.
        XCTAssertTrue(windows.finish().isEmpty)
    }

    func testFinalReplacesDraftAndFreedTranslationCannotReturnAnOldRevision() async {
        let recognizer = ScriptedRecognizer()
        let translator = DelayedTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(1.64))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        XCTAssertEqual(draft?.source, "This is the draft.")

        await session.append(audio(3.5) + audio(0.72, amplitude: 0))
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.source, "This is the corrected text.")
        XCTAssertEqual(final?.block, draft?.block)
        XCTAssertGreaterThan(final?.revision ?? 0, draft?.revision ?? 0)
        XCTAssertGreaterThan(final?.end ?? 0, draft?.end ?? 0)
        await translator.releaseDraft()
        await session.finish()

        let translated = await nextCaption(&events)
        XCTAssertEqual(translated?.translation, "確定訳")
        XCTAssertEqual(translated?.revision, final?.revision)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testDraftTranslationFinishingAfterNewerDraftASRIsDeliveredWithMonotonicRevision() async {
        let recognizer = SequenceRecognizer(
            drafts: ["First draft.", "First draft continues."],
            finalText: "First draft complete."
        )
        let translator = GatedDraftTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft1 = await nextCaption(&events)
        XCTAssertEqual(draft1?.stage, .draft)
        XCTAssertEqual(draft1?.source, "First draft.")
        XCTAssertNil(draft1?.translation)

        await translator.waitUntilStarted("First draft.")

        // While draft1 translation is still running, a newer ASR draft arrives in the same open block.
        await session.append(audio(0.7))
        let draft2 = await nextCaption(&events)
        XCTAssertEqual(draft2?.stage, .draft)
        XCTAssertEqual(draft2?.block, draft1?.block)
        XCTAssertEqual(draft2?.source, "First draft continues.")
        XCTAssertNil(draft2?.translation)
        XCTAssertGreaterThan(draft2?.revision ?? 0, draft1?.revision ?? 0)

        // Release draft1 translation: it must be delivered with monotonic revision > draft2.revision.
        await translator.release("First draft.", translation: "暫定訳1")
        let translated1 = await nextCaption(&events)
        XCTAssertEqual(translated1?.stage, .draft)
        XCTAssertEqual(translated1?.block, draft1?.block)
        XCTAssertEqual(translated1?.source, "First draft.")
        XCTAssertEqual(translated1?.translation, "暫定訳1")
        XCTAssertGreaterThan(translated1?.revision ?? 0, draft2?.revision ?? 0)

        // Next queued draft translation (draft2) runs and also delivers monotonically.
        await translator.waitUntilStarted("First draft continues.")
        await translator.release("First draft continues.", translation: "暫定訳2")
        let translated2 = await nextCaption(&events)
        XCTAssertEqual(translated2?.stage, .draft)
        XCTAssertEqual(translated2?.block, draft1?.block)
        XCTAssertEqual(translated2?.source, "First draft continues.")
        XCTAssertEqual(translated2?.translation, "暫定訳2")
        XCTAssertGreaterThan(translated2?.revision ?? 0, translated1?.revision ?? 0)

        await session.finish()
        let finalCaption = await nextCaption(&events)
        XCTAssertEqual(finalCaption?.stage, .final)
        XCTAssertEqual(finalCaption?.source, "First draft complete.")

        await translator.waitUntilStarted("First draft complete.")
        await translator.release("First draft complete.", translation: "確定訳")
        let finalTranslated = await nextCaption(&events)
        XCTAssertEqual(finalTranslated?.stage, .final)
        XCTAssertEqual(finalTranslated?.translation, "確定訳")
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testStreamingTranslatorEmitsPartialsBeforeFinal() async throws {
        let recognizer = ScriptedRecognizer()
        let translator = MockStreamingTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draftASR = await nextCaption(&events)
        XCTAssertEqual(draftASR?.stage, .draft)
        XCTAssertNil(draftASR?.translation)

        let draftPartial1 = await nextCaption(&events)
        XCTAssertEqual(draftPartial1?.stage, .draft)
        XCTAssertEqual(draftPartial1?.translation, "暫定")
        XCTAssertGreaterThan(draftPartial1?.revision ?? 0, draftASR?.revision ?? 0)

        let draftPartial2 = await nextCaption(&events)
        XCTAssertEqual(draftPartial2?.stage, .draft)
        XCTAssertEqual(draftPartial2?.translation, "暫定訳")
        XCTAssertGreaterThan(draftPartial2?.revision ?? 0, draftPartial1?.revision ?? 0)

        let draftFinal = await nextCaption(&events)
        XCTAssertEqual(draftFinal?.stage, .draft)
        XCTAssertEqual(draftFinal?.translation, "暫定訳です")
        XCTAssertGreaterThan(draftFinal?.revision ?? 0, draftPartial2?.revision ?? 0)

        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        await session.finish()

        let finalASR = await nextCaption(&events)
        XCTAssertEqual(finalASR?.stage, .final)
        XCTAssertNil(finalASR?.translation)

        let finalPartial1 = await nextCaption(&events)
        XCTAssertEqual(finalPartial1?.stage, .final)
        XCTAssertEqual(finalPartial1?.translation, "確定")
        XCTAssertGreaterThan(finalPartial1?.revision ?? 0, finalASR?.revision ?? 0)

        let finalDone = await nextCaption(&events)
        XCTAssertEqual(finalDone?.stage, .final)
        XCTAssertEqual(finalPartial1?.translationComplete, false)
        XCTAssertEqual(finalDone?.translation, "確定訳です")
        XCTAssertEqual(finalDone?.translationComplete, true)
        XCTAssertGreaterThan(finalDone?.revision ?? 0, finalPartial1?.revision ?? 0)
        let stream = [draftASR, draftPartial1, draftPartial2, draftFinal, finalASR, finalPartial1, finalDone]
        let wire = try stream.map { try JSONEncoder().encode(XCTUnwrap($0)) }
        let messages = try wire.map { try JSONDecoder().decode(Caption.self, from: $0) }
        XCTAssertEqual(messages.filter(\.translationComplete).compactMap(\.translation), ["確定訳です"])
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(wire.last)) as? [String: Any])
        XCTAssertEqual(old.removeValue(forKey: "translationComplete") as? Bool, true)
        let legacy = try JSONDecoder().decode(Caption.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertFalse(legacy.translationComplete)


        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testOfflineInputWaitsForFinalsWithoutDraftsOrBacklog() async {
        let session = CaptionSession(recognizer: ScriptedRecognizer(), translator: MockStreamingTranslator())
        let utterance = audio(1.2) + audio(0.8, amplitude: 0)
        for _ in 0..<20 {
            await session.appendOffline(utterance)
        }
        await session.finish()

        var completed: [Int] = []
        for await event in session.events {
            if case .failure(let failure) = event { XCTFail(failure.message) }
            if let caption = caption(event) {
                XCTAssertEqual(caption.stage, .final)
                if caption.translationComplete { completed.append(caption.block) }
            }
        }
        XCTAssertEqual(completed, Array(1...20))
    }

    func testPresegmentedUtteranceEmitsOneFinalAtItsRecordingOffset() async {
        let recognizer = RecordingContextualRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        await session.appendFinalUtterance(audio(14.3), block: 1, start: 20 * AudioWindows.sampleRate)
        await session.finish()

        var events = session.events.makeAsyncIterator()
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.start, 20)
        XCTAssertEqual(final?.end, 34.3)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
        let calls = await recognizer.calls
        XCTAssertEqual(calls.map(\.stage), [.final])
    }

    func testDisablingTranslationPartialsEmitsOneCompletedTranslation() async throws {
        let session = CaptionSession(
            recognizer: ScriptedRecognizer(),
            translator: MockStreamingTranslator(),
            emitTranslationPartials: false,
            translationSettings: immediateTranslationSettings()
        )
        await session.append(audio(1.2) + audio(0.8, amplitude: 0))
        await session.finish()

        var translations: [String] = []
        for await event in session.events {
            if let caption = caption(event), caption.stage == .final, let translation = caption.translation {
                let data = try JSONEncoder().encode(caption)
                XCTAssertTrue(try JSONDecoder().decode(Caption.self, from: data).translationComplete)
                translations.append(translation)
            }
        }
        XCTAssertEqual(translations, ["確定訳です"])
    }

    func testStreamingDraftPartialsIgnoredAfterFinalClosesBlock() async {
        let recognizer = ScriptedRecognizer()
        let translator = GatedStreamingTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        await translator.waitUntilDraftStarted()

        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        let finalASR = await nextCaption(&events)
        XCTAssertEqual(finalASR?.stage, .final)

        // Draft translator now emits a stale partial and completes after final closed the block.
        await translator.releaseDraft()
        await session.finish()

        let finalPartial = await nextCaption(&events)
        XCTAssertEqual(finalPartial?.stage, .final)
        XCTAssertEqual(finalPartial?.translation, "確定途中")

        let finalDone = await nextCaption(&events)
        XCTAssertEqual(finalDone?.stage, .final)
        XCTAssertEqual(finalDone?.translation, "確定訳")
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testStopReusesRecognitionForAnIdenticalSpanWhenDraftDecodingIsFinalEquivalent() async {
        let recognizer = StageIndependentRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()
        await session.append(audio(1.2))
        let draft = await nextCaption(&events)
        await session.finish()
        let final = await nextCaption(&events)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
        XCTAssertEqual(draft?.stage, .draft)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(draft?.source, final?.source)
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft])
    }

    func testNaturalCloseReusesDraftWhenOnlyTrailingSilenceFollows() async {
        let recognizer = StageIndependentRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        XCTAssertEqual(draft?.end, 0.6)

        await session.append(audio(0.5, amplitude: 0))
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.end, 0.84)
        XCTAssertEqual(final?.source, draft?.source)
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft])

        await session.finish()
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testFinalWindowObserverSeesCloseDiagnosticsEvenWhenRecognitionIsReused() async {
        let recognizer = StageIndependentRecognizer()
        let recorder = WindowRecorder()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: nil,
            onFinalWindow: { window in recorder.record(window) }
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.5, amplitude: 0))
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)

        let finals = recorder.snapshot().filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals[0].diagnostics?.closeReason, .terminalPunctuation)
        XCTAssertEqual(finals[0].diagnostics?.closingSilence, 3_840)
        XCTAssertEqual(finals[0].diagnostics?.speechEnd, 9_600)
        XCTAssertEqual(finals[0].diagnostics?.decisionPosition, 13_440)
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft])

        await session.finish()
        while await events.next() != nil {}
    }

    func testNaturalCloseDoesNotReuseDraftWhenSpeechContinuesAfterDraft() async {
        let recognizer = StageIndependentRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)

        await session.append(audio(0.2) + audio(0.5, amplitude: 0))
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft, .final])

        await session.finish()
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testStopDoesNotPromoteDraftResultWhenDecodingDependsOnStage() async {
        let recognizer = ScriptedRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()
        await session.append(audio(1.2))
        let draft = await nextCaption(&events)
        await session.finish()
        let final = await nextCaption(&events)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
        XCTAssertEqual(draft?.stage, .draft)
        XCTAssertEqual(draft?.source, "This is the draft.")
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.source, "This is the corrected text.")
        let submitted = await recognizer.submitted
        XCTAssertEqual(submitted, [.draft, .final])
    }

    func testOnTimingCallbackFiresForRecognitionAndTranslation() async {
        let recognizer = ScriptedRecognizer()
        let translator = ImmediateTranslator()
        let recorder = TimingRecorder()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings(),
            onTiming: { timing in
                recorder.record(timing)
            }
        )

        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        await session.finish()
        for await _ in session.events {}

        let timings = recorder.snapshot()
        let recognitions = timings.filter { $0.kind == .recognition }
        let translations = timings.filter { $0.kind == .translation }
        XCTAssertFalse(recognitions.isEmpty)
        XCTAssertFalse(translations.isEmpty)
        XCTAssertTrue(timings.allSatisfy { $0.block == 1 && $0.audioSeconds > 0 && $0.elapsedSeconds >= 0 })
    }

    func testTranslationUsesPriorFinalsForBothDraftAndFinal() async {
        let finals = [
            "The team has returned to the river.",
            "The flood exposed a layer of clay.",
            "They came back the next morning.",
            "The bank was still unstable.",
            "They moved the sensor farther inland.",
        ]
        let draft = "The bank was"
        let recognizer = BlockTextRecognizer(finals: finals, draft: draft)
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        for source in finals.prefix(3) {
            await session.append(utterance)
            let recognized = await nextCaption(&events)
            let translated = await nextCaption(&events)
            XCTAssertEqual(recognized?.stage, .final)
            XCTAssertEqual(recognized?.source, source)
            XCTAssertEqual(translated?.translation, "訳: \(source)")
        }

        await session.append(audio(0.6))
        let recognizedDraft = await nextCaption(&events)
        let translatedDraft = await nextCaption(&events)
        XCTAssertEqual(recognizedDraft?.stage, .draft)
        XCTAssertEqual(recognizedDraft?.source, draft)
        XCTAssertEqual(translatedDraft?.translation, "訳: \(draft)")
        await session.append(audio(0.8, amplitude: 0))
        await session.append(utterance)
        await session.finish()
        while await events.next() != nil {}

        let calls = await translator.calls
        XCTAssertEqual(calls.map(\.source), [finals[0], finals[1], finals[2], draft, finals[3], finals[4]])
        XCTAssertEqual(calls.map(\.context), [
            "",
            finals[0],
            "\(finals[0])\n\(finals[1])",
            "\(finals[0])\n\(finals[1])\n\(finals[2])",
            "\(finals[0])\n\(finals[1])\n\(finals[2])",
            "\(finals[1])\n\(finals[2])\n\(finals[3])",
        ])
    }

    func testTranslationContextDropsAnOlderBlockWhenItWouldExceedTheLengthLimit() async {
        let first = (0..<30).map { "older\($0)" }.joined(separator: " ")
        let second = (0..<26).map { "recent\($0)" }.joined(separator: " ")
        let recognizer = BlockTextRecognizer(finals: [first, second, "We should check the proof."])
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )

        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        await session.append(utterance + utterance + utterance)
        await session.finish()
        for await _ in session.events {}

        let calls = await translator.calls
        XCTAssertEqual(calls.map(\.context), ["", first, second])
    }

    func testTranslationContextResetsAfterLongSilence() async {
        let recognizer = BlockTextRecognizer(finals: ["Check the coolant.", "The show is starting.", "Take a seat."])
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )

        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        await session.append(utterance + audio(14, amplitude: 0) + utterance + utterance)
        await session.finish()
        for await _ in session.events {}

        let calls = await translator.calls
        XCTAssertEqual(calls.map(\.context), ["", "", "The show is starting."])
    }

    func testAutomaticTranslationPinsFirstDetectedLanguageDuringContinuousSpeech() async {
        let recognizer = BilingualRecognizer()
        let toJapanese = ImmediateTranslator()
        let toEnglish = ImmediateTranslator()
        let session = CaptionSession(
            detecting: recognizer,
            translators: [.english: toJapanese, .japanese: toEnglish],
            translationSettings: immediateTranslationSettings()
        )

        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        await session.append(utterance + utterance + utterance + utterance)
        await session.finish()
        var finals: [Int: Caption] = [:]
        for await event in session.events {
            if case let .caption(caption) = event, caption.stage == .final {
                finals[caption.block] = caption
            }
        }

        let english = await toJapanese.calls
        let japanese = await toEnglish.calls
        let sources = [
            "The meeting is starting.",
            "資料を配ります。",
            "Please take a seat.",
            "Bonjour.",
        ]
        XCTAssertEqual(english.map(\.source), sources)
        XCTAssertEqual(english.map(\.context), [
            "",
            sources[0],
            "\(sources[0])\n\(sources[1])",
            "\(sources[0])\n\(sources[1])\n\(sources[2])",
        ])
        XCTAssertTrue(japanese.isEmpty)
        XCTAssertEqual(finals[1]?.sourceLanguage, .english)
        XCTAssertEqual(finals[2]?.sourceLanguage, .english)
        XCTAssertEqual(finals[3]?.sourceLanguage, .english)
        XCTAssertEqual(finals[4]?.sourceLanguage, .english)
        XCTAssertEqual(finals[4]?.translation, "訳: Bonjour.")
    }

    func testAutomaticTranslationKeepsPinnedLanguageForGrowingDraft() async {
        let recognizer = BilingualRecognizer { window in
            if window.span.count < Int(0.8 * Double(AudioWindows.sampleRate)) {
                return DetectedSpeech(text: "Early English guess.", language: .english)
            }
            return DetectedSpeech(text: "資料を配ります。", language: .japanese)
        }
        let session = CaptionSession(detecting: recognizer, translators: [:])
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let first = await nextCaption(&events)
        await session.append(audio(0.6))
        let second = await nextCaption(&events)
        await session.finish()
        while await events.next() != nil {}

        XCTAssertEqual(first?.source, "Early English guess.")
        XCTAssertEqual(first?.sourceLanguage, .english)
        XCTAssertEqual(second?.source, "資料を配ります。")
        XCTAssertEqual(second?.sourceLanguage, .english)
    }

    func testPerUtteranceDetectionSwitchesWithoutLongSilence() async {
        let recognizer = ResettableBilingualRecognizer()
        let session = CaptionSession(
            detecting: recognizer, translators: [:], detectEachUtterance: true, enableDrafts: false
        )
        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        await session.append(utterance + utterance)
        await session.finish()
        var languages: [CaptionLanguage] = []
        for await event in session.events {
            if case let .caption(caption) = event, caption.stage == .final, let language = caption.sourceLanguage {
                languages.append(language)
            }
        }
        let resets = await recognizer.resetCount
        XCTAssertEqual(resets, 2)
        XCTAssertEqual(languages, [.english, .japanese])
    }

    func testAutomaticTranslationRedetectsLanguageAfterLongSilence() async {
        let recognizer = ResettableBilingualRecognizer()
        let toJapanese = ImmediateTranslator()
        let toEnglish = ImmediateTranslator()
        let session = CaptionSession(
            detecting: recognizer,
            translators: [.english: toJapanese, .japanese: toEnglish]
        )

        let utterance = audio(0.6) + audio(0.8, amplitude: 0)
        await session.append(utterance + audio(14, amplitude: 0) + utterance + utterance)
        await session.finish()
        var finals: [Int: Caption] = [:]
        for await event in session.events {
            if case let .caption(caption) = event, caption.stage == .final {
                finals[caption.block] = caption
            }
        }

        let resetCount = await recognizer.resetCount
        XCTAssertEqual(resetCount, 1)
        XCTAssertEqual(finals[1]?.sourceLanguage, .english)
        XCTAssertEqual(finals[2]?.sourceLanguage, .japanese)
        XCTAssertEqual(finals[3]?.sourceLanguage, .japanese)
        let english = await toJapanese.calls
        let japanese = await toEnglish.calls
        XCTAssertEqual(english.map(\.source), ["The meeting is starting."])
        XCTAssertEqual(japanese.map(\.source), ["資料を配ります。", "次の資料を確認します。"])
    }

    func testStreamingRecognizerEmitsDraftPartialsWithMonotonicRevisions() async {
        let recognizer = MockStreamingRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let partial1 = await nextCaption(&events)
        let partial2 = await nextCaption(&events)
        let draftDone = await nextCaption(&events)
        await session.finish()
        let finalCaption = await nextCaption(&events)
        let end = await nextTerminalEvent(&events)

        XCTAssertNil(end)
        XCTAssertEqual(partial1?.stage, .draft)
        XCTAssertEqual(partial1?.source, "Good")
        XCTAssertEqual(partial2?.stage, .draft)
        XCTAssertEqual(partial2?.source, "Good afternoon")
        XCTAssertEqual(draftDone?.stage, .draft)
        XCTAssertEqual(draftDone?.source, "Good afternoon everyone.")
        XCTAssertEqual(finalCaption?.stage, .final)
        XCTAssertLessThan(partial1?.revision ?? 0, partial2?.revision ?? 0)
        XCTAssertLessThan(partial2?.revision ?? 0, draftDone?.revision ?? 0)
    }

    func testNewerDraftCancelsRunningCooperativeDraftTranslation() async {
        let finalText = "First draft complete."
        let recognizer = SequenceRecognizer(
            drafts: ["First draft.", "First draft continues."],
            finalText: finalText
        )
        let translator = CancellationAwareTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft1 = await nextCaption(&events)
        XCTAssertEqual(draft1?.source, "First draft.")
        await translator.waitUntilStarted("First draft.")

        await session.append(audio(0.6))
        let draft2 = await nextCaption(&events)
        XCTAssertEqual(draft2?.source, "First draft continues.")
        await translator.waitUntilCancelled("First draft.")
        await translator.waitUntilStarted("First draft continues.")

        await translator.release("First draft continues.", translation: "最新の暫定訳")
        let translated = await nextCaption(&events)
        XCTAssertEqual(translated?.stage, .draft)
        XCTAssertEqual(translated?.source, "First draft continues.")
        XCTAssertEqual(translated?.translation, "最新の暫定訳")

        await session.append(audio(0.2))
        await session.finish()
        let finalCaption = await nextCaption(&events)
        XCTAssertEqual(finalCaption?.stage, .final)
        await translator.waitUntilStarted(finalText)
        await translator.release(finalText, translation: "確定訳")
        let finalTranslated = await nextCaption(&events)
        XCTAssertEqual(finalTranslated?.stage, .final)
        XCTAssertEqual(finalTranslated?.translation, "確定訳")
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
        let cancelledSources = await translator.cancelled
        XCTAssertEqual(cancelledSources, ["First draft."])
    }

    func testFinalClosingBlockCancelsRunningCooperativeDraftTranslation() async {
        let recognizer = ScriptedRecognizer()
        let translator = CancellationAwareTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )

        await session.append(audio(0.6))
        await translator.waitUntilStarted("This is the draft.")
        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        await translator.waitUntilCancelled("This is the draft.")
        await translator.waitUntilStarted("This is the corrected text.")
        await translator.release("This is the corrected text.", translation: "確定訳")
        await session.finish()

        var finalTranslation: String?
        for await event in session.events {
            guard let caption = caption(event), caption.stage == .final else { continue }
            if let translation = caption.translation {
                finalTranslation = translation
            }
        }
        let cancelledSources = await translator.cancelled
        XCTAssertEqual(cancelledSources, ["This is the draft."])
        XCTAssertEqual(finalTranslation, "確定訳")
    }

    func testFinalOnlyTranslationSkipsDraftRequests() async {
        let finalText = "Final sentence."
        let recognizer = SequenceRecognizer(drafts: ["Draft text"], finalText: finalText)
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: CaptionTranslationSettings(
                translateDrafts: false,
                draftThrottleInterval: 0,
                draftMinimumCharacterDelta: 0,
                partialPublishInterval: 0
            )
        )

        await session.append(audio(0.6))
        await session.append(audio(0.2))
        await session.finish()
        var draftHadTranslation = false
        var finalTranslation: String?
        for await event in session.events {
            guard let caption = caption(event) else { continue }
            if caption.stage == .draft, caption.translation != nil {
                draftHadTranslation = true
            }
            if caption.stage == .final, let translation = caption.translation {
                finalTranslation = translation
            }
        }

        let calls = await translator.calls
        XCTAssertEqual(calls.map(\.source), [finalText])
        XCTAssertFalse(draftHadTranslation)
        XCTAssertEqual(finalTranslation, "訳: \(finalText)")
    }

    func testDraftTranslationThrottleDefersMeaningfulReplacement() async {
        let first = "First draft text"
        let second = "First draft texts are longer"
        let recognizer = SequenceRecognizer(drafts: [first, second], finalText: "Final text.")
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: CaptionTranslationSettings(
                draftThrottleInterval: 0.15,
                draftMinimumCharacterDelta: 1,
                partialPublishInterval: 0
            )
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft1 = await nextCaption(&events)
        XCTAssertEqual(draft1?.source, first)
        let translated1 = await nextCaption(&events)
        XCTAssertEqual(translated1?.translation, "訳: \(first)")
        let firstTranslationAt = ContinuousClock.now

        await session.append(audio(0.6))
        let draft2 = await nextCaption(&events)
        XCTAssertEqual(draft2?.source, second)
        let translated2 = await nextCaption(&events)
        XCTAssertEqual(translated2?.translation, "訳: \(second)")
        let elapsed = firstTranslationAt.duration(to: .now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
        XCTAssertGreaterThanOrEqual(elapsedSeconds, 0.1)

        await session.finish()
        while await events.next() != nil {}
        let calls = await translator.calls
        XCTAssertEqual(Array(calls.map(\.source).prefix(2)), [first, second])
    }

    func testDraftThrottleDoesNotCarryAcrossBlocks() async {
        let recognizer = BlockDraftRecognizer()
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: CaptionTranslationSettings(
                draftThrottleInterval: 60,
                draftMinimumCharacterDelta: 100,
                partialPublishInterval: 0
            )
        )

        var events = session.events.makeAsyncIterator()
        await session.append(audio(0.6))
        let firstDraft = await nextCaption(&events)
        XCTAssertEqual(firstDraft?.source, "First block draft")

        await session.append(audio(0.6) + audio(0.8, amplitude: 0))
        await session.append(audio(0.6))
        var sawSecondDraft = false
        while !sawSecondDraft {
            let next = await nextCaption(&events)
            sawSecondDraft = next?.stage == .draft && next?.source == "Second block draft"
        }
        await session.finish()
        while await events.next() != nil {}

        let calls = await translator.calls
        let sources = calls.map(\.source)
        XCTAssertTrue(sources.contains("First block draft"), "\(sources)")
        XCTAssertTrue(sources.contains("Second block draft"), "\(sources)")
    }

    func testSmallDraftChangeDoesNotStartReplacementTranslation() async {
        let first = "First draft text"
        let second = "First draft texts"
        let finalText = "Final text."
        let recognizer = SequenceRecognizer(drafts: [first, second], finalText: finalText)
        let translator = ImmediateTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: CaptionTranslationSettings(
                draftThrottleInterval: 0,
                draftMinimumCharacterDelta: 12,
                partialPublishInterval: 0
            )
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let firstCaption = await nextCaption(&events)
        XCTAssertEqual(firstCaption?.source, first)
        let firstTranslation = await nextCaption(&events)
        XCTAssertEqual(firstTranslation?.translation, "訳: \(first)")
        await session.append(audio(0.6))
        let secondCaption = await nextCaption(&events)
        XCTAssertEqual(secondCaption?.source, second)

        await session.append(audio(0.2))
        await session.finish()
        while await events.next() != nil {}
        let calls = await translator.calls
        XCTAssertEqual(calls.map(\.source), [first, "First draft text."])
    }

    func testTranslationPartialsAreLimitedToPublishInterval() async {
        let session = CaptionSession(
            recognizer: ScriptedRecognizer(),
            translator: MockStreamingTranslator(),
            translationSettings: CaptionTranslationSettings(
                draftThrottleInterval: 0,
                draftMinimumCharacterDelta: 0,
                partialPublishInterval: 0.12
            )
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        let partial = await nextCaption(&events)
        XCTAssertEqual(partial?.translation, "暫定")
        let completed = await nextCaption(&events)
        XCTAssertEqual(completed?.stage, .draft)
        XCTAssertEqual(completed?.translation, "暫定訳です")

        await session.finish()
        while await events.next() != nil {}
    }

    func testStableSourcePrefixCommitsBeforeFinalAndSurvivesDivergence() async throws {
        let divergentDraft = "My father bought me the watch, but I was"
        let rewrittenFinal = "I was given a watch by my father, but I was late."
        let recognizer = SequenceRecognizer(
            drafts: [
                "My father bought me a watch, but",
                "My father bought me a watch, but I",
                divergentDraft,
            ],
            finalText: rewrittenFinal
        )
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let first = await nextCaption(&events)
        XCTAssertEqual(first?.stage, .draft)
        XCTAssertNil(first?.committedSource)

        await session.append(audio(0.6))
        let second = await nextCaption(&events)
        XCTAssertEqual(second?.stage, .draft)
        let committed = try XCTUnwrap(second?.committedSource)
        XCTAssertEqual(committed, "My father bought me a watch,")
        XCTAssertTrue(second?.source.hasPrefix(committed) == true)

        await session.append(audio(0.6))
        let divergent = await nextCaption(&events)
        XCTAssertEqual(divergent?.stage, .draft)
        XCTAssertEqual(divergent?.committedSource, committed)
        XCTAssertEqual(divergent?.source, "My father bought me a watch, but I was")
        XCTAssertFalse(divergent?.source.hasPrefix(divergentDraft) == true)

        await session.finish()
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.source, "My father bought me a watch, but I was late.")
        XCTAssertEqual(final?.committedSource, committed)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testUnsafePartialWordIsNotCommittedFromExactAgreement() async throws {
        let recognizer = SequenceRecognizer(
            drafts: ["hello wor", "hello world increased"],
            finalText: "hello world increased again"
        )
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let first = await nextCaption(&events)
        XCTAssertNil(first?.committedSource)

        await session.append(audio(0.6))
        let second = await nextCaption(&events)
        let committed = try XCTUnwrap(second?.committedSource)
        XCTAssertEqual(committed, "hello")
        XCTAssertFalse(committed.hasSuffix("wor"))

        await session.finish()
        while await events.next() != nil {}
    }

    func testCommittedTranslationIsNotRewrittenByFinal() async throws {
        let firstSource = "父が時計を買ってくれましたが、"
        let secondSource = "父が時計を買ってくれましたが、私は"
        let thirdSource = "父が時計を買ってくれましたが、私は急い"
        let finalSource = "父が時計を買ってくれましたが、私は急いでいました。"
        let divergentTranslation = "I was given a watch by my father, but I was"
        let rewrittenTranslation = "I received a watch from my father, but I was in a hurry."
        let translator = DictionaryTranslator(translations: [
            firstSource: "My father bought me a watch, but",
            secondSource: "My father bought me a watch, but I",
            thirdSource: divergentTranslation,
            finalSource: rewrittenTranslation,
        ])
        let recognizer = SequenceRecognizer(
            drafts: [firstSource, secondSource, thirdSource],
            finalText: finalSource
        )
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let firstTranslation = await nextCaption(&events)
        XCTAssertEqual(firstTranslation?.stage, .draft)
        XCTAssertNil(firstTranslation?.committedTranslation)

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let secondTranslation = await nextCaption(&events)
        let committed = try XCTUnwrap(secondTranslation?.committedTranslation)
        XCTAssertEqual(committed, "My father bought me a watch,")
        XCTAssertTrue(secondTranslation?.translation?.hasPrefix(committed) == true)

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let divergent = await nextCaption(&events)
        XCTAssertEqual(divergent?.stage, .draft)
        XCTAssertEqual(divergent?.committedTranslation, committed)
        XCTAssertEqual(divergent?.translation, "My father bought me a watch, but I was")
        XCTAssertNotEqual(divergent?.translation, divergentTranslation)

        await session.finish()
        let finalSourceCaption = await nextCaption(&events)
        XCTAssertEqual(finalSourceCaption?.stage, .final)
        let finalTranslation = await nextCaption(&events)
        XCTAssertEqual(finalTranslation?.stage, .final)
        XCTAssertEqual(finalTranslation?.translation, "My father bought me a watch, but I was in a hurry.")
        XCTAssertEqual(finalTranslation?.committedTranslation, committed)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testCommittedTranslationIsAdditiveInCaptionJSON() async throws {
        let firstSource = "父が時計を買ってくれましたが、"
        let secondSource = "父が時計を買ってくれましたが、私は"
        let translator = DictionaryTranslator(translations: [
            firstSource: "My father bought me a watch, but",
            secondSource: "My father bought me a watch, but I",
        ])
        let recognizer = SequenceRecognizer(drafts: [firstSource, secondSource], finalText: secondSource)
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let firstTranslation = await nextCaption(&events)
        let firstData = try JSONEncoder().encode(firstTranslation)
        let firstObject = try XCTUnwrap(JSONSerialization.jsonObject(with: firstData) as? [String: Any])
        XCTAssertFalse(firstObject.keys.contains("committedSource"))
        XCTAssertFalse(firstObject.keys.contains("committedTranslation"))

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let secondTranslation = await nextCaption(&events)
        let data = try JSONEncoder().encode(secondTranslation)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["committedSource"] as? String, firstSource)
        XCTAssertEqual(object["committedTranslation"] as? String, "My father bought me a watch,")

        var legacyObject = object
        legacyObject.removeValue(forKey: "committedSource")
        legacyObject.removeValue(forKey: "committedTranslation")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decoded = try JSONDecoder().decode(Caption.self, from: legacyData)
        XCTAssertNil(decoded.committedSource)
        XCTAssertNil(decoded.committedTranslation)
        XCTAssertEqual(decoded.translation, secondTranslation?.translation)

        await session.finish()
        while await events.next() != nil {}
    }

    func testStreamingTranslationPartialsDoNotDuplicateACommittedPrefix() async throws {
        let firstSource = "父が時計を買ってくれましたが、"
        let secondSource = "父が時計を買ってくれましたが、私は"
        let thirdSource = "父が時計を買ってくれましたが、私は急い"
        let thirdTranslation = "My father bought me a watch, but I was"
        let translator = ScriptedStreamingTranslator(results: [
            firstSource: ([], "My father bought me a watch, but"),
            secondSource: ([], "My father bought me a watch, but I"),
            thirdSource: (["My", "My father"], thirdTranslation),
        ])
        let recognizer = SequenceRecognizer(
            drafts: [firstSource, secondSource, thirdSource],
            finalText: thirdSource
        )
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let committedCaption = await nextCaption(&events)
        let committed = try XCTUnwrap(committedCaption?.committedTranslation)

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let completed = await nextCaption(&events)
        XCTAssertEqual(completed?.stage, .draft)
        XCTAssertEqual(completed?.source, thirdSource)
        XCTAssertEqual(completed?.translation, thirdTranslation)
        XCTAssertEqual(completed?.committedTranslation, committed)
        XCTAssertTrue(completed?.translation?.hasPrefix(committed) == true)

        await session.finish()
        while await events.next() != nil {}
    }

    func testFinalTranslationPartialDoesNotRepublishIncompleteCommittedPrefix() async throws {
        let firstSource = "認識も、"
        let secondSource = "認識も、翻訳も"
        let finalSource = "認識も、翻訳も、話者分離も。"
        let completedFinalTranslation = "Recognition, translation, and speaker separation."
        let translator = ScriptedStreamingTranslator(results: [
            firstSource: ([], "Recognition, but"),
            secondSource: ([], "Recognition, but I"),
            finalSource: (["Re"], completedFinalTranslation),
        ])
        let recognizer = SequenceRecognizer(
            drafts: [firstSource, secondSource],
            finalText: finalSource
        )
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let committedCaption = await nextCaption(&events)
        XCTAssertEqual(committedCaption?.committedTranslation, "Recognition,")

        await session.finish()
        let finalCaption = await nextCaption(&events)
        XCTAssertEqual(finalCaption?.stage, .final)
        let finalTranslation = await nextCaption(&events)
        XCTAssertEqual(finalTranslation?.stage, .final)
        XCTAssertEqual(finalTranslation?.translation, completedFinalTranslation)
        XCTAssertTrue(finalTranslation?.translationComplete == true)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testDivergentFinalTranslationPartialPreservesCommittedPrefix() async throws {
        let firstSource = "認識も、"
        let secondSource = "認識も、翻訳も"
        let finalSource = "認識も、翻訳も、話者分離も。"
        let translator = ScriptedStreamingTranslator(results: [
            firstSource: ([], "Recognition, but"),
            secondSource: ([], "Recognition, but I"),
            finalSource: (["I"], "I recognize speech."),
        ])
        let recognizer = SequenceRecognizer(
            drafts: [firstSource, secondSource],
            finalText: finalSource
        )
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        let committedCaption = await nextCaption(&events)
        XCTAssertEqual(committedCaption?.committedTranslation, "Recognition,")

        await session.finish()
        let finalCaption = await nextCaption(&events)
        XCTAssertEqual(finalCaption?.stage, .final)
        let finalTranslation = await nextCaption(&events)
        XCTAssertEqual(finalTranslation?.translation, "Recognition, recognize speech.")
        XCTAssertTrue(finalTranslation?.translationComplete == true)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testStreamingRecognitionPartialsDoNotDuplicateACommittedSourcePrefix() async throws {
        let fullDraft = "My father bought me a watch, but I was"
        let recognizer = ScriptedStreamingRecognizer(
            drafts: [
                ([], "My father bought me a watch, but"),
                ([], "My father bought me a watch, but I"),
                (["My", "My father"], fullDraft),
            ],
            finalText: fullDraft
        )
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        let committedCaption = await nextCaption(&events)
        let committed = try XCTUnwrap(committedCaption?.committedSource)

        await session.append(audio(0.6))
        let completed = await nextCaption(&events)
        XCTAssertEqual(completed?.stage, .draft)
        XCTAssertEqual(completed?.source, fullDraft)
        XCTAssertTrue(completed?.committedSource?.hasPrefix(committed) == true)
        XCTAssertTrue(completed?.source.hasPrefix(committed) == true)

        await session.finish()
        while await events.next() != nil {}
    }

    func testLateDraftTranslationCannotRepublishSourceOutsideCommittedPrefix() async throws {
        let firstSource = "alpha start"
        let secondSource = "beta stable prefix,"
        let thirdSource = "beta stable prefix, plus"
        let finalSource = "Corrected final."
        let recognizer = SequenceRecognizer(
            drafts: [firstSource, secondSource, thirdSource],
            finalText: finalSource
        )
        let translator = GatedDraftTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let first = await nextCaption(&events)
        XCTAssertEqual(first?.source, firstSource)
        await translator.waitUntilStarted(firstSource)

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        let committedDraft = await nextCaption(&events)
        let committed = try XCTUnwrap(committedDraft?.committedSource)
        XCTAssertEqual(committed, secondSource)
        let enforcedFinalSource = DraftPrefixAgreement.enforcing(committed: committed, hypothesis: finalSource)

        await translator.release(firstSource, translation: "late translation")
        let lateTranslation = await nextCaption(&events)
        XCTAssertEqual(lateTranslation?.stage, .draft)
        XCTAssertTrue(lateTranslation?.source.hasPrefix(committed) == true)
        XCTAssertNotEqual(lateTranslation?.source, firstSource)
        XCTAssertEqual(lateTranslation?.committedSource, committed)

        await translator.release(thirdSource, translation: "latest translation")
        await session.finish()
        await translator.release(enforcedFinalSource, translation: "final translation")
        while await events.next() != nil {}
    }

    func testReusedFinalRecognitionStillEnforcesTheCommittedPrefix() async throws {
        let divergentDraft = "My father bought me the watch, but I"
        let recognizer = ReusableSequenceRecognizer(drafts: [
            "My father bought me a watch, but",
            "My father bought me a watch, but I",
            divergentDraft,
        ])
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        let committedCaption = await nextCaption(&events)
        let committed = try XCTUnwrap(committedCaption?.committedSource)
        await session.append(audio(0.6))
        let enforcedDraft = await nextCaption(&events)
        XCTAssertTrue(enforcedDraft?.source.hasPrefix(committed) == true)
        XCTAssertNotEqual(enforcedDraft?.source, divergentDraft)

        await session.finish()
        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(
            final?.source,
            DraftPrefixAgreement.enforcing(committed: committed, hypothesis: divergentDraft)
        )
        XCTAssertEqual(final?.committedSource, committed)
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testDraftTranslationCompletingAfterCloseIsNotReusedForFinal() async throws {
        let source = "Stable draft."
        let recognizer = SequenceRecognizer(drafts: [source], finalText: source)
        let translator = FirstCallGatedTranslator()
        let session = CaptionSession(
            recognizer: recognizer,
            translator: translator,
            translationSettings: immediateTranslationSettings()
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let draft = await nextCaption(&events)
        XCTAssertEqual(draft?.stage, .draft)
        await translator.waitUntilFirstStarted()
        await session.append(audio(0.6, amplitude: 0))
        let finalSource = await nextCaption(&events)
        XCTAssertEqual(finalSource?.stage, .final)
        XCTAssertEqual(finalSource?.translation, nil)

        await translator.releaseFirst()
        let finalTranslation = await nextCaption(&events)
        XCTAssertEqual(finalTranslation?.stage, .final)
        XCTAssertEqual(finalTranslation?.translation, "final translation")
        let callCount = await translator.callCount
        XCTAssertEqual(callCount, 2)

        await session.finish()
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testAgreementStateDoesNotUsePreviousBlockAsEvidence() async {
        let session = CaptionSession(recognizer: RepeatedBlockDraftRecognizer(), translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        let committedFirstBlockDraft = await nextCaption(&events)
        await session.append(audio(0.8, amplitude: 0))
        await session.append(audio(0.6))

        var secondBlockDraft: Caption?
        while secondBlockDraft == nil {
            guard let next = await nextCaption(&events) else { return }
            if next.block == 2, next.stage == .draft {
                secondBlockDraft = next
            }
        }
        XCTAssertNotNil(committedFirstBlockDraft?.committedSource)
        XCTAssertNil(secondBlockDraft?.committedSource)

        await session.finish()
        while await events.next() != nil {}
    }

    func testForcedContinuationDoesNotUsePreviousBlockAsAgreementEvidence() async {
        let session = CaptionSession(
            recognizer: RepeatedForcedContinuationRecognizer(),
            translator: nil,
            previewForcedContinuations: true
        )
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        _ = await nextCaption(&events)
        await session.append(audio(0.6))
        let committedFirstBlockDraft = await nextCaption(&events)
        XCTAssertNotNil(committedFirstBlockDraft?.committedSource)

        await session.append(audio(7.8))
        var continuationDraft: Caption?
        while continuationDraft == nil {
            guard let next = await nextCaption(&events) else { return }
            if next.block == 2, next.stage == .draft {
                continuationDraft = next
            }
        }
        XCTAssertNil(continuationDraft?.committedSource)

        await session.finish()
        while await events.next() != nil {}
    }

    func testDraftRecognitionCompletingAfterCloseDoesNotCommitHiddenPrefix() async {
        let recognizer = SecondDraftGatedRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil)
        var events = session.events.makeAsyncIterator()

        await session.append(audio(0.6))
        let first = await nextCaption(&events)
        XCTAssertEqual(first?.stage, .draft)
        XCTAssertNil(first?.committedSource)

        await session.append(audio(0.6))
        await recognizer.waitUntilSecondDraft()
        await session.append(audio(0.6, amplitude: 0))
        await recognizer.releaseSecondDraft()

        let final = await nextCaption(&events)
        XCTAssertEqual(final?.stage, .final)
        XCTAssertEqual(final?.source, "Corrected final.")
        XCTAssertNil(final?.committedSource)

        await session.finish()
        let end = await nextTerminalEvent(&events)
        XCTAssertNil(end)
    }

    func testSilentInputProducesCoverageWhenThePipelineConsumesIt() async {
        let session = CaptionSession(recognizer: ScriptedRecognizer(), translator: nil, enableDrafts: false)
        let input = audio(2, amplitude: 0)

        await session.append(input)
        await session.finish()

        var events: [CaptionEvent] = []
        for await event in session.events { events.append(event) }
        XCTAssertEqual(mergedCoverageRanges(in: events), [0..<input.count])
        XCTAssertTrue(unprocessedRanges(in: events).isEmpty)
    }

    func testCoverageWaitsForFinalRecognitionInsteadOfInputArrival() async {
        let recognizer = GatedFinalRecognizer()
        let session = CaptionSession(recognizer: recognizer, translator: nil, enableDrafts: false)
        let input = audio(1.6) + audio(0.8, amplitude: 0)
        let trailingSilence = audio(1.5, amplitude: 0)
        let recorder = CoverageRecorder()
        let collection = Task {
            for await event in session.events { recorder.record(event) }
        }

        await session.append(input)
        await recognizer.waitUntilFinalStarted()
        await session.append(trailingSilence)
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(recorder.coverageRanges(), [])

        await recognizer.releaseFinal()
        await session.finish()
        await collection.value

        let total = input.count + trailingSilence.count
        XCTAssertEqual(recorder.mergedCoverageRanges(), [0..<total])
        XCTAssertTrue(recorder.unprocessedRanges().isEmpty)
    }

    func testShortFilteredSpeechIsExplicitlyUnprocessedRatherThanCovered() async {
        let session = CaptionSession(recognizer: ScriptedRecognizer(), translator: nil, enableDrafts: false)
        let input = audio(0.02) + audio(1, amplitude: 0)

        await session.append(input)
        await session.finish()

        var events: [CaptionEvent] = []
        for await event in session.events { events.append(event) }
        let unprocessed = unprocessedRanges(in: events)
        XCTAssertEqual(unprocessed.count, 1)
        XCTAssertEqual(unprocessed.first?.range.lowerBound, 0)
        XCTAssertEqual(unprocessed.first?.reason, .shortSegmentFiltered)
        XCTAssertEqual(mergedRanges(coverageRanges(in: events) + unprocessed.map(\.range)), [0..<input.count])
        for coverage in coverageRanges(in: events) {
            for dropped in unprocessed.map(\.range) {
                XCTAssertFalse(coverage.overlaps(dropped))
            }
        }
    }

    func testPresegmentedInputCoverageIncludesSegmentedSilence() async {
        let session = CaptionSession(recognizer: ScriptedRecognizer(), translator: nil, enableDrafts: false)
        let utterance = audio(1)
        let inputEnd = 3 * AudioWindows.sampleRate

        await session.appendFinalUtterance(utterance, block: 1, start: AudioWindows.sampleRate)
        await session.finish(inputEnd: inputEnd)

        var events: [CaptionEvent] = []
        for await event in session.events { events.append(event) }
        XCTAssertEqual(mergedCoverageRanges(in: events), [0..<inputEnd])
        XCTAssertTrue(unprocessedRanges(in: events).isEmpty)
    }

    private func coverageRanges(in events: [CaptionEvent]) -> [Range<Int>] {
        events.compactMap { event in
            guard case let .asrCoverage(coverage) = event else { return nil }
            return coverage.startSample..<coverage.endSample
        }
    }

    private func unprocessedRanges(in events: [CaptionEvent]) -> [InputUnprocessed] {
        events.compactMap { event in
            guard case let .inputUnprocessed(unprocessed) = event else { return nil }
            return unprocessed
        }
    }

    private func mergedCoverageRanges(in events: [CaptionEvent]) -> [Range<Int>] {
        mergedRanges(coverageRanges(in: events))
    }

    private func mergedRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                let upper = max(last.upperBound, range.upperBound)
                merged[merged.count - 1] = last.lowerBound..<upper
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func nextCaption(_ events: inout AsyncStream<CaptionEvent>.Iterator) async -> Caption? {
        while let event = await events.next() {
            switch event {
            case .caption(let caption):
                return caption
            case .asrCoverage, .inputUnprocessed:
                continue
            case .failure(let failure):
                XCTFail(failure.message)
                return nil
            }
        }
        return nil
    }

    private func nextTerminalEvent(_ events: inout AsyncStream<CaptionEvent>.Iterator) async -> CaptionEvent? {
        while let event = await events.next() {
            switch event {
            case .asrCoverage, .inputUnprocessed:
                continue
            case .caption, .failure:
                return event
            }
        }
        return nil
    }

    private func caption(_ event: CaptionEvent?) -> Caption? {
        switch event {
        case .caption(let value):
            return value
        case .asrCoverage, .inputUnprocessed:
            return nil
        case .failure(let failure):
            XCTFail(failure.message)
            return nil
        case nil:
            XCTFail("Expected a caption, received nil")
            return nil
        }
    }
}

private actor GatedFinalRecognizer: SpeechRecognizer {
    private var finalStarted = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func recognize(_ window: AudioWindow) async throws -> String {
        guard window.stage == .final else { return "" }
        finalStarted = true
        startWaiter?.resume()
        startWaiter = nil
        if !released {
            await withCheckedContinuation { releaseWaiter = $0 }
        }
        return "Final speech."
    }

    func waitUntilFinalStarted() async {
        if finalStarted { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func releaseFinal() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class CoverageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [CaptionEvent] = []

    func record(_ event: CaptionEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    private func snapshot() -> [CaptionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func coverageRanges() -> [Range<Int>] {
        snapshot().compactMap { event in
            guard case let .asrCoverage(coverage) = event else { return nil }
            return coverage.startSample..<coverage.endSample
        }
    }

    func unprocessedRanges() -> [InputUnprocessed] {
        snapshot().compactMap { event in
            guard case let .inputUnprocessed(unprocessed) = event else { return nil }
            return unprocessed
        }
    }

    func mergedCoverageRanges() -> [Range<Int>] {
        var merged: [Range<Int>] = []
        for range in coverageRanges().sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                let upper = max(last.upperBound, range.upperBound)
                merged[merged.count - 1] = last.lowerBound..<upper
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}

private final class WindowRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AudioWindow] = []

    func record(_ item: AudioWindow) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func snapshot() -> [AudioWindow] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class TimingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [CaptionTiming] = []

    func record(_ item: CaptionTiming) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func snapshot() -> [CaptionTiming] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private struct BoundaryWordRecognizer: SpeechRecognizer {
    private let words: [(String, Range<Int>)] = [
        ("a", 119_200..<121_600),
        ("good", 121_600..<124_480),
        ("thing", 124_160..<128_320),
        ("and", 129_920..<134_080),
        ("you", 145_600..<148_800),
    ]

    func recognize(_ window: AudioWindow) async throws -> String {
        words.compactMap { word, samples in
            let midpoint = (samples.lowerBound + samples.upperBound) / 2
            guard window.audioStart <= samples.lowerBound, samples.upperBound <= window.audioEnd,
                  window.span.contains(midpoint) else { return nil }
            return word
        }.joined(separator: " ")
    }
}

private actor FirstDraftGatedRecognizer: SpeechRecognizer {
    struct Call: Sendable {
        let stage: CaptionStage
        let audioEnd: Int
    }

    private(set) var calls: [Call] = []
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var secondDraftStarted = false
    private var secondDraftWaiter: CheckedContinuation<Void, Never>?

    func recognize(_ window: AudioWindow) async throws -> String {
        calls.append(Call(stage: window.stage, audioEnd: window.audioEnd))
        if window.stage == .draft {
            let draftCount = calls.filter { $0.stage == .draft }.count
            if draftCount == 1 {
                started = true
                startWaiter?.resume()
                startWaiter = nil
                if !firstReleased {
                    await withCheckedContinuation { firstWaiter = $0 }
                }
            } else if draftCount == 2 {
                secondDraftStarted = true
                secondDraftWaiter?.resume()
                secondDraftWaiter = nil
            }
        }
        return window.stage == .draft ? "Draft \(window.audioEnd)" : "Final"
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func releaseFirst() {
        firstReleased = true
        firstWaiter?.resume()
        firstWaiter = nil
    }

    func waitUntilSecondDraft() async {
        if secondDraftStarted { return }
        await withCheckedContinuation { secondDraftWaiter = $0 }
    }
}

private actor ResettableBilingualRecognizer: LanguageDetectingSpeechRecognizer, LanguageDetectionResetting {
    private(set) var resetCount = 0

    func resetLanguageDetection() {
        resetCount += 1
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        try await recognizeWithLanguage(window).text
    }

    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        switch window.block {
        case 1: return DetectedSpeech(text: "The meeting is starting.", language: .english)
        case 2: return DetectedSpeech(text: "資料を配ります。", language: .japanese)
        default: return DetectedSpeech(text: "次の資料を確認します。", language: .japanese)
        }
    }
}

private actor SecondDraftGatedRecognizer: SpeechRecognizer {
    private var draftCount = 0
    private var secondStarted = false
    private var secondStartWaiter: CheckedContinuation<Void, Never>?
    private var secondReleased = false
    private var secondReleaseWaiter: CheckedContinuation<Void, Never>?

    func recognize(_ window: AudioWindow) async throws -> String {
        guard window.stage == .draft else { return "Corrected final." }
        draftCount += 1
        if draftCount == 1 { return "Stable committed draft," }
        secondStarted = true
        secondStartWaiter?.resume()
        secondStartWaiter = nil
        if !secondReleased {
            await withCheckedContinuation { secondReleaseWaiter = $0 }
        }
        return "Stable committed draft,"
    }

    func waitUntilSecondDraft() async {
        if secondStarted { return }
        await withCheckedContinuation { secondStartWaiter = $0 }
    }

    func releaseSecondDraft() {
        secondReleased = true
        secondReleaseWaiter?.resume()
        secondReleaseWaiter = nil
    }
}

private actor ScriptedRecognizer: SpeechRecognizer {
    private(set) var submitted: [CaptionStage] = []

    func recognize(_ window: AudioWindow) async throws -> String {
        submitted.append(window.stage)
        return window.stage == .draft ? "This is the draft." : "This is the corrected text."
    }
}

private actor PunctuationEndpointRecognizer: SpeechRecognizer {
    private(set) var submitted: [CaptionStage] = []

    func recognize(_ window: AudioWindow) async throws -> String {
        submitted.append(window.stage)
        return window.stage == .draft ? "これで終わりです。" : "確定しました。"
    }
}

private actor OverlappingBoundaryRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        if window.retainsTail {
            return "This is a good thing"
        }
        if window.block == 2 {
            return "thing continues here"
        }
        return "This is a good"
    }
}

private struct BoundaryAmplitudeRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        var words: [String] = []
        if window.samples.contains(where: { abs($0 - 0.2) < 0.01 }) {
            words.append("left")
        }
        if window.samples.contains(where: { abs($0 - 0.3) < 0.01 }) {
            words.append("right")
        }
        return words.joined(separator: " ")
    }
}

private actor NaturalOverlapRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        window.block == 1 ? "This is a good thing" : "thing continues here"
    }
}

private actor ReusableSequenceRecognizer: DraftRecognitionReusable {
    private var drafts: [String]

    init(drafts: [String]) {
        self.drafts = drafts
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        drafts.isEmpty ? "unused final" : drafts.removeFirst()
    }
}

private actor StageIndependentRecognizer: DraftRecognitionReusable {
    private(set) var submitted: [CaptionStage] = []

    func recognize(_ window: AudioWindow) async throws -> String {
        submitted.append(window.stage)
        return "This is the recognition."
    }
}

private actor ScriptedStreamingRecognizer: StreamingSpeechRecognizer {
    private var drafts: [([String], String)]
    private let finalText: String

    init(drafts: [([String], String)], finalText: String) {
        self.drafts = drafts
        self.finalText = finalText
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        finalText
    }

    func recognizeStreaming(
        _ window: AudioWindow,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard window.stage == .draft, !drafts.isEmpty else { return finalText }
        let result = drafts.removeFirst()
        for partial in result.0 {
            await onPartial(partial)
        }
        return result.1
    }
}

private actor MockStreamingRecognizer: StreamingSpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        "Good afternoon everyone."
    }

    func recognizeStreaming(
        _ window: AudioWindow,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        await onPartial("Good")
        await onPartial("Good afternoon")
        return "Good afternoon everyone."
    }
}

private actor RecordingContextualRecognizer: ContextualSpeechRecognizer {
    struct Call: Sendable {
        let block: Int
        let stage: CaptionStage
        let prompt: String
    }

    private(set) var calls: [Call] = []

    func recognize(_ window: AudioWindow) async throws -> String {
        try await recognize(window, prompt: "")
    }

    func recognize(_ window: AudioWindow, prompt: String) async throws -> String {
        calls.append(Call(block: window.block, stage: window.stage, prompt: prompt))
        switch window.block {
        case 1: return "First sentence confirmed."
        case 2: return "[Music] ♪"
        default: return "Third sentence continues."
        }
    }
}

private struct BlockDraftRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        if window.stage == .draft {
            return window.block == 1 ? "First block draft" : "Second block draft"
        }
        return "Final block \(window.block)."
    }
}

private actor SequenceRecognizer: SpeechRecognizer {
    private var drafts: [String]
    private let finalText: String

    init(drafts: [String], finalText: String) {
        self.drafts = drafts
        self.finalText = finalText
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        if window.stage == .draft {
            return drafts.isEmpty ? finalText : drafts.removeFirst()
        }
        return finalText
    }
}

private struct BlockTextRecognizer: SpeechRecognizer {
    let finals: [String]
    var draft = ""

    func recognize(_ window: AudioWindow) async throws -> String {
        window.stage == .draft ? draft : finals[window.block - 1]
    }
}

private struct BilingualRecognizer: LanguageDetectingSpeechRecognizer {
    var result: @Sendable (AudioWindow) -> DetectedSpeech = { window in
        switch window.block {
        case 1: return DetectedSpeech(text: "The meeting is starting.", language: .english)
        case 2: return DetectedSpeech(text: "資料を配ります。", language: .japanese)
        case 3: return DetectedSpeech(text: "Please take a seat.", language: .english)
        default: return DetectedSpeech(text: "Bonjour.", language: nil)
        }
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        try await recognizeWithLanguage(window).text
    }

    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        result(window)
    }
}

private actor BoundaryCompletionRecognizer: ForcedBoundarySpeechRecognizer {
    let firstLanguage: CaptionLanguage
    private(set) var completed: [Int] = []
    private(set) var windows: [AudioWindow] = []

    init(firstLanguage: CaptionLanguage = .english) {
        self.firstLanguage = firstLanguage
    }

    func recognize(_ window: AudioWindow) async throws -> String {
        try await recognizeWithLanguage(window).text
    }

    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        windows.append(window)
        if firstLanguage == .japanese {
            if window.retainsTail {
                return DetectedSpeech(text: "それは良いです", language: firstLanguage)
            }
            if window.block == 1 {
                return DetectedSpeech(text: "最初の文です。", language: firstLanguage)
            }
            return DetectedSpeech(text: "次も確認します。", language: firstLanguage)
        }
        if window.retainsTail {
            return DetectedSpeech(text: "That is a good.", language: firstLanguage)
        }
        if window.block == 1 {
            return DetectedSpeech(text: "First sentence.", language: firstLanguage)
        }
        // "thing" has its midpoint 0.12 seconds inside the nominal continuation.
        let ownedThing = window.span.lowerBound <= window.audioStart + 11_520
        let source = ownedThing ? "thing, and we agree." : "and we agree."
        return DetectedSpeech(text: source, language: firstLanguage)
    }

    func recognizeCompletingForcedBoundary(_ window: AudioWindow) async throws -> DetectedSpeech {
        completed.append(window.block)
        if firstLanguage == .japanese {
            return DetectedSpeech(
                text: "それは良いです", language: firstLanguage,
                continuation: .init(text: "それは良いですが、", endSample: window.span.upperBound + 4_800)
            )
        }
        return DetectedSpeech(
            text: "That is a good.", language: firstLanguage,
            continuation: .init(text: "That is a good thing,", endSample: window.span.upperBound + 4_800)
        )
    }
}

private actor DelayedTranslator: CaptionTranslator {
    private var allowed = false
    private var pending: CheckedContinuation<Void, Never>?

    func translate(_ text: String, context: String) async throws -> String {
        if text == "This is the draft." {
            if !allowed {
                await withCheckedContinuation { pending = $0 }
            }
            return "暫定訳"
        }
        return "確定訳"
    }

    func releaseDraft() {
        allowed = true
        pending?.resume()
        pending = nil
    }
}

private actor FirstCallGatedTranslator: CaptionTranslator {
    private(set) var callCount = 0
    private var firstStarted = false
    private var firstStartWaiter: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private var firstReleaseWaiter: CheckedContinuation<Void, Never>?

    func translate(_ text: String, context: String) async throws -> String {
        callCount += 1
        guard callCount == 1 else { return "final translation" }
        firstStarted = true
        firstStartWaiter?.resume()
        firstStartWaiter = nil
        if !firstReleased {
            await withCheckedContinuation { firstReleaseWaiter = $0 }
        }
        return "stale draft translation"
    }

    func waitUntilFirstStarted() async {
        if firstStarted { return }
        await withCheckedContinuation { firstStartWaiter = $0 }
    }

    func releaseFirst() {
        firstReleased = true
        firstReleaseWaiter?.resume()
        firstReleaseWaiter = nil
    }
}

private actor GatedDraftTranslator: CaptionTranslator {
    private var started: Set<String> = []
    private var startWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var releaseWaiters: [String: CheckedContinuation<String, Never>] = [:]
    private var preReleased: [String: String] = [:]

    func translate(_ text: String, context: String) async throws -> String {
        started.insert(text)
        startWaiters.removeValue(forKey: text)?.resume()
        if let ready = preReleased.removeValue(forKey: text) {
            return ready
        }
        return await withCheckedContinuation { continuation in
            releaseWaiters[text] = continuation
        }
    }

    func waitUntilStarted(_ text: String) async {
        if started.contains(text) { return }
        await withCheckedContinuation { continuation in
            startWaiters[text] = continuation
        }
    }

    func release(_ text: String, translation: String) {
        if let waiter = releaseWaiters.removeValue(forKey: text) {
            waiter.resume(returning: translation)
        } else {
            preReleased[text] = translation
        }
    }
}

private actor MockStreamingTranslator: StreamingCaptionTranslator {
    func translate(_ text: String, context: String) async throws -> String {
        text == "This is the draft." ? "暫定訳です" : "確定訳です"
    }

    func translateStreaming(
        _ text: String,
        context: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        if text == "This is the draft." {
            await onPartial("暫定")
            await onPartial("暫定訳")
            return "暫定訳です"
        }
        await onPartial("確定")
        return "確定訳です"
    }
}

private actor CancellationAwareTranslator: CooperativelyCancellableCaptionTranslator {
    private(set) var started: [String] = []
    private(set) var cancelled: [String] = []
    private var released: [String: String] = [:]
    private var startWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var cancellationWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func translate(_ text: String, context: String) async throws -> String {
        started.append(text)
        startWaiters.removeValue(forKey: text)?.resume()
        while true {
            if Task.isCancelled {
                cancelled.append(text)
                cancellationWaiters.removeValue(forKey: text)?.resume()
                throw CancellationError()
            }
            if let translation = released.removeValue(forKey: text) {
                return translation
            }
            do {
                try await Task.sleep(for: .milliseconds(1))
            } catch {
                if Task.isCancelled {
                    cancelled.append(text)
                    cancellationWaiters.removeValue(forKey: text)?.resume()
                    throw CancellationError()
                }
                throw error
            }
        }
    }

    func release(_ text: String, translation: String) {
        released[text] = translation
    }

    func waitUntilStarted(_ text: String) async {
        if started.contains(text) { return }
        await withCheckedContinuation { continuation in
            startWaiters[text] = continuation
        }
    }

    func waitUntilCancelled(_ text: String) async {
        if cancelled.contains(text) { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters[text] = continuation
        }
    }
}

private struct RepeatedBlockDraftRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        window.stage == .draft ? "Repeated stable draft," : "Final block \(window.block)."
    }
}

private struct RepeatedForcedContinuationRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow) async throws -> String {
        guard window.stage == .draft else { return "Final block \(window.block)." }
        return window.block == 1 ? "Repeated stable draft," : "Repeated stable draft, continued"
    }
}

private actor DictionaryTranslator: CaptionTranslator {
    private let translations: [String: String]

    init(translations: [String: String]) {
        self.translations = translations
    }

    func translate(_ text: String, context: String) async throws -> String {
        translations[text] ?? "unexpected: \(text)"
    }
}

private actor ImmediateTranslator: CaptionTranslator {
    struct Call: Sendable {
        let source: String
        let context: String
    }

    private(set) var calls: [Call] = []

    func translate(_ text: String, context: String) async throws -> String {
        calls.append(Call(source: text, context: context))
        return "訳: \(text)"
    }
}

private actor ScriptedStreamingTranslator: StreamingCaptionTranslator {
    private let results: [String: ([String], String)]

    init(results: [String: ([String], String)]) {
        self.results = results
    }

    func translate(_ text: String, context: String) async throws -> String {
        results[text]?.1 ?? "unexpected: \(text)"
    }

    func translateStreaming(
        _ text: String,
        context: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let result = results[text] ?? ([], "unexpected: \(text)")
        for partial in result.0 {
            await onPartial(partial)
        }
        return result.1
    }
}

private actor GatedStreamingTranslator: StreamingCaptionTranslator {
    private var draftStarted = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var draftAllowed = false
    private var draftWaiter: CheckedContinuation<Void, Never>?

    func translate(_ text: String, context: String) async throws -> String {
        text == "This is the draft." ? "暫定訳" : "確定訳"
    }

    func translateStreaming(
        _ text: String,
        context: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        if text == "This is the draft." {
            draftStarted = true
            startWaiter?.resume()
            startWaiter = nil
            if !draftAllowed {
                await withCheckedContinuation { draftWaiter = $0 }
            }
            await onPartial("古い暫定途中")
            return "古い暫定訳"
        }
        await onPartial("確定途中")
        return "確定訳"
    }

    func waitUntilDraftStarted() async {
        if draftStarted { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func releaseDraft() {
        draftAllowed = true
        draftWaiter?.resume()
        draftWaiter = nil
    }
}
