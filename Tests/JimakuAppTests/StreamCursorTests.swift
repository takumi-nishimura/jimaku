import XCTest
import JimakuCore
@testable import JimakuApp

final class StreamCursorTests: XCTestCase {
    func testEachSampleIsSubmittedOnceEvenIfQueuedDraftsAreCoalesced() throws {
        var windows = AudioWindows(incrementalRecognition: true)
        let signal = [Float](repeating: 0.1, count: 19 * AudioWindows.sampleRate)
        let jobs = windows.append(signal) + windows.finish()
        XCTAssertEqual(jobs.filter { $0.stage == .final }.count, 3)
        var cursor = StreamCursor()
        for (i, job) in jobs.enumerated() where job.stage == .final || i.isMultiple(of: 3) {
            XCTAssertFalse(job.hasBoundaryContext)
            let offset = try cursor.advance(job)
            XCTAssertLessThanOrEqual(offset, job.samples.count)
        }
        XCTAssertEqual(cursor.sentSamples, signal.count)
    }

    func testTrailingSilenceNeverRequiresARewind() throws {
        var windows = AudioWindows(incrementalRecognition: true)
        let voice = [Float](repeating: 0.1, count: AudioWindows.sampleRate)
        let quiet = [Float](repeating: 0, count: 8_000)
        let jobs = windows.append(voice + quiet + voice) + windows.finish()
        var cursor = StreamCursor()
        for job in jobs { _ = try cursor.advance(job) }
        let finals = jobs.filter { $0.stage == .final }
        XCTAssertEqual(finals.count, 2)
        XCTAssertEqual(cursor.sentSamples, finals.reduce(0) { $0 + $1.samples.count })
        XCTAssertLessThanOrEqual(finals[0].audioEnd, finals[1].audioStart)
    }

    func testEqualLengthFinalIsAFlushAndAReplayedDraftIsRejected() throws {
        var windows = AudioWindows(incrementalRecognition: true)
        let voice = [Float](repeating: 0.1, count: 2_560)
        let draft = try XCTUnwrap(windows.append(voice).first)
        let final = try XCTUnwrap(windows.finish().first)
        var cursor = StreamCursor()
        XCTAssertEqual(try cursor.advance(draft), 0)
        XCTAssertThrowsError(try cursor.advance(draft))
        XCTAssertEqual(try cursor.advance(final), voice.count)
        XCTAssertEqual(cursor.sentSamples, voice.count)
    }
}
