import XCTest
import JimakuCore
@testable import JimakuApp

private actor ReplyRecognizer: LanguageDetectingSpeechRecognizer, LanguageDetectionResetting {
    private(set) var resets = 0
    private(set) var windows: [AudioWindow] = []
    var answers: [DetectedSpeech]

    init(_ answers: [DetectedSpeech]) { self.answers = answers }
    func resetLanguageDetection() async { resets += 1 }
    func recognize(_ window: AudioWindow) async throws -> String { throw CancellationError() }
    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech {
        windows.append(window)
        return answers.removeFirst()
    }
}

final class UnattributedRepliesTests: XCTestCase {
    private func syllable(_ count: Int) -> [Float] {
        (0..<count).map { n in
            let phase = 2 * Double.pi * 175 * Double(n) / Double(AudioPair.rate)
            return Float(0.08 * sin(phase) + 0.04 * sin(2 * phase))
        }
    }

    @MainActor
    func testPureTonesDoNotReachTheRecognizerOrConsumeABlock() async throws {
        let recognizer = ReplyRecognizer([.init(text: "はい", language: .japanese)])
        let captions = UnattributedReplies(recognizer: recognizer, language: "auto")
        for frequency in [180.0, 330.0, 770.0, 1_000.0] {
            let samples: [Float] = (0..<3_520).map { n in
                let phase = 2 * Double.pi * frequency * Double(n) / Double(AudioPair.rate)
                return Float((sin(phase) * 491.52).rounded()) / 32_768
            }
            let result = try await captions.transcribe(ReplyAudio(start: 0, samples: samples))
            XCTAssertNil(result)
        }
        let kept = try await captions.transcribe(ReplyAudio(start: 0, samples: syllable(3_520)))
        XCTAssertEqual(kept?.caption.block, 1)
        XCTAssertEqual(captions.statistics.attempted, 1)
        XCTAssertEqual(captions.statistics.rejectedTones, 4)
    }

    @MainActor
    func testEachReplyUsesOnlyItsOwnAudioAndEmitsOneSourceOnlyUpdate() async throws {
        let recognizer = ReplyRecognizer([.init(text: "はい", language: .japanese),
                                          .init(text: "[silence]", language: nil),
                                          .init(text: "Thanks.", language: .english)])
        let captions = UnattributedReplies(recognizer: recognizer, language: "auto")
        let sound = syllable(3_520)
        let a = try await captions.transcribe(ReplyAudio(start: 0, samples: sound))
        let empty = try await captions.transcribe(ReplyAudio(start: 8_000, samples: sound))
        let b = try await captions.transcribe(ReplyAudio(start: 32_000, samples: sound))
        XCTAssertNil(empty)
        XCTAssertEqual(a?.from, .japanese)
        XCTAssertEqual(a?.caption.start, 0)
        XCTAssertEqual(a?.caption.end, 0.22)
        XCTAssertEqual(a?.caption.source, "はい")
        XCTAssertEqual(b?.from, .english)
        XCTAssertEqual(b?.caption.start, 2)
        XCTAssertNotEqual(a?.caption.block, b?.caption.block)
        XCTAssertEqual(captions.statistics.attempted, 3)
        XCTAssertEqual(captions.statistics.emitted, 2)
        let resets = await recognizer.resets
        let windows = await recognizer.windows
        XCTAssertEqual(resets, 3)
        XCTAssertEqual(windows.count, 3)
        for w in windows {
            XCTAssertEqual(w.stage, .final)
            XCTAssertFalse(w.hasBoundaryContext)
            XCTAssertEqual(Array(w.samples.dropFirst(3_200).dropLast(5_600)), sound)
            XCTAssertFalse(w.samples.prefix(3_200).contains { $0 != 0 })
            XCTAssertFalse(w.samples.suffix(5_600).contains { $0 != 0 })
        }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(b))) as? [String: Any]
        XCTAssertEqual(json?["side"] as? String, "unknown")
        XCTAssertEqual(json?["sourceOnly"] as? Bool, true)
        XCTAssertNil(json?["to"])
        XCTAssertNil(json?["synthesis"])
        let caption = try XCTUnwrap(json?["caption"] as? [String: Any])
        XCTAssertEqual(caption["source"] as? String, "Thanks.")
        XCTAssertEqual(caption["translationComplete"] as? Bool, false)
        XCTAssertNil(caption["translation"])
    }

    @MainActor
    func testFixedLanguageDoesNotImplyIdentity() async throws {
        let recognizer = ReplyRecognizer([.init(text: "わかりました", language: nil)])
        let captions = UnattributedReplies(recognizer: recognizer, language: "ja")
        let update = try await captions.transcribe(ReplyAudio(start: 0, samples: syllable(4_800)))
        XCTAssertEqual(update?.from, .japanese)
        XCTAssertEqual(update?.side, "unknown")
        XCTAssertEqual(update?.caption.sourceLanguage, .japanese)
    }
}
