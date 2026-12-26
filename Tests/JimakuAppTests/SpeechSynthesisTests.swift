import XCTest
import JimakuCore
@testable import JimakuApp

final class SpeechSynthesisTests: XCTestCase {
    private func caption(_ block: Int, _ text: String, draft: Bool = false, complete: Bool = true) throws -> Caption {
        let fields: [String: Any] = [
            "block": block, "revision": 2, "stage": draft ? "draft" : "final",
            "start": 0, "end": 1, "source": "いいえ", "translation": text,
            "translationComplete": complete
        ]
        return try JSONDecoder().decode(Caption.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testOnlyCompletedFinalTranslationIsSpokenAndExactlyOnce() throws {
        var gate = SpeechGate()
        XCTAssertNil(gate.observe(try caption(1, "Yes", draft: true), target: .english, interrupt: false))
        XCTAssertNil(gate.observe(try caption(1, "Yes", complete: false), target: .english, interrupt: false))
        XCTAssertNil(gate.observe(try caption(1, "..."), target: .english, interrupt: false))
        XCTAssertNil(gate.observe(try caption(1, "No"), target: nil, interrupt: false))
        XCTAssertEqual(gate.observe(try caption(1, " No. "), target: .english, interrupt: false),
                       .init(block: 1, language: .english, text: "No."))
        XCTAssertNil(gate.observe(try caption(1, "No."), target: .english, interrupt: false))
        XCTAssertNotNil(gate.observe(try caption(2, "No."), target: .english, interrupt: false))
    }

    func testOnlyInterruptionDropsLateTranslationOfAnOlderTurn() throws {
        for interrupt in [false, true] {
            var gate = SpeechGate()
            XCTAssertNil(gate.observe(try caption(2, "", draft: true), target: .english, interrupt: interrupt))
            let late = gate.observe(try caption(1, "No."), target: .english, interrupt: interrupt)
            XCTAssertEqual(late == nil, interrupt)
            XCTAssertNotNil(gate.observe(try caption(2, "No."), target: .english, interrupt: interrupt))
        }
    }

    func testSynthesizerRejectsCrossTalkBadOrderBadPCMAndTruncatedAudio() throws {
        func parse(_ line: String) throws -> SpeechResponse.Message {
            try JSONDecoder().decode(SpeechResponse.Message.self, from: Data(line.utf8))
        }
        var decoder = SpeechResponse(id: "1", rate: 24000)
        for line in [
            #"{"type":"chunk","id":"2","seq":0,"pcm":"AQI="}"#,
            #"{"type":"chunk","id":"1","seq":1,"pcm":"AQI="}"#,
            #"{"type":"chunk","id":"1","seq":0,"pcm":"AA=="}"#,
            #"{"type":"chunk","id":"1","seq":0,"pcm":"_"}"#,
            #"{"type":"end","id":"1","samples":0,"stop":"complete"}"#,
        ] {
            XCTAssertThrowsError(try decoder.accept(parse(line)))
        }
        let chunk = try parse(#"{"type":"chunk","id":"1","seq":0,"pcm":"AQI="}"#)
        XCTAssertEqual(try decoder.accept(chunk), .audio(Data([1, 2])))
        XCTAssertThrowsError(try decoder.accept(chunk))
        XCTAssertThrowsError(try decoder.accept(parse(#"{"type":"end","id":"1","samples":2,"stop":"complete"}"#)))
        XCTAssertThrowsError(try decoder.accept(parse(#"{"type":"end","id":"1","samples":1,"stop":"length"}"#)))
        XCTAssertEqual(try decoder.accept(parse(#"{"type":"end","id":"1","samples":1,"stop":"complete"}"#)), .complete)
    }

    func testWaveFileUsesTheSynthesisRateAndOriginalPCM() {
        let pcm = Data([0, 128, 255, 127])
        for rate in [24_000, 48_000] {
            let wav = SpeechWAV.encode(pcm, rate: rate)
            XCTAssertEqual(wav.count, 48)
            XCTAssertEqual(wav[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, UInt32(rate))
            XCTAssertEqual(wav.suffix(4), pcm)
        }
    }
}
