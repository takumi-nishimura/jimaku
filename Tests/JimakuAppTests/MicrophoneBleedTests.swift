import XCTest
@testable import JimakuApp

final class MicrophoneBleedTests: XCTestCase {
    private func signal(seed: UInt64, count: Int) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return (Float(state >> 48) / 65_536 - 0.5) * 0.5
        }
    }

    private func filter(_ a: [Float], _ b: [Float], step: Int = 341) -> ([Float], [Float], MicrophoneBleed.Counts) {
        var filter = MicrophoneBleed()
        var output = [AudioPair]()
        for start in stride(from: 0, to: a.count, by: step) {
            let range = start..<min(start + step, a.count)
            output += filter.append(AudioPair(start: start, local: Array(a[range]), peer: Array(b[range])))
        }
        output += filter.finish()
        var cursor = 0
        for pair in output {
            XCTAssertEqual(pair.start, cursor)
            XCTAssertEqual(pair.local.count, pair.peer.count)
            cursor += pair.local.count
        }
        XCTAssertEqual(cursor, a.count)
        return (output.flatMap(\.local), output.flatMap(\.peer), filter.counts)
    }

    func testDelayedCopyAndPolarityReversalDoNotChangeTheStrongerSide() {
        let a = signal(seed: 1, count: 32_000)
        let b = Array(repeating: Float(0), count: 159) + a.dropLast(159).map { -0.24 * $0 }
        let normal = filter(a, b)
        XCTAssertEqual(normal.0, a)
        XCTAssertTrue(normal.1.allSatisfy { $0 == 0 })
        XCTAssertEqual(normal.2.peerMuted, a.count)
        let reversed = filter(b, a, step: 1_280)
        XCTAssertEqual(reversed.0, normal.1)
        XCTAssertEqual(reversed.1, a)
        XCTAssertEqual(reversed.2.localMuted, a.count)
    }

    func testUnrelatedSimultaneousSignalsArePreservedEvenWithALargeLevelDifference() {
        let a = signal(seed: 13, count: 42_299)
        let b = signal(seed: 29, count: a.count).map { $0 / 8 }
        let output = filter(a, b)
        XCTAssertEqual(output.0, a)
        XCTAssertEqual(output.1, b)
        XCTAssertEqual(output.2, .init())
        let silence = [Float](repeating: 0, count: a.count)
        XCTAssertEqual(filter(a, silence).2, .init())
    }

    func testIdenticalFeedsDoNotGetAssignedToASpeaker() {
        let a = signal(seed: 41, count: 25_600)
        let result = filter(a, a)
        XCTAssertTrue(result.0.allSatisfy { $0 == 0 })
        XCTAssertTrue(result.1.allSatisfy { $0 == 0 })
        XCTAssertEqual(result.2.ambiguous, a.count)
    }

    func testSingleTalkDelayEstimateRemovesLeakageDuringOverlapAndLeavesLaterSilenceAlone() {
        let n = 12_800
        let direct = signal(seed: 19, count: 3 * n)
        let other = signal(seed: 101, count: n).map { $0 * 0.3 }
        var mic = Array(repeating: Float(0), count: direct.count)
        for i in 32..<(2 * n) { mic[i] = 0.35 * direct[i - 32] }
        for i in 0..<n { mic[i + n] += other[i] }
        let result = filter(direct, mic)
        XCTAssertEqual(result.0, direct)
        XCTAssertEqual(result.2.peerMuted, n)
        XCTAssertEqual(result.2.peerCorrected, n)
        let difference = zip(result.1[n..<(2 * n)], other).map { abs($0 - $1) }.max() ?? .infinity
        XCTAssertLessThan(difference, 0.00001)
        XCTAssertTrue(result.1.suffix(n).allSatisfy { $0 == 0 })
    }

    func testIsolatedLagOutlierDoesNotResetAnEstablishedLeakagePath() {
        let chunk = 1_280
        let a = signal(seed: 53, count: 8 * chunk)
        var b = [Float](repeating: 0, count: a.count)
        for i in 0..<b.count {
            let offset = i / chunk == 4 ? 64 : 40
            let level: Float = i / chunk == 5 ? 0.52 : 0.42
            if i >= offset { b[i] = level * a[i - offset] }
        }
        for step in [1_280, 719, 80] {
            let output = filter(a, b, step: step)
            XCTAssertEqual(output.0, a)
            XCTAssertEqual(output.2.peerMuted, b.count)
            XCTAssertEqual(output.2.ambiguous, 0)
        }
    }

    func testExplicitModeAppliesOnlyToAMicrophonePairOrFiles() throws {
        let options = try DuplexOptions(["--mic", "--peer-input", "x", "--suppress-bleed", "--json"])
        XCTAssertTrue(options.suppressBleed)
        XCTAssertFalse(try DuplexOptions(["--mic", "--peer-input", "x", "--pcm"]).suppressBleed)
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--suppress-bleed", "--json"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--peer-pid", "123", "--suppress-bleed", "--pcm"]))
    }

    func testChannelCalibrationPrecedesLeakageDecisionsAndRejectsInvalidLevels() throws {
        let args = ["--mic", "--peer-input", "b", "--suppress-bleed", "--pcm", "--local-gain-db"]
        for value in ["inf", "nan", "25", "-24.1", ""] {
            XCTAssertThrowsError(try DuplexOptions(args + [value]))
        }
        let a = signal(seed: 5, count: 12_800)
        let b = Array(repeating: Float(0), count: 41) + a.dropLast(41).map { $0 * 0.3 }
        let raw = AudioPair(start: 100, local: a.map { 0.42 * $0 }, peer: b)
        let options = try DuplexOptions(args + ["7.5"])
        let corrected = options.gain.apply(raw)
        XCTAssertEqual(corrected.start, raw.start)
        XCTAssertEqual(corrected.peer, b)
        XCTAssertEqual(filter(corrected.local, corrected.peer).2.peerMuted, a.count)
        let saturated = options.gain.apply(AudioPair(start: 0, local: [0.6, -0.7], peer: [0, 0]))
        XCTAssertEqual(saturated.local, [1, -1])
    }
}
