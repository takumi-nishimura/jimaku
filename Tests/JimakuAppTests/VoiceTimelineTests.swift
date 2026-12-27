import AVFoundation
import XCTest
@testable import JimakuApp

final class VoiceTimelineTests: XCTestCase {
    func testOnlyMergesContiguousTurnsAndAbstainsAcrossOverlap() {
        var t = VoiceTimeline()
        t.append([.init(start: 0, end: 1, speaker: 1)])
        t.append([.init(start: 1, end: 2.1, speaker: 1), .init(start: 2.1, end: 3.1, speaker: 2),
                  .init(start: 3.1, end: 3.3, speaker: nil), .init(start: 3.3, end: 4.6, speaker: 2),
                  .init(start: 5, end: 6, speaker: 2), .init(start: 6, end: 7, speaker: 1)])
        XCTAssertEqual(t.candidates.map(\.speaker), [1])
        XCTAssertEqual(t.candidates.map(\.start), [0])
        XCTAssertEqual(t.candidates.map(\.end), [2.1])
    }

    func testLongTurnsAreRecheckedWithNoShortTailOrOverlap() {
        var t = VoiceTimeline()
        t.append([.init(start: 1, end: 13.0000625, speaker: 3)])
        let windows = t.candidates
        XCTAssertEqual(windows.count, 3)
        XCTAssertTrue(windows.allSatisfy { (2...6).contains($0.end - $0.start) && $0.speaker == 3 })
        XCTAssertEqual(windows.first?.start, 1)
        XCTAssertEqual(windows.last?.end, 13.0000625)
        XCTAssertEqual(windows.dropLast().map(\.end), windows.dropFirst().map(\.start))
    }

    func testSeeksRetainExactSamplesIncludingAPartialReadAndFailAtEOF() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: path) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        do {
            let output = try AVAudioFile(forWriting: path, settings: format.settings)
            buffer.frameLength = buffer.frameCapacity
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<80_000 { channel[i] = Float(i) / 100_000 }
            try output.write(from: buffer)
        }
        let input = try AVAudioFile(forReading: path)
        let span = SpeakerTurn(start: 0.48, end: 3.93, speaker: 1)
        let pcm = try VoiceTimeline.read(span, file: input, buffer: buffer)
        XCTAssertEqual(pcm.count, 55_200)
        XCTAssertEqual(pcm.first, Float(7680) / 100_000)
        XCTAssertEqual(pcm.last, Float(62_879) / 100_000)
        XCTAssertThrowsError(try VoiceTimeline.read(.init(start: 3, end: 6, speaker: 1), file: input, buffer: buffer))
    }

    @MainActor
    func testProfileIsOnlyAppliedToOrdinaryReprocessingUnlessOptedOut() async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let source = state.appendingPathComponent("original")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let session = SessionMetadata(schema: 2, id: "old", provider: "jimaku", input: "microphone", language: "ja",
                                      target: "off", engine: "whispercpp", startedAt: Date(), recording: true,
                                      speakers: false, reprocessOf: nil, segmentation: nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(to: source.appendingPathComponent("session.json"))
        for name in ["audio.caf", "end.json"] {
            try Data().write(to: source.appendingPathComponent(name))
        }
        @MainActor func replay(_ args: [String]) throws -> LiveOptions {
            try LiveOptions.reprocessing(directory: source, arguments: ["--segmentation", "live"] + args, state: state)
        }
        XCTAssertFalse(try replay([]).matchProfile)
        try Data().write(to: state.appendingPathComponent("voice-profile.json"))
        XCTAssertTrue(try replay([]).matchProfile)
        XCTAssertTrue(try replay([]).speakers)
        XCTAssertFalse(try replay(["--machine-readable"]).matchProfile)
        XCTAssertFalse(try replay(["--no-speakers"]).matchProfile)
        XCTAssertFalse(try replay(["--no-profile"]).speakers)
        XCTAssertTrue(try replay(["--no-profile", "--speakers"]).speakers)
        XCTAssertFalse(try replay(["--no-profile", "--speakers"]).matchProfile)
        XCTAssertThrowsError(try LiveOptions(["--no-profile"]))
    }
}
