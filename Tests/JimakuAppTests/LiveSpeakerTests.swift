import AppKit
import JimakuCore
import XCTest
@testable import JimakuApp

final class LiveSpeakerTests: XCTestCase {
    private func turn(_ start: Double, _ end: Double, _ speaker: Int? = 1) -> SpeakerTurn {
        .init(start: start, end: end, speaker: speaker)
    }

    func testLiveSpeakerDisplayDoesNotRequireSavingOrEnrolling() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let live = try LiveOptions(["--mic", "--speakers"])
        XCTAssertTrue(live.showsLiveSpeakers)
        XCTAssertNil(live.save)
        XCTAssertFalse(live.record)
        XCTAssertNil(live.liveVoiceMode(in: state))
        let model = state.appendingPathComponent("models/ecapa-voxceleb")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data().write(to: model.appendingPathComponent("model.safetensors"))
        XCTAssertEqual(live.liveVoiceMode(in: state), .anonymous)
        try Data().write(to: state.appendingPathComponent("voice-profile.json"))
        XCTAssertEqual(live.liveVoiceMode(in: state), .registered)
        XCTAssertEqual(try LiveOptions(["record", "--speakers"]).liveVoiceMode(in: state), .registered)
        let anonymous = try LiveOptions(["--speakers", "--no-profile"])
        XCTAssertTrue(anonymous.showsLiveSpeakers)
        XCTAssertNil(anonymous.liveVoiceMode(in: state))
        for args in [[], ["--mic"], ["--speakers", "--no-speakers"], ["record", "--no-speakers"],
                     ["--speakers", "--save", "--headless"], ["--speakers", "--save", "--machine-readable"]] {
            let options = try LiveOptions(args)
            XCTAssertFalse(options.showsLiveSpeakers, "\(args)")
            XCTAssertNil(options.liveVoiceMode(in: state), "\(args)")
        }
        XCTAssertThrowsError(try LiveOptions(["--speakers", "--headless"]))
        XCTAssertThrowsError(try LiveOptions(["--speakers", "--check-audio"]))
    }

    func testDelayedMatchIsTimeLocalEvenWhenSpeakerNumberRecurs() {
        var timeline = LiveSpeakerTimeline()
        XCTAssertNil(timeline.label(for: 0..<3))
        timeline.accept(.window(through: 2, turns: [turn(0, 2)]))
        XCTAssertNil(timeline.label(for: 0..<3))
        XCTAssertEqual(timeline.label(for: 0..<3, draft: true), .speaker(1))
        timeline.accept(.window(through: 9, turns: [turn(2, 3), turn(3, 5, 2), turn(5, 6, 3), turn(6, 9)]))
        XCTAssertEqual(timeline.label(for: 0..<3), .speaker(1))
        timeline.accept(.match(turn(0, 2)))
        XCTAssertEqual(timeline.label(for: 0..<3), .speaker(1))
        XCTAssertEqual(timeline.label(for: 0..<2), .myself)
        timeline.accept(.match(turn(2, 3)))
        XCTAssertEqual(timeline.label(for: 0..<3), .myself)
        XCTAssertEqual(timeline.label(for: 3..<5), .speaker(2))
        XCTAssertEqual(timeline.label(for: 5..<6), .speaker(3))
        XCTAssertEqual(timeline.label(for: 6..<9), .speaker(1))
        timeline.accept(.window(through: 60, turns: []))
        timeline.accept(.match(turn(0, 3)))
        XCTAssertNil(timeline.label(for: 0..<3))
    }

    func testOverlapHandOffSilenceAndGroupedTranslationAreNeverAssignedToOnePerson() throws {
        var timeline = LiveSpeakerTimeline()
        timeline.accept(.window(through: 6, turns: [turn(0, 1), turn(2, 3), turn(3, 4, nil), turn(4, 5, 2), turn(5, 6)]))
        XCTAssertNil(timeline.label(for: 0..<2))
        XCTAssertNil(timeline.label(for: 1..<2))
        XCTAssertEqual(timeline.label(for: 2..<4), .multiple)
        XCTAssertEqual(timeline.label(for: 4..<6), .multiple)
        let json = #"{"block":2,"revision":2,"stage":"final","start":4,"end":5,"source":"B","translation":"A and B","translationStartBlock":1}"#
        let caption = try JSONDecoder().decode(Caption.self, from: Data(json.utf8))
        XCTAssertNil(caption.speakerSpan)
    }

    func testVoiceBufferFollowsDelayedDiarizerAcrossChunksAndDrainsItsTail() throws {
        let samples = (0..<96_000).map(Float.init)
        var pcm = LiveVoiceBuffer()
        let first = try pcm.consume(Array(samples[..<32_000]), turns: [turn(0.5, 1.5)], through: 1.5, final: false)
        XCTAssertTrue(first.isEmpty)
        let next = try pcm.consume(Array(samples[32_000...]), turns: [
            turn(1.5, 3), turn(3, 3.5, nil), turn(3.5, 5.5, 2)
        ], through: 5.5, final: false)
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.first?.samples, Array(samples[8_000..<48_000]))
        let last = try pcm.consume([], turns: [turn(5.5, 6, 2)], through: 6, final: true)
        XCTAssertEqual(last.count, 1)
        XCTAssertEqual(last.first?.samples, Array(samples[56_000...]))
        XCTAssertEqual(last.first?.turn.speaker, 2)
    }

    func testLongSpeechIsMatchedBeforeEndWithoutReusingOrLosingSamples() throws {
        var pcm = LiveVoiceBuffer()
        var chunks: [LiveVoiceBuffer.Candidate] = []
        for index in 0..<12 {
            let start = Double(index)
            chunks += try pcm.consume(Array(repeating: Float(index), count: 16_000),
                                      turns: [turn(start, start + 1)], through: start + 1, final: false)
        }
        XCTAssertFalse(chunks.isEmpty)
        chunks += try pcm.consume([], turns: [], through: 12, final: true)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.samples.count }, 12 * 16_000)
        XCTAssertTrue(chunks.allSatisfy { (32_000...96_000).contains($0.samples.count) })
        XCTAssertTrue(zip(chunks, chunks.dropFirst()).allSatisfy { $0.turn.end == $1.turn.start })
    }

    func testAContinuousFourSecondPhraseSurvivesFractionalWindowBoundaries() throws {
        var pcm = LiveVoiceBuffer()
        for index in 0..<4 {
            let start = Double(index) * 1.2
            let end = Double(index + 1) * 1.2
            let ready = try pcm.consume(
                Array(repeating: 0.2, count: 19_200),
                turns: [turn(index == 0 ? 0.48 : start.nextUp, end)], through: end, final: false
            )
            XCTAssertTrue(ready.isEmpty)
        }
        let ready = try pcm.consume(Array(repeating: 0, count: 19_200), turns: [], through: 6, final: false)
        XCTAssertEqual(ready.map(\.samples.count), [69_120])
    }

    func testRepeatedOrMisalignedRepliesDoNotFillGapsInEvidence() {
        var timeline = LiveSpeakerTimeline()
        timeline.accept(.window(through: 4, turns: [turn(0, 1), turn(2, 3)]))
        timeline.accept(.match(turn(0, 1)))
        timeline.accept(.match(turn(0, 1)))
        XCTAssertEqual(timeline.label(for: 0..<3), .speaker(1))
        timeline.accept(.match(turn(1, 2)))
        XCTAssertEqual(timeline.label(for: 0..<3), .speaker(1))
    }

    func testVoiceBufferAbstainsOnShortTurnsAndBoundsAudioWhenWindowsFallBehind() throws {
        var pcm = LiveVoiceBuffer()
        let first = try pcm.consume(Array(repeating: 0, count: 48_000),
                                    turns: [turn(0, 1.4), turn(1.4, 1.6, nil), turn(1.6, 3)],
                                    through: 3, final: true)
        XCTAssertTrue(first.isEmpty)
        XCTAssertThrowsError(try pcm.consume(Array(repeating: 0, count: 160_001), turns: [], through: 3, final: false))
    }

    func testRecheckRequiresRepeatedChangesWithoutOverlapOrSilence() throws {
        let samples = Array(repeating: Float(0.1), count: 64_000)
        var pcm = LiveVoiceBuffer()
        let early = try pcm.consume(Array(samples[..<32_000]), turns: [turn(0, 1), turn(1, 2, 2)],
                                    through: 2, final: false)
        XCTAssertTrue(early.isEmpty)
        let complete = try pcm.consume(Array(samples[32_000...]), turns: [turn(2, 3.5)], through: 4, final: false)
        XCTAssertEqual(complete.count, 1)
        XCTAssertNil(complete[0].turn.speaker)
        XCTAssertEqual(complete[0].samples.count, 56_000)
        for turns in [
            [turn(0, 1), turn(1, 2, nil), turn(2, 3, 2), turn(3, 4)],
            [turn(0, 1), turn(1.1, 2, 2), turn(2, 3.5)],
            [turn(0, 1), turn(1, 2, 2), turn(2, 3.5, 3)],
            [turn(0, 2), turn(2, 4, 2)]
        ] {
            var buffer = LiveVoiceBuffer()
            let spans = try buffer.consume(samples, turns: turns, through: 4, final: true)
            XCTAssertTrue(spans.allSatisfy { $0.turn.speaker != nil })
        }
    }

    func testGuestCorrectionIsLocalAndNeverCoversAnOverlap() {
        var timeline = LiveSpeakerTimeline()
        timeline.accept(.window(through: 9, turns: [
            turn(0, 1), turn(1, 2, 2), turn(2, 3), turn(4, 6, 2), turn(6, 7, nil), turn(7, 9, 2)
        ]))
        XCTAssertEqual(timeline.label(for: 0..<3), .multiple)
        timeline.accept(.guest(turn(0, 3, 3)))
        XCTAssertEqual(timeline.label(for: 0..<3), .speaker(3))
        XCTAssertEqual(timeline.label(for: 0..<6), .multiple)
        XCTAssertEqual(timeline.label(for: 4..<6), .speaker(2))
        timeline.accept(.guest(turn(4, 9, 3)))
        XCTAssertEqual(timeline.label(for: 4..<9), .multiple)
    }

    func testConfirmedChangesTakePrecedenceOverAReusedNumber() {
        var timeline = LiveSpeakerTimeline()
        timeline.accept(.window(through: 12, turns: [turn(0, 12)]))
        timeline.accept(.match(turn(0, 3)))
        timeline.accept(.guest(turn(3, 6, 2)))
        timeline.accept(.guest(turn(6, 9, 2)))
        timeline.accept(.guest(turn(9, 12, 3)))
        XCTAssertEqual(timeline.label(for: 0..<6), .multiple)
        XCTAssertEqual(timeline.label(for: 3..<9), .speaker(2))
        XCTAssertEqual(timeline.label(for: 6..<12), .multiple)
        XCTAssertEqual(timeline.label(for: 9..<12), .speaker(3))
    }

    @MainActor
    func testBadgeFitsBeforeAndAfterLateLabelWithoutReflowingText() async {
        let slot = CaptionSlotView()
        slot.primaryLabel.stringValue = "同じ字幕のまま話者だけが更新されます"
        slot.originalLabel.stringValue = "The original line."
        for scale: CGFloat in [0.85, 1, 1.2] {
            slot.configureSpeakerColumn(enabled: true, scale: scale, opacity: 1)
            slot.setSpeaker(nil)
            slot.frame.size = NSSize(width: 312, height: slot.measureHeight(forWidth: 312, lineSpacing: 4))
            slot.layoutLabels(lineSpacing: 4)
            let textFrame = slot.primaryLabel.frame
            for label in [LiveSpeakerLabel.speaker(1), .myself, .speaker(8), .multiple] {
                slot.setSpeaker(label)
                XCTAssertEqual(slot.speakerText.stringValue, label.title)
                XCTAssertFalse(slot.speakerBadge.isHidden)
                XCTAssertTrue(slot.bounds.contains(slot.speakerBadge.frame))
                XCTAssertGreaterThanOrEqual(slot.speakerText.frame.height, slot.speakerText.intrinsicContentSize.height)
                XCTAssertLessThanOrEqual(slot.speakerText.intrinsicContentSize.width, slot.speakerText.frame.width)
                XCTAssertFalse(slot.speakerBadge.frame.intersects(slot.primaryLabel.frame))
                XCTAssertEqual(slot.primaryLabel.frame, textFrame)
            }
        }
        slot.configureSpeakerColumn(enabled: false, scale: 1, opacity: 1)
        slot.setSpeaker(.speaker(1))
        slot.layoutLabels(lineSpacing: 4)
        XCTAssertTrue(slot.speakerBadge.isHidden)
        XCTAssertEqual(slot.primaryLabel.frame.width, slot.bounds.width)
    }
}
