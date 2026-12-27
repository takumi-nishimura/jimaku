import XCTest
@testable import JimakuApp

final class ReprocessingTests: XCTestCase {
    let saved = SessionMetadata(schema: 2, id: "before", provider: "jimaku", input: "microphone",
                                language: "ja", target: "off", engine: "whispercpp", startedAt: Date(),
                                recording: true, speakers: true, reprocessOf: nil, segmentation: nil)
    var available = ReplayResources(mlxFull: true, cppFull: true, whisper: true, recordedModel: true,
                                    constrained: false, scratchSpace: true)

    func testUsesOneFullModelForTranscriptionOnly() throws {
        var options = try LiveOptions(["--json"], defaults: saved)
        XCTAssertTrue(options.automaticReplay)
        options.selectReplay(available)
        XCTAssertEqual(options.engine, .cohere)
        XCTAssertNil(options.speech)
        XCTAssertEqual(options.recordingPlan, .fixed(seconds: 24, padding: 3))
        XCTAssertFalse(options.enableVad)
        XCTAssertTrue(options.speakers)
        XCTAssertEqual(options.source, "ja")
        available.mlxFull = false
        options = try LiveOptions([], defaults: saved)
        options.selectReplay(available)
        XCTAssertEqual(options.engine, .speechcpp)
        XCTAssertEqual(options.speech?.model, .cohere)
        XCTAssertEqual(options.speech?.streaming, false)
    }

    func testRespectsManualSelectionAndLiveSettings() throws {
        for args in [["--engine", "whispercpp"], ["--segmentation", "live"], ["--no-vad"],
                     ["--drafts"], ["--low-power"], ["--engine", "cohere", "--whole-file"]] {
            XCTAssertFalse(try LiveOptions(args, defaults: saved).automaticReplay)
        }
        XCTAssertFalse(try LiveOptions([]).automaticReplay)
        XCTAssertThrowsError(try LiveOptions(["--segmentation", "live"]))
        XCTAssertThrowsError(try LiveOptions(["--whole-file", "--segmentation", "live"], defaults: saved))
        var translation = try LiveOptions(["--to", "en"], defaults: saved)
        translation.selectReplay(available)
        XCTAssertEqual(translation.engine, .whispercpp)
        XCTAssertEqual(translation.target, "en")
        XCTAssertNil(translation.recordingPlan)
        XCTAssertEqual(translation.replayReason, "translation")
    }

    func testResourceLimitsRetainOriginalPipeline() throws {
        for reason in ["scratch", "power", "no_full_model"] {
            var r = available
            r.scratchSpace = reason != "scratch"
            r.constrained = reason == "power"
            r.cppFull = reason != "no_full_model"
            r.mlxFull = r.cppFull
            var options = try LiveOptions([], defaults: saved)
            options.selectReplay(r)
            XCTAssertNil(options.recordingPlan)
            XCTAssertEqual(options.engine, .whispercpp)
            XCTAssertEqual(options.replayReason, reason)
        }
    }

    func testNeverSwitchesCPUOnlySpeechToMLX() throws {
        var options = try LiveOptions([], defaults: saved)
        options.engine = .speechcpp
        options.speech = SpeechOptions(model: .haas, device: "cpu", streaming: true)
        available.cppFull = false
        options.selectReplay(available)
        XCTAssertNil(options.recordingPlan)
        XCTAssertEqual(options.speech?.model, .haas)
        available.cppFull = true
        options.selectReplay(available)
        XCTAssertEqual(options.speech?.model, .cohere)
        XCTAssertEqual(options.speech?.device, "cpu")
        XCTAssertEqual(options.speech?.streaming, false)
    }
}
