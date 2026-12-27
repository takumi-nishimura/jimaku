import XCTest
@testable import JimakuApp

final class ReprocessingTests: XCTestCase {
    let saved = SessionMetadata(schema: 2, id: "before", provider: "jimaku", input: "microphone",
                                language: "ja", target: "off", engine: "whispercpp", startedAt: Date(),
                                recording: true, speakers: true, reprocessOf: nil, segmentation: nil)
    var available = ReplayResources(mlxFull: true, cppFull: true, whisper: true, recordedModel: true,
                                    constrained: false, scratchSpace: true)

    func testRecordingShortcutAndIncompatibleAutomaticRequests() throws {
        let shorthand = try LiveOptions(["record", "folder", "--mic", "--no-profile"])
        XCTAssertTrue(shorthand.mic && shorthand.record && shorthand.autoReprocess && shorthand.skipProfile)
        XCTAssertNil(shorthand.target)
        guard case .directory(let path) = shorthand.save else { return XCTFail("Missing recording destination") }
        XCTAssertEqual(path.lastPathComponent, "folder")
        let automatic = try LiveOptions(["record", "--to", "en"])
        XCTAssertEqual(automatic.target, "en")
        guard case .automatic = automatic.save else { return XCTFail("Missing timestamped destination") }
        XCTAssertFalse(try LiveOptions(["--save", "--record"]).autoReprocess)
        XCTAssertThrowsError(try LiveOptions(["record", "--save"]))
        for args in [["--save"], ["--record"], ["--save", "--record", "--machine-readable"]] {
            XCTAssertThrowsError(try LiveOptions(args + ["--auto-reprocess"]))
        }
        XCTAssertThrowsError(try LiveOptions(["--auto-reprocess"], defaults: saved))
    }

    func testRecordingWithoutReplayIsExplicitAndDoesNotChangeLiveDefaults() throws {
        let options = try LiveOptions(["record", "--mic", "meeting folder", "--no-reprocess", "--speakers"])
        XCTAssertTrue(options.mic && options.record && options.speakers)
        XCTAssertFalse(options.autoReprocess)
        XCTAssertNil(options.target)
        guard case .directory(let directory) = options.save else { return XCTFail("Missing destination") }
        XCTAssertEqual(directory.lastPathComponent, "meeting folder")
        let saved = try LiveOptions(["--mic", "--save", "--record"])
        XCTAssertEqual(saved.target, "auto")
        XCTAssertFalse(saved.autoReprocess)
        for args in [["--no-reprocess"], ["record", "one", "two"], ["record", ""],
                     ["record", "--file", "--no-reprocess", "two"], ["record", "--record"],
                     ["record", "--no-reprocess", "--auto-reprocess"],
                     ["record", "--machine-readable", "--no-reprocess"],
                     ["record", "--no-reprocess", "--no-reprocess"]] {
            XCTAssertThrowsError(try LiveOptions(args), "\(args)")
        }
    }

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
