import CoreAudio
import XCTest
@testable import JimakuApp

final class AudioPairTests: XCTestCase {
    private func packet(_ position: Int, _ values: [Float]) -> AudioPacket {
        AudioPacket(samples: values, startSeconds: 9_000 + Double(position) / 16_000)
    }

    func testLiveBacklogUsesDurationAndFailsClosedOnOverrun() throws {
        for size in [40, 160, 1_600] {
            let backlog = CaptureBacklog()
            for _ in 0..<(80_000 / size) { try backlog.enqueue(size) }
            XCTAssertEqual(backlog.peak, 80_000)
            try backlog.dequeue(size)
            try backlog.enqueue(size)
            XCTAssertThrowsError(try backlog.enqueue(1))
            XCTAssertThrowsError(try backlog.dequeue(size))
            XCTAssertThrowsError(try backlog.enqueue(size))
        }
    }

    @MainActor
    func testPairedInputDrainsUnequalCallbackSizesWithoutLosingSamples() async throws {
        final class Input: AudioInput {
            let samples: AsyncThrowingStream<AudioPacket, Error>
            let backlog: CaptureBacklog?
            init(_ size: Int) throws {
                let queue = CaptureBacklog()
                backlog = queue
                let (stream, sink) = AsyncThrowingStream<AudioPacket, Error>.makeStream()
                samples = stream
                for start in stride(from: 0, to: 32_000, by: size) {
                    try queue.enqueue(size)
                    sink.yield(AudioPacket(samples: (start..<(start + size)).map { Float($0) / 32_000 },
                                           startSeconds: Double(start) / 16_000))
                }
                sink.finish()
            }
            func stop() {}
        }
        let a = try Input(40), b = try Input(160)
        let input = PairedInput(local: a, peer: b, live: true)
        var received = [Float]()
        let timing = try await input.read { pair in
            XCTAssertEqual(pair.start, received.count)
            XCTAssertEqual(pair.local, pair.peer)
            received += pair.local
        }
        XCTAssertEqual(received, (0..<32_000).map { Float($0) / 32_000 })
        XCTAssertEqual(timing.local.peakQueuedFrames, 32_000)
        XCTAssertEqual(timing.peer.peakQueuedFrames, 32_000)
        try XCTUnwrap(a.backlog).enqueue(CaptureBacklog.limit)
        try XCTUnwrap(b.backlog).enqueue(CaptureBacklog.limit)
    }

    func testClockAccountsForResamplingDelayAndMissingHardwareTimestamps() throws {
        let clock = CaptureClock()
        func packet(_ ms: UInt64, _ count: Int) -> AudioPacket {
            clock.packet(Array(repeating: 1, count: count), hostTime: AudioConvertNanosToHostTime(ms * 1_000_000),
                         frames: 480, rate: 48_000)
        }
        XCTAssertEqual(try XCTUnwrap(packet(1000, 0).startSeconds), 1, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(packet(1010, 314).startSeconds), 1, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(packet(1020, 160).startSeconds), 1 + 314.0 / 16_000, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(packet(1530, 160).missingSeconds), 0.5, accuracy: 1e-7)
        XCTAssertNil(clock.packet([1], hostTime: nil, frames: 3, rate: 48_000).startSeconds)
    }

    func testUnequalPacketsPreserveLeadingSilenceGapOverlapAndShorterTail() throws {
        var input = try PairAligner(local: packet(2, [3, 4]), peer: packet(0, [1, 2, 3, 4, 5, 6]))
        let first = try XCTUnwrap(input.next())
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.local, [0, 0, 3, 4])
        XCTAssertEqual(first.peer, [1, 2, 3, 4])
        XCTAssertEqual(input.gaps.localUntil, 2)
        XCTAssertEqual(input.gaps.peerUntil, 0)
        XCTAssertTrue(input.needsLocal)
        XCTAssertFalse(input.needsPeer)
        XCTAssertNil(input.next())
        try input.supplyLocal(packet(7, [8, 9]))
        XCTAssertEqual(input.next()?.local, [0, 0])
        XCTAssertEqual(input.gaps.localUntil, 7)
        try input.supplyPeer(packet(5, [6, 7, 8]))
        let third = try XCTUnwrap(input.next())
        XCTAssertEqual(third.start, 6)
        XCTAssertEqual(third.local, [0, 8])
        XCTAssertEqual(third.peer, [7, 8])
        try input.supplyPeer(nil)
        let last = try XCTUnwrap(input.next())
        XCTAssertEqual(last.local, [9])
        XCTAssertEqual(last.peer, [0])
        XCTAssertEqual(input.gaps.peerUntil, 9)
        try input.supplyLocal(nil)
        XCTAssertTrue(input.ended)
        XCTAssertNil(input.next())
        XCTAssertEqual(input.timing.frames, 9)
        XCTAssertEqual(input.timing.local.leadFrames, 2)
        XCTAssertEqual(input.timing.local.gapFrames, 3)
        XCTAssertEqual(input.timing.peer.trimmedFrames, 1)
        XCTAssertEqual(input.timing.peer.tailFrames, 1)
    }

    func testLongRunningClockDriftStaysOnHostTimelineInBothDirections() throws {
        let block = [Float](repeating: 0.4, count: 160)
        var input = try PairAligner(local: packet(0, block), peer: packet(0, block))
        var a = 1, b = 1
        let count = 6_000
        while !input.ended {
            if input.needsLocal {
                try input.supplyLocal(a < count ? packet(a * 160 + a / 100, block) : nil)
                a += 1
            }
            if input.needsPeer {
                try input.supplyPeer(b < count ? packet(b * 160 - b / 100, block) : nil)
                b += 1
            }
            _ = input.next()
        }
        XCTAssertEqual(input.timing.local.repeatedFrames, 59)
        XCTAssertEqual(input.timing.local.gapFrames, 0)
        XCTAssertEqual(input.timing.peer.trimmedFrames, 59)
        XCTAssertEqual(input.timing.peer.tailFrames, 118)
        XCTAssertEqual(input.timing.frames, count * 160 + 59)
    }

    func testDiscontinuitiesRejectInvalidTimeClockResetAndUnboundedPadding() throws {
        let first = packet(0, [1])
        for value in [nil, .nan, .infinity, -1, Double.greatestFiniteMagnitude] as [Double?] {
            let invalid = AudioPacket(samples: [1], startSeconds: value)
            XCTAssertThrowsError(try PairAligner(local: first, peer: invalid))
        }
        XCTAssertThrowsError(try PairAligner(local: first, peer: packet(80_001, [1])))
        XCTAssertThrowsError(try PairAligner(local: first, peer: packet(0, [.nan])))
        var input = try PairAligner(local: first, peer: first)
        _ = input.next()
        XCTAssertThrowsError(try input.supplyLocal(packet(-1, [1])))
    }

    func testPCMIsInterleavedLittleEndianAndSaturates() {
        let pair = AudioPair(start: 0, local: [-1, 0.5, 2], peer: [1, -0.5, .nan])
        XCTAssertEqual(Array(pair.pcm), [0, 128, 255, 127, 0, 64, 0, 192, 255, 127, 0, 0])
    }

    func testInputsMustBeExplicitAndDistinct() throws {
        for args in [
            [], ["--mic"], ["--system"], ["--mic", "--system", "--peer-channel", "2"],
            ["--local-input", "a", "--peer-input", "a"], ["--mic", "--local-input", "a", "--system"],
            ["--mic", "--system", "--local-channel", "0"], ["--mic", "--system", "--seconds", "-1"],
            ["--mic", "--system", "--seconds", "86401"], ["--mic", "--mic", "--system"],
            ["--local-file", "x", "--peer-input", "p"], ["--system", "--peer-input", "p", "--mic"],
            ["--local-file", "x", "--peer-file", "y", "--mic"], ["--mic", "--system", "--save"]
        ] {
            XCTAssertThrowsError(try DuplexOptions(args + ["--pcm"]), "\(args)")
        }
        let split = try DuplexOptions(["--local-input", "a", "--peer-input", "a", "--peer-channel", "2",
                                       "--seconds", "2", "--pcm"])
        XCTAssertEqual(split.local, .device(uid: "a", channel: 1))
        XCTAssertEqual(split.peer, .device(uid: "a", channel: 2))
        XCTAssertEqual(split.limit, 32_000)
        let live = try DuplexOptions(["--mic", "--system", "--pcm"])
        XCTAssertEqual(live.local, .device(uid: nil, channel: 1))
        XCTAssertEqual(live.peer, .system)
    }
}
