import XCTest
@testable import JimakuApp

final class DuplexTranslationTests: XCTestCase {
    private let inputs = ["--local-input", "a", "--system", "--json"]
    private let outputs = ["--speak", "--local-output", "b", "--peer-output", "c"]

    func testTurnTakingFollowsTheListenerAndIsOptIn() throws {
        XCTAssertFalse(try XCTUnwrap(DuplexOptions(inputs).translation).turnTaking)
        XCTAssertFalse(try XCTUnwrap(DuplexOptions(inputs).translation).captionSettings.joinForcedTranslations)
        XCTAssertTrue(try XCTUnwrap(DuplexOptions(inputs + ["--turn-taking"]).translation).turnTaking)
        let options = try DuplexOptions(inputs + outputs + ["--turn-taking", "--speech-interrupt", "--local-language", "en"])
        XCTAssertTrue(try XCTUnwrap(options.translation).turnTaking)
        XCTAssertTrue(try XCTUnwrap(options.translation).captionSettings.joinForcedTranslations)
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--pcm", "--turn-taking"]))
        let localBusy = TurnCursor.Wait(local: true, peer: false)
        XCTAssertTrue(TranslationChannel.Side.peer.waitsForListener(localBusy))
        XCTAssertFalse(TranslationChannel.Side.local.waitsForListener(localBusy))
    }

    func testIncompatibleModesAndInvalidRoutesFailBeforeWorkersStart() {
        for extra in [
            ["--pcm"], ["--machine-readable"], ["--speak"], ["--speak", "--local-output", "b"],
            ["--peer-output", "b"], ["--speech-interrupt"], ["--speak", "--speech-wav", "x"],
            ["--speak", "--local-output", "b", "--peer-output", "b"],
            ["--speak", "--local-output", "b", "--peer-output", "a"],
            ["--speak", "--local-output", "a", "--peer-output", "b"],
            ["--local-language", "auto"], ["--peer-pid", "12"], ["--voice-reference", "wav"],
            ["--engine", "speechcpp", "--speech-model", "haas-ja-v1.5"],
            ["--engine", "speechcpp", "--local-model", "haas-ja-v1.5"],
            ["--engine", "speechcpp", "--speech-model", "cohere-transcribe-2.0", "--speech-stream"],
            outputs + ["--voice-reference", "wav", "--voice-transcript", "txt", "--local-language", "en"]
        ] {
            XCTAssertThrowsError(try DuplexOptions(inputs + extra), "\(extra)")
        }
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--peer-pid", "0", "--pcm"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--peer-pid", "2", "--peer-channel", "1", "--json"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--pcm", "--speak"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--pcm", "--engine", "cohere"]))
    }

    func testLinkedVoiceRequiresExplicitJapaneseLocalSpeechAndSeparateInputs() throws {
        let args = inputs + outputs + ["--tts-profile"]
        let config = try XCTUnwrap(DuplexOptions(args).translation)
        XCTAssertEqual(config.local.reference, .linked)
        XCTAssertNil(config.peer.reference)
        XCTAssertThrowsError(try DuplexOptions(inputs + ["--tts-profile"]))
        XCTAssertThrowsError(try DuplexOptions(args + ["--local-language", "en"]))
        XCTAssertThrowsError(try DuplexOptions(args + ["--voice-reference", "x", "--voice-transcript", "y"]))
        XCTAssertThrowsError(try LiveOptions(["--from", "ja", "--to", "en", "--tts-profile"]))
        XCTAssertThrowsError(try LiveOptions(["--from", "en", "--to", "ja", "--tts-profile", "--speak"]))
        XCTAssertThrowsError(try LiveOptions(["--from", "ja", "--to", "en", "--tts-profile", "--speak",
                                             "--machine-readable"]))
    }

    func testLanguageAndModelsAreBoundToTheSourceSide() throws {
        let args = ["--engine", "speechcpp", "--local-model", "haas-ja-v1.5",
                    "--peer-model", "nemotron-3.5-asr-streaming-0.6b", "--speech-stream",
                    "--voice-reference", "wav", "--voice-transcript", "txt"]
        let options = try DuplexOptions(inputs + outputs + args)
        let config = try XCTUnwrap(options.translation)
        XCTAssertEqual(config.local.source, "ja")
        XCTAssertEqual(config.local.target, "en")
        XCTAssertNotNil(config.local.reference)
        XCTAssertEqual(config.local.speech?.model, .haas)
        XCTAssertEqual(config.peer.source, "en")
        XCTAssertEqual(config.peer.target, "ja")
        XCTAssertNil(config.peer.reference)
        XCTAssertEqual(config.peer.speech?.model, .nemotron)
        XCTAssertTrue(config.peer.speech?.streaming == true)
        XCTAssertTrue(config.local.translateFinalOnly && config.peer.translateFinalOnly)
        let reversed = try DuplexOptions(["--mic", "--peer-pid", "12", "--json", "--local-language", "en"])
        XCTAssertEqual(reversed.peer, .process(12))
        XCTAssertEqual(reversed.translation?.local.target, "ja")
        XCTAssertEqual(reversed.translation?.peer.target, "en")
    }
}
