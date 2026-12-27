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
        XCTAssertNil(json?["speakerUpdatePossible"])
        XCTAssertNil(json?["to"])
        XCTAssertNil(json?["synthesis"])
        let caption = try XCTUnwrap(json?["caption"] as? [String: Any])
        XCTAssertEqual(caption["source"] as? String, "Thanks.")
        XCTAssertEqual(caption["translationComplete"] as? Bool, false)
        XCTAssertNil(caption["translation"])
    }

    @MainActor
    func testLaterEvidenceOnlyUpdatesTheOriginalCaptionKeyOnce() async throws {
        let recognizer = ReplyRecognizer([.init(text: "お願いします", language: .japanese)])
        let captions = UnattributedReplies(recognizer: recognizer, language: "ja", resolveReplies: true)
        let voice = syllable(9_600)
        let quiet = [Float](repeating: 0, count: 6_400)
        let pair = AudioPair(start: 640, local: [Float](repeating: 0, count: 16_000), peer: voice + quiet)
        let original = try await captions.transcribe(ReplyAudio(start: 640, samples: voice), projection: pair)
        XCTAssertEqual(original?.side, "unknown")
        XCTAssertEqual(original?.caption.source, "お願いします")
        XCTAssertEqual(original?.speakerUpdatePossible, true)
        XCTAssertNil(captions.advance(through: 20_000, speech: false, link: nil))
        let link = ReplyLink(start: 640, end: 10_240, side: .peer, anchorStart: 20_000, anchorEnd: 52_000)
        let event = try XCTUnwrap(captions.advance(through: 58_400, speech: true, link: link))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        let target = try XCTUnwrap(json["speakerUpdate"] as? [String: Any])
        XCTAssertEqual(target["side"] as? String, "unknown")
        XCTAssertEqual(target["block"] as? Int, original?.caption.block)
        XCTAssertEqual(target["revision"] as? Int, original?.caption.revision)
        XCTAssertEqual(json["estimatedSide"] as? String, "peer")
        XCTAssertEqual(json["estimated"] as? Bool, true)
        XCTAssertEqual(json["sourceOnly"] as? Bool, true)
        XCTAssertEqual(json["anchor"] as? [String: Int], ["start": 20_000, "end": 52_000])
        XCTAssertEqual(Set(json.keys), ["speakerUpdate", "estimatedSide", "estimated", "sourceOnly", "anchor"])
        XCTAssertNil(captions.advance(through: 96_000, speech: true, link: link))
        XCTAssertEqual(captions.statistics.emitted, 1)
        XCTAssertEqual(captions.statistics.resolved, 1)
        let windows = await recognizer.windows
        XCTAssertEqual(windows.count, 1)
    }

    @MainActor
    func testEarlierEvidenceCanLabelOnlyAnEmittedReplyAndConsumesTheLaterOpportunity() async throws {
        let link = ReplyLink(start: 39_680, end: 49_920, side: .local, anchorStart: 0, anchorEnd: 25_600)
        let later = ReplyLink(start: link.start, end: link.end, side: .local, anchorStart: 60_800, anchorEnd: 92_800)
        let voice = syllable(10_240)
        let pair = AudioPair(start: link.start, local: voice + [Float](repeating: 0, count: 6_400),
                             peer: [Float](repeating: 0, count: 16_640))
        for text in ["お願いします", "[silence]"] {
            let recognizer = ReplyRecognizer([.init(text: text, language: .japanese)])
            let captions = UnattributedReplies(recognizer: recognizer, language: "ja", resolveReplies: true)
            XCTAssertNil(captions.advance(through: 56_320, speech: true, link: link))
            let original = try await captions.transcribe(ReplyAudio(start: pair.start, samples: voice), projection: pair)
            let update = captions.resolve(link)
            if text == "[silence]" {
                XCTAssertNil(original)
                XCTAssertNil(update)
            } else {
                XCTAssertEqual(original?.side, "unknown")
                XCTAssertEqual(original?.speakerUpdatePossible, true)
                XCTAssertEqual(update?.speakerUpdate.block, original?.caption.block)
                XCTAssertEqual(update?.estimatedSide, .local)
                XCTAssertEqual(update?.anchor, IsolationSpan(start: 0, end: 25_600))
            }
            XCTAssertNil(captions.resolve(link))
            XCTAssertNil(captions.advance(through: 99_200, speech: true, link: later))
            XCTAssertEqual(captions.statistics.resolved, original == nil ? 0 : 1)
            XCTAssertEqual(captions.statistics.attempted, 1)
        }
    }

    @MainActor
    func testDefinitiveUnknownNeverWaitsForOrAcceptsALaterLabel() async throws {
        for reason in ["brief", "notRetained", "separated", "residual", "overlap"] {
            let recognizer = ReplyRecognizer([.init(text: "はい", language: .japanese)])
            let captions = UnattributedReplies(recognizer: recognizer, language: "ja", resolveReplies: true)
            let sound = syllable(reason == "brief" ? 7_680 : 8_000)
            let origin: ReplyAudio.Origin = reason == "residual" ? .residual : reason == "separated" ? .separated : .mixture
            let audio = ReplyAudio(start: 0, samples: sound, origin: origin)
            let pair = AudioPair(start: 0, local: sound + [Float](repeating: 0, count: 6_400),
                                 peer: [Float](repeating: 0, count: sound.count + 6_400))
            let overlaps = reason == "overlap" ? [IsolationSpan(start: 0, end: 3_200)] : nil
            let result = try await captions.transcribe(audio, overlaps: overlaps, projection: reason == "notRetained" ? nil : pair)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(result))) as? [String: Any]
            XCTAssertEqual(json?["side"] as? String, "unknown", reason)
            XCTAssertEqual(json?["speakerUpdatePossible"] as? Bool, false, reason)
            XCTAssertNil(json?["estimatedSide"])
            XCTAssertEqual(result?.caption.source, "はい")
            let link = ReplyLink(start: 0, end: sound.count, side: .local, anchorStart: 16_000, anchorEnd: 48_000)
            XCTAssertNil(captions.advance(through: 54_400, speech: true, link: link), reason)
            XCTAssertEqual(captions.statistics.resolved, 0)
        }
    }

    @MainActor
    func testStaleUnpublishedOrMismatchedRepliesStayUnknown() async throws {
        let voice = syllable(8_000)
        let pair = AudioPair(start: 0, local: voice + [Float](repeating: 0, count: 6_400),
                             peer: [Float](repeating: 0, count: 14_400))
        let link = ReplyLink(start: 0, end: 8_000, side: .local, anchorStart: 20_000, anchorEnd: 52_000)
        for reason in ["disabled", "empty", "intervening", "expired", "span", "speaker", "separated", "overlap"] {
            let answer = reason == "empty" ? "[silence]" : "なるほど"
            let recognizer = ReplyRecognizer([.init(text: answer, language: .japanese)])
            let captions = UnattributedReplies(recognizer: recognizer, language: "auto", resolveReplies: reason != "disabled")
            let audio = ReplyAudio(start: 0, samples: voice, origin: reason == "separated" ? .separated : .mixture)
            let overlaps = reason == "overlap" ? [IsolationSpan(start: 0, end: 3_200)] : nil
            _ = try await captions.transcribe(audio, overlaps: overlaps, projection: pair)
            if reason == "intervening" || reason == "expired" {
                XCTAssertNil(captions.advance(through: reason == "expired" ? 40_320 : 18_240,
                                              speech: reason == "intervening", link: nil))
            }
            let first = ReplyLink(start: 0, end: reason == "span" ? 8_320 : 8_000,
                                  side: reason == "speaker" ? .peer : .local, anchorStart: 20_000, anchorEnd: 52_000)
            XCTAssertNil(captions.advance(through: 58_400, speech: true, link: first), reason)
            XCTAssertNil(captions.advance(through: 96_000, speech: true, link: link), reason)
            XCTAssertEqual(captions.statistics.resolved, reason == "disabled" ? nil : 0)
        }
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
