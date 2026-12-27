import XCTest
@testable import JimakuApp

final class ReplyRoutingTests: XCTestCase {
    private func sound(_ frames: Int, _ value: Float = 0.1) -> [Float] {
        Array(repeating: value, count: frames * 320)
    }

    private func route(_ mixture: [Float], _ local: [Float], _ peer: [Float],
                       forced: Bool = false, continuing: Bool = false) -> ReplyRouting {
        let pair = AudioPair(start: 87, local: local, peer: peer)
        return ReplyRouting(pair, mixture: mixture, forced: forced, continuing: continuing)
    }

    func testBriefMixtureHasOneOwnerEvenWhenPreviouslyHeldOrDoubled() {
        let word = sound(11)
        let input = sound(2, 0) + word + sound(20, 0)
        let zeros = sound(33, 0)
        for (a, b) in [(input, zeros), (zeros, input), (zeros, zeros), (input, input)] {
            let result = route(input, a, b)
            XCTAssertEqual(result.pair.start, 87)
            XCTAssertEqual(result.pair.local, zeros)
            XCTAssertEqual(result.pair.peer, zeros)
            XCTAssertEqual(result.replies.map(\.samples), [word])
            XCTAssertEqual(result.replies.map(\.span), [727..<4_247])
        }
    }

    func testConcurrentReplyDoesNotIncludeOtherSpeech() {
        let main = sound(110)
        let word = sound(17, -0.06)
        let reply = sound(87, 0) + word + sound(6, 0)
        let mix = zip(main, reply).map(+)
        for local in [false, true] {
            let result = route(mix, local ? main : reply, local ? reply : main)
            XCTAssertEqual(local ? result.pair.local : result.pair.peer, main)
            XCTAssertEqual(local ? result.pair.peer : result.pair.local, sound(110, 0))
            XCTAssertEqual(result.replies.map(\.samples), [word])
            XCTAssertEqual(result.replies.first?.span.lowerBound, 87 + 87 * 320)
        }
    }

    func testDuplicatedProjectionInLongUnassignedAudioIsNotTranscribedTwice() {
        let reply = sound(100, 0) + sound(20)
        let routed = route(sound(120), reply, reply)
        XCTAssertEqual(routed.replies.map(\.samples), [sound(20)])
        XCTAssertEqual(routed.replies.first?.origin, .separated)
    }

    func testNoiseBelowTheCaptionFloorIsNotPromotedToAnonymousSpeech() {
        let quiet = sound(20, 0.003)
        let zeros = sound(20, 0)
        XCTAssertTrue(route(quiet, zeros, zeros).replies.isEmpty)
        let softWord = sound(6) + sound(14, 0.003)
        XCTAssertEqual(route(softWord, zeros, zeros).replies.first?.samples, softWord)
    }

    func testShortBoundaryUsesElapsedSpanAndIncludesFinalPartialFrame() {
        let word = sound(75)
        let zeros = sound(75, 0)
        XCTAssertEqual(route(word, word, zeros).replies.map(\.samples), [word])
        let partial = Array(word.dropLast(31))
        XCTAssertEqual(route(partial, partial, Array(zeros.dropLast(31))).replies.first?.span, 87..<(87 + partial.count))
        let long = sound(38) + sound(10, 0) + sound(28)
        XCTAssertEqual(route(long, long, sound(76, 0)).pair.local, long)
        XCTAssertTrue(route(long, long, sound(76, 0)).replies.isEmpty)
    }

    func testNoShortCutFromLongHeldAudioNoiseOrForcedContinuation() {
        let word = sound(30)
        let zeros = sound(30, 0)
        XCTAssertTrue(route(sound(110), sound(110, 0), sound(110, 0)).replies.isEmpty)
        XCTAssertTrue(route(zeros, zeros, zeros).replies.isEmpty)
        XCTAssertTrue(route(sound(3), sound(3), sound(3, 0)).replies.isEmpty)
        XCTAssertTrue(route(word, word, zeros, forced: true).replies.isEmpty)
        let tail = route(word, word, zeros, continuing: true)
        XCTAssertTrue(tail.replies.isEmpty)
        XCTAssertEqual(tail.pair.local, word)
    }

    func testResidualUsesOnlyUnassignedSignalAndCannotDoubleAnExistingReply() {
        let main = sound(100, 0.125) + sound(20, 0)
        let word = sound(25, -0.0625)
        let part = sound(95, 0) + word
        for secondary in [part, sound(120, 0)] {
            let original = AudioPair(start: 880, local: main, peer: secondary)
            let range = IsolationSpan(start: 880 + 95 * 320, end: 880 + 120 * 320)
            let result = ReplyRouting(original, mixture: zip(main, part).map(+), forced: false,
                                      continuing: false, residual: range)
            XCTAssertEqual(result.replies.map(\.samples), [word])
            XCTAssertEqual(result.replies.first?.start, range.start)
            XCTAssertEqual(result.replies.first?.origin, secondary == part ? .separated : .residual)
            XCTAssertEqual(result.pair.local, main)
            XCTAssertEqual(result.pair.peer, sound(120, 0))
        }
    }

    func testQuietlyBoundedSpeechInsideContinuousBackgroundHasOneOwner() {
        let quiet = sound(50, 0.003)
        let word = sound(13, 0.07)
        let end = sound(50, 0.003)
        let mix = quiet + word + end
        let empty = sound(113, 0)
        for track in [empty, sound(50, 0) + word + sound(50, 0)] {
            let result = route(mix, track, empty, forced: true, continuing: true)
            XCTAssertEqual(result.replies.map(\.samples), [word])
            XCTAssertEqual(result.replies.first?.span, (87 + 16_000)..<(87 + 20_160))
            XCTAssertEqual(result.replies.first?.decodingSamples,
                           Array(quiet.suffix(3_200)) + word + Array(end.prefix(5_600)))
            XCTAssertEqual(result.pair.local, empty)
        }
    }

    func testContinuousReplyDoesNotUseAWeakNeighborsSpeechAsQuiet() throws {
        // The other channel is active only in the raw window's trailing padding.
        let low = sound(40, 0.003)
        let word = sound(15)
        let mix = low + word + sound(120, 0.003)
        let other = sound(60, 0) + sound(115)
        let result = route(mix, other, sound(175, 0), forced: true, continuing: true)
        let first = try XCTUnwrap(result.replies.first)
        XCTAssertTrue(first.decodingSamples.suffix(5_600).allSatisfy { $0 == 0 })
        XCTAssertEqual(result.pair.local, other)
    }

    func testInteriorInterjectionLeavesContinuousSpeakerIntactAndSkipsCutEdges() {
        let main = sound(175)
        let word = sound(16, -0.04)
        let second = sound(21) + sound(46, 0) + word + sound(62, 0) + sound(30)
        let result = route(zip(main, second).map(+), main, second, forced: true, continuing: true)
        XCTAssertEqual(result.pair.local, main)
        XCTAssertEqual(result.pair.peer, sound(21) + sound(124, 0) + sound(30))
        XCTAssertEqual(result.replies.map(\.samples), [word])
    }

    func testContinuousRawSpeechMutesWeakProjectionEvenWhenItDidNotTriggerTheDetector() {
        let end = sound(50, 0.003)
        let mix = end + sound(25) + end
        let faint = sound(50, 0) + sound(25, 0.003) + sound(50, 0)
        let result = route(mix, faint, sound(125, 0), forced: true, continuing: true)
        XCTAssertEqual(result.replies.map(\.samples), [sound(25)])
        XCTAssertEqual(result.pair.local, sound(125, 0))
    }

    func testDelayedAndPartialReturnsConsumeEachMixedSampleExactlyOnce() throws {
        var buffer = ReplyBuffer()
        let first = sound(4, 0)
        let word = sound(9)
        let last = sound(2, 0)
        let silence = AudioPair(start: 0, local: first, peer: first)
        XCTAssertTrue(try XCTUnwrap(buffer.push(first + word, output: silence, windows: 0, forced: 0)).replies.isEmpty)
        XCTAssertNil(try buffer.push(last, output: nil, windows: 0, forced: 0))
        let empty = sound(11, 0)
        let end = AudioPair(start: first.count, local: empty, peer: empty)
        let result = try XCTUnwrap(buffer.push([], output: end, windows: 1, forced: 0))
        XCTAssertEqual(result.replies.map(\.samples), [word])
        XCTAssertEqual(result.replies.first?.start, first.count)
        XCTAssertThrowsError(try buffer.push([], output: end, windows: 1, forced: 0))
    }

    func testOnlyObservedQuietCanPadAnIsolatedReplyWithoutChangingItsClock() throws {
        var buffer = ReplyBuffer()
        let room = sound(4, 0.0004)
        let blank = sound(4, 0)
        for i in 0..<3 {
            let packet = AudioPair(start: i * room.count, local: blank, peer: blank)
            _ = try buffer.push(room, output: packet, windows: 0, forced: 0)
        }
        let word = sound(11)
        let tail = sound(20, 0.0007)
        let empty = sound(31, 0)
        let start = 3 * room.count
        let pair = AudioPair(start: start, local: empty, peer: empty)
        let routing = try XCTUnwrap(buffer.push(word + tail, output: pair, windows: 1, forced: 0))
        let reply = try XCTUnwrap(routing.replies.first)
        XCTAssertEqual(reply.span, start..<(start + word.count))
        XCTAssertEqual(reply.decodingSamples, sound(10, 0.0004) + word + Array(tail.prefix(5_600)))
        let next = try XCTUnwrap(buffer.push(word + tail, output: pair, windows: 1, forced: 0))
        XCTAssertEqual(next.replies.first?.decodingSamples.prefix(3_200), ArraySlice(sound(10, 0)))
    }

    func testInterjectionsNeverBorrowRoomAudioFromTheLongSpeaker() {
        let main = sound(135)
        let word = sound(11, -0.06)
        let reply = sound(100, 0) + word + sound(24, 0)
        let routed = route(zip(main, reply).map(+), main, reply)
        let decoded = routed.replies.first?.decodingSamples
        XCTAssertEqual(decoded, sound(10, 0) + word + [Float](repeating: 0, count: 5_600))
    }

    func testForcedTailProtectionEndsAtSilence() throws {
        var buffer = ReplyBuffer()
        func submit(_ input: [Float], windows: Int = 1, forced: Int = 0) throws -> ReplyRouting {
            let value = AudioPair(start: 0, local: input, peer: input)
            return try XCTUnwrap(buffer.push(input, output: value, windows: windows, forced: forced))
        }
        XCTAssertTrue(try submit(sound(400), forced: 1).replies.isEmpty)
        XCTAssertTrue(try submit(sound(20)).replies.isEmpty)
        XCTAssertEqual(try submit(sound(20)).replies.count, 1)
        XCTAssertTrue(try submit(sound(400), forced: 1).replies.isEmpty)
        XCTAssertTrue(try submit(sound(4, 0), windows: 0).replies.isEmpty)
        XCTAssertEqual(try submit(sound(20)).replies.count, 1)
    }
}
