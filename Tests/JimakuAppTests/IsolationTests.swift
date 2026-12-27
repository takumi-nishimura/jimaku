import XCTest
@testable import JimakuApp

final class IsolationTests: XCTestCase {
    func testSharedModeRequiresExplicitVoicePairAndDoesNotSpeak() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["local", "peer", "mixed"].map { folder.appendingPathComponent($0) }
        for file in files { try Data([0]).write(to: file) }
        let options = ["--local-reference", files[0].path, "--peer-reference", files[1].path, "--json"]
        let inputs = try DuplexOptions(["--shared-input", "mic", "--shared-channel", "3"] + options)
        XCTAssertEqual(inputs.local, .device(uid: "mic", channel: 3))
        XCTAssertEqual(inputs.peer, .separated)
        XCTAssertEqual(inputs.references?.peer.path, files[1].path)
        XCTAssertEqual(inputs.references?.speakerContext, false)
        let registered = ["--shared-mic", "--local-profile", "--peer-reference", files[1].path, "--json"]
        let registeredInput = try DuplexOptions(registered)
        XCTAssertEqual(registeredInput.references?.peer.path, files[1].path)
        XCTAssertNil(registeredInput.references?.local)
        XCTAssertEqual(registeredInput.translation?.estimated, true)
        for conflict in [["--local-reference", files[0].path], ["--speaker-context"], ["--speak"], ["--drafts"]] {
            XCTAssertThrowsError(try DuplexOptions(registered + conflict))
        }
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic", "--local-profile", "--json"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--local-profile", "--json"]))
        let context = try DuplexOptions(["--shared-file", files[2].path, "--speaker-context"] + options)
        XCTAssertEqual(context.references?.speakerContext, true)
        XCTAssertEqual(context.translation?.estimated, true)
        XCTAssertNil(context.translation?.replies)
        let brief = ["--unattributed-replies", "auto"]
        let paired = ["--engine", "speechcpp", "--local-language", "en",
                      "--local-model", "cohere-transcribe-2.0-nano", "--peer-model", "haas-ja-v1.5"]
        let auto = try DuplexOptions(["--shared-mic"] + options + paired + brief)
        XCTAssertEqual(auto.translation?.replies?.source, "auto")
        XCTAssertEqual(auto.translation?.replies?.speech?.model, .nano)
        let fixed = try DuplexOptions(["--shared-input", "mic", "--speaker-context"] + options + paired
                                      + ["--unattributed-replies", "ja"])
        XCTAssertEqual(fixed.translation?.replies?.speech?.model, .haas)
        XCTAssertEqual(fixed.translation?.replies?.source, "ja")
        XCTAssertNil(fixed.translation?.replies?.target)
        XCTAssertEqual(fixed.references?.resolveReplies, false)
        let review = ["--shared-mic", "--speaker-context", "--resolve-replies"] + options
        XCTAssertTrue(try XCTUnwrap(DuplexOptions(review + brief).references).resolveReplies)
        XCTAssertThrowsError(try DuplexOptions(review))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic", "--resolve-replies"] + options + brief))
        XCTAssertThrowsError(try DuplexOptions(review + brief + ["--resolve-replies"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--json"] + brief))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic", "--pcm"] + Array(options.dropLast()) + brief))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic"] + options + ["--unattributed-replies", "de"]))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic"] + options + brief + ["--speak"]))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic"] + options + brief + ["--drafts"]))
        XCTAssertThrowsError(try DuplexOptions(["--mic", "--system", "--speaker-context", "--json"]))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic", "--speaker-context", "--speaker-context"] + options))
        XCTAssertTrue(inputs.live)
        XCTAssertTrue(inputs.translation?.estimated == true)
        XCTAssertTrue(try XCTUnwrap(inputs.translation).captionSettings.joinForcedTranslations)
        XCTAssertFalse(try XCTUnwrap(inputs.translation).captionSettings.translateDrafts)
        XCTAssertFalse(try DuplexOptions(["--shared-file", files[2].path] + options).live)
        let alias = folder.appendingPathComponent("hardlink")
        try FileManager.default.linkItem(at: files[1], to: alias)
        for inputs in [
            ["--shared-mic", "--shared-input", "mic"], ["--shared-mic", "--mic"], ["--shared-mic", "--system"],
            ["--shared-mic", "--suppress-bleed"], ["--shared-mic", "--peer-input", "peer"],
            ["--shared-mic", "--speak", "--local-output", "a", "--peer-output", "b"],
            ["--shared-mic", "--voice-reference", "ref"], ["--shared-mic", "--drafts"],
            ["--shared-mic", "--turn-taking"],
            ["--shared-mic", "--speaker-context", "--turn-taking"],
            ["--shared-mic", "--speaker-context", "--speak", "--local-output", "a", "--peer-output", "b"],
            ["--shared-mic", "--local-gain-db", "2"], ["--shared-file", files[0].path],
            ["--shared-file", alias.path], ["--shared-file", files[2].path, "--shared-channel", "1"],
            ["--mic", "--system"]
        ] {
            XCTAssertThrowsError(try DuplexOptions(inputs + options), "\(inputs)")
        }
        XCTAssertThrowsError(try DuplexOptions(["--shared-input", "mic", "--pcm"]))
        XCTAssertThrowsError(try DuplexOptions(["--shared-mic", "--json", "--local-reference", files[0].path]))
    }

    private func record(_ values: [String: Any] = [:]) throws -> IsolationCursor.Message {
        var message: [String: Any] = ["type": "audio", "seq": 0, "start": 0, "count": 0,
                                      "pcm": "", "held": [], "checks": [], "windows": 0, "forced": 0]
        message.merge(values) { _, new in new }
        return try JSONDecoder().decode(IsolationCursor.Message.self, from: JSONSerialization.data(withJSONObject: message))
    }

    func testReplyLinksRequireNegotiationAndTwoBoundedNonoverlappingSpans() throws {
        let config: [String: Any] = ["adjustments": [], "threeWayOverlap": [], "residualReplies": []]
        var legacy = IsolationCursor(speakerContext: true, residualReplies: true)
        var cursor = IsolationCursor(speakerContext: true, residualReplies: true, resolveReplies: true)
        XCTAssertThrowsError(try cursor.accept(record(config), inputCount: 1, final: false))
        var row = config
        row["replyLinks"] = []
        XCTAssertThrowsError(try legacy.accept(record(row), inputCount: 1, final: false))
        for i in 0..<37 {
            row["seq"] = i
            row["start"] = cursor.received
            row["count"] = i == 12 ? 16_640 : 0
            row["windows"] = i == 12 ? 1 : 0
            row["pcm"] = Data(count: i == 12 ? 16_640 * 4 : 0).base64EncodedString()
            _ = try cursor.accept(record(row), inputCount: 1_280, final: false)
        }
        row["seq"] = 37
        row["count"] = 32_000
        row["windows"] = 1
        var pcm = Data(count: 32_000 * 4)
        for i in 0..<25_600 { pcm[4 * i] = 1 }
        row["pcm"] = pcm.base64EncodedString()
        let link: [String: Any] = ["start": 0, "end": 10_240, "side": "local",
                                    "anchorStart": 16_640, "anchorEnd": 42_240]
        for change: [String: Any] in [
            ["start": -1], ["end": 20_000], ["end": 10_560], ["end": 7_680],
            ["anchorStart": 16_320], ["anchorEnd": 40_640], ["anchorEnd": Int.max],
            ["side": "unknown"], ["side": "peer"]
        ] {
            row["replyLinks"] = [link.merging(change) { _, new in new }]
            XCTAssertThrowsError(try cursor.accept(record(row), inputCount: 1_280, final: false))
        }
        row["replyLinks"] = [link, link]
        XCTAssertThrowsError(try cursor.accept(record(row), inputCount: 1_280, final: false))
        row["replyLinks"] = [link]
        for change: [String: Any] in [
            ["forced": 1], ["windows": 0], ["threeWayOverlap": [["start": 16_640, "end": 20_000]]],
            ["residualReplies": [["start": 16_640, "end": 20_000]]]
        ] {
            let invalid = row.merging(change) { _, new in new }
            XCTAssertThrowsError(try cursor.accept(record(invalid), inputCount: 1_280, final: false))
        }
        XCTAssertNotNil(try cursor.accept(record(row), inputCount: 1_280, final: false))
    }

    func testPendingIntervalRequiresOneCompleteUnrecoveredReply() throws {
        var cursor = IsolationCursor(speakerContext: true, residualReplies: true, resolveReplies: true)
        let config: [String: Any] = ["adjustments": [], "threeWayOverlap": [], "residualReplies": [], "replyLinks": []]
        for i in 0..<11 {
            let empty = try record(config.merging(["seq": i]) { _, new in new })
            _ = try cursor.accept(empty, inputCount: 1_280, final: false)
        }
        var pcm = Data(count: 14_400 * 4)
        for i in 0..<8_000 { pcm[4 * i] = 64 }
        var row = config
        row["seq"] = 11
        row["windows"] = 1
        row["count"] = 14_400
        row["pcm"] = pcm.base64EncodedString()
        row["pendingReply"] = ["start": 0, "end": 8_000]
        for edit: [String: Any] in [
            ["pendingReply": ["start": 0, "end": 7_999]],
            ["pendingReply": ["start": 0, "end": 8_001]],
            ["pendingReply": ["start": -1, "end": 8_000]],
            ["forced": 1], ["windows": 0], ["pcm": Data(count: pcm.count).base64EncodedString()],
            ["threeWayOverlap": [["start": 0, "end": 3_200]]],
            ["adjustments": [["start": 0, "end": 14_400, "local": 8_000, "peer": 0, "localRecovered": true]]]
        ] {
            let bad = try record(row.merging(edit) { _, new in new })
            XCTAssertThrowsError(try cursor.accept(bad, inputCount: 320, final: false))
        }
        let message = try record(row)
        XCTAssertEqual(message.reviewableReply, IsolationSpan(start: 0, end: 8_000))
        XCTAssertNotNil(try cursor.accept(message, inputCount: 320, final: false))
    }

    func testPriorAnchorMustBeTheLastCompleteWindowOnTheSameChannel() throws {
        func packet(_ cursor: IsolationCursor, count: Int = 0, speech: Bool = false,
                    peer: Bool = false, extra: [String: Any] = [:]) throws -> IsolationCursor.Message {
            var pcm = Data(count: count * 4)
            if speech {
                for i in 0..<(count - 6_400) { pcm[4 * i + (peer ? 2 : 0)] = 64 }
            }
            var row: [String: Any] = ["seq": cursor.sequence, "start": cursor.received, "count": count,
                                      "windows": speech ? 1 : 0, "pcm": pcm.base64EncodedString(),
                                      "adjustments": [], "threeWayOverlap": [], "residualReplies": [], "replyLinks": []]
            row.merge(extra) { _, new in new }
            return try record(row)
        }
        var base = IsolationCursor(speakerContext: true, residualReplies: true, resolveReplies: true)
        for _ in 0..<24 { _ = try base.accept(packet(base), inputCount: 1_280, final: false) }
        for scenario in ["quiet", "intervening", "forced", "different", "unverified", "overlap"] {
            var cursor = base
            var info: [String: Any] = ["checks": [["start": 0, "end": 32_000, "local": 0, "peer": 0]]]
            if scenario == "unverified" { info["checks"] = [] }
            if scenario == "forced" { info["forced"] = 1 }
            if scenario == "overlap" { info["threeWayOverlap"] = [["start": 0, "end": 3_200]] }
            let first = try packet(cursor, count: 32_000, speech: true, peer: scenario == "different", extra: info)
            _ = try cursor.accept(first, inputCount: 1_280, final: false)
            for _ in 0..<5 { _ = try cursor.accept(packet(cursor), inputCount: 1_280, final: false) }
            let gap = try packet(cursor, count: 7_680, speech: scenario == "intervening")
            _ = try cursor.accept(gap, inputCount: 1_280, final: false)
            for _ in 0..<12 { _ = try cursor.accept(packet(cursor), inputCount: 1_280, final: false) }
            let link: [String: Any] = ["start": 39_680, "end": 49_920, "side": "local",
                                       "anchorStart": 0, "anchorEnd": 25_600]
            func reply(_ changes: [String: Any] = [:]) throws -> IsolationCursor.Message {
                let value = link.merging(changes) { _, new in new }
                return try packet(cursor, count: 16_640, speech: true, extra: ["replyLinks": [value]])
            }
            if scenario == "quiet" {
                for edits in [["anchorStart": 320], ["anchorEnd": 25_280], ["end": Int.max], ["start": 39_360]] {
                    XCTAssertThrowsError(try cursor.accept(reply(edits), inputCount: 1_280, final: false))
                }
                let message = try reply()
                XCTAssertEqual(message.reviewableReply, IsolationSpan(start: 39_680, end: 49_920))
                XCTAssertNotNil(try cursor.accept(message, inputCount: 1_280, final: false))
            } else {
                XCTAssertThrowsError(try cursor.accept(reply(), inputCount: 1_280, final: false), scenario)
            }
        }
    }

    func testFlushKeepsInterleavingAndHeldPositions() throws {
        var cursor = IsolationCursor()
        XCTAssertNil(try cursor.accept(record(), inputCount: 2, final: false))
        let bytes = Data([0, 64, 0, 128, 0, 0, 0, 0])
        let end = try record(["seq": 1, "type": "end", "pcm": bytes.base64EncodedString(),
                              "count": 2, "held": [[1, 2]], "windows": 1])
        let pair = try XCTUnwrap(cursor.accept(end, inputCount: 0, final: true))
        XCTAssertEqual(pair.start, 0)
        XCTAssertEqual(pair.local, [0.5, 0])
        XCTAssertEqual(pair.peer, [-1, 0])
        XCTAssertEqual(pair.pcm, bytes)
        let timing = try cursor.report(PairTiming(frames: 2))
        XCTAssertEqual(timing.isolation?.heldFrames, 1)
        XCTAssertEqual(timing.peer.peak, 1)
        XCTAssertThrowsError(try cursor.report(PairTiming(frames: 3)))
        XCTAssertThrowsError(try cursor.accept(end, inputCount: 0, final: true))
    }

    func testRejectsDriftSpuriousAudioAndInvalidHeldIntervals() throws {
        for args: [String: Any] in [
            ["seq": 1], ["start": 1], ["count": -1], ["count": 1], ["forced": 1], ["checks": NSNull()],
            ["count": 2, "pcm": Data(count: 8).base64EncodedString()],
            ["count": 1, "pcm": Data(count: 4).base64EncodedString(), "held": [[1, 2]]],
            ["count": 1, "pcm": Data([1, 0, 1, 0]).base64EncodedString(), "held": [[0, 1]]]
        ] {
            var cursor = IsolationCursor()
            XCTAssertThrowsError(try cursor.accept(record(args), inputCount: 1, final: false))
            XCTAssertEqual(cursor.sequence, 0)
        }
        var cursor = IsolationCursor()
        XCTAssertNil(try cursor.accept(record(), inputCount: 2, final: false))
        XCTAssertThrowsError(try cursor.accept(record(["type": "end", "seq": 1]), inputCount: 0, final: true))
    }

    func testRechecksCoverTheWholeWindowEvenIfACaptionEndsEarly() throws {
        var cursor = IsolationCursor()
        for i in 0..<25 {
            XCTAssertNil(try cursor.accept(record(["seq": i]), inputCount: 1_280, final: false))
        }
        let span = IsolationCheck(start: 0, end: 32_000, local: 16_000, peer: 0)
        func reply(_ checks: [IsolationCheck], windows: Int = 1) throws -> IsolationCursor.Message {
            let data = try JSONEncoder().encode(checks)
            return try record(["seq": 25, "type": "end", "count": 32_000, "windows": windows,
                               "pcm": Data(count: 128_000).base64EncodedString(),
                               "checks": JSONSerialization.jsonObject(with: data)])
        }
        for invalid in [
            IsolationCheck(start: -1, end: 32_000, local: 0, peer: 0),
            IsolationCheck(start: 0, end: 32_001, local: 0, peer: 0),
            IsolationCheck(start: 0, end: 31_999, local: 0, peer: 0),
            IsolationCheck(start: 0, end: 32_000, local: 32_001, peer: 0),
            IsolationCheck(start: 0, end: 32_000, local: 0, peer: -1)
        ] {
            XCTAssertThrowsError(try cursor.accept(reply([invalid]), inputCount: 0, final: true))
        }
        XCTAssertThrowsError(try cursor.accept(reply([span], windows: 0), inputCount: 0, final: true))
        XCTAssertThrowsError(try cursor.accept(reply([span, span], windows: 2), inputCount: 0, final: true))
        XCTAssertNil(cursor.checks(start: 1, end: 2))
        XCTAssertEqual(cursor.sequence, 25)
        XCTAssertNotNil(try cursor.accept(reply([span]), inputCount: 0, final: true))
        XCTAssertEqual(cursor.checks(start: 1.2, end: 1.8), [span])
        XCTAssertNil(cursor.checks(start: 2, end: 2.5))
        let timing = try XCTUnwrap(cursor.report(PairTiming(frames: 32_000)).isolation)
        XCTAssertEqual(timing.recheckedWindows, 1)
        XCTAssertEqual(timing.disputedLocalFrames, 16_000)
        XCTAssertEqual(timing.disputedPeerFrames, 0)
    }

    func testMonoInputGapsArePaddedOnlyOnce() throws {
        var input = try PairAligner(local: AudioPacket(samples: [1, 2], startSeconds: 1), peer: nil)
        XCTAssertEqual(input.next()?.local, [1, 2])
        try input.supplyLocal(AudioPacket(samples: [3], startSeconds: 1 + 5.0 / 16000))
        XCTAssertEqual(input.next()?.local, [0, 0, 0, 3])
        try input.supplyLocal(nil)
        XCTAssertTrue(input.ended)
        XCTAssertEqual(input.timing.local.gapFrames, 3)
        XCTAssertEqual(input.timing.frames, 6)
    }

    func testRecoveryLabelsAreSpecificToThePreviouslySilentSide() throws {
        var cursor = IsolationCursor(speakerContext: true)
        let pcm = Data([0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0])
        let change: [String: Any] = ["start": 0, "end": 3, "local": 0, "peer": 2, "peerRecovered": true]
        func changed(_ fields: [String: Any]) throws -> IsolationCursor.Message {
            try record(["count": 3, "windows": 1, "pcm": pcm.base64EncodedString(),
                        "adjustments": [change.merging(fields) { _, new in new }], "threeWayOverlap": []])
        }
        for bad: [String: Any] in [["localRecovered": true], ["peer": 1], ["local": 1, "localRecovered": true]] {
            XCTAssertThrowsError(try cursor.accept(changed(bad), inputCount: 3, final: false))
        }
        XCTAssertEqual(cursor.sequence, 0)
        XCTAssertNotNil(try cursor.accept(changed([:]), inputCount: 3, final: false))
        let spans = cursor.checks(start: 0, end: 1, changed: true)
        XCTAssertTrue(TranslationChannel.Side.peer.includesRecovery(spans))
        XCTAssertFalse(TranslationChannel.Side.local.includesRecovery(spans))
        XCTAssertFalse(TranslationChannel.Side.peer.includesRecovery(
            cursor.checks(start: 3.0 / 16_000, end: 1, changed: true)
        ))
    }

    func testSpeakerContextChangesAreBoundedAndDistinctFromLongRechecks() throws {
        var cursor = IsolationCursor(speakerContext: true)
        var legacy = IsolationCursor()
        let valid = ["start": 1, "end": 4, "local": 2, "peer": 0]
        func changed(_ rows: [[String: Int]]) throws -> IsolationCursor.Message {
            try record(["count": 4, "windows": 1, "pcm": Data(count: 16).base64EncodedString(),
                        "adjustments": rows, "threeWayOverlap": []])
        }
        XCTAssertThrowsError(try legacy.accept(changed([valid]), inputCount: 4, final: false))
        XCTAssertThrowsError(try cursor.accept(record(), inputCount: 4, final: false))
        for bad in [["start": -1], ["end": 5], ["peer": -1], ["local": 4], ["local": 0]] {
            let row = valid.merging(bad) { _, value in value }
            XCTAssertThrowsError(try cursor.accept(changed([row]), inputCount: 4, final: false))
        }
        XCTAssertThrowsError(try cursor.accept(changed([valid, valid]), inputCount: 4, final: false))
        XCTAssertEqual(cursor.sequence, 0)
        XCTAssertNotNil(try cursor.accept(changed([valid]), inputCount: 4, final: false))
        XCTAssertNil(cursor.checks(start: 0, end: 1))
        XCTAssertEqual(cursor.checks(start: 0, end: 1, changed: true),
                       [IsolationCheck(start: 1, end: 4, local: 2, peer: 0)])
        XCTAssertNil(cursor.checks(start: 4.0 / 16_000, end: 1, changed: true))
        let end = try record(["type": "end", "seq": 1, "start": 4, "adjustments": [], "threeWayOverlap": []])
        XCTAssertNil(try cursor.accept(end, inputCount: 0, final: true))
        let timing = try XCTUnwrap(cursor.report(PairTiming(frames: 4)).isolation)
        XCTAssertEqual(timing.recheckedWindows, 0)
        XCTAssertEqual(timing.speakerContext?.adjustedWindows, 1)
        XCTAssertEqual(timing.speakerContext?.changedLocalSamples, 2)
        XCTAssertEqual(timing.speakerContext?.changedPeerSamples, 0)
        XCTAssertEqual(timing.speakerContext?.threeWayOverlapSamples, 0)
    }

    func testResidualsAreNegotiatedBoundedAndCannotEscapeTheirWindow() throws {
        let empty: [String: Any] = ["adjustments": [], "threeWayOverlap": [], "residualReplies": []]
        var legacy = IsolationCursor(speakerContext: true)
        XCTAssertThrowsError(try legacy.accept(record(empty), inputCount: 1, final: false))
        var cursor = IsolationCursor(speakerContext: true, residualReplies: true)
        XCTAssertThrowsError(try cursor.accept(record(["adjustments": [], "threeWayOverlap": []]),
                                                     inputCount: 1, final: false))
        XCTAssertNil(try cursor.accept(record(empty), inputCount: 1_280, final: false))
        let span = ["start": 320, "end": 2_560]
        func message(_ rows: [[String: Int]]) throws -> IsolationCursor.Message {
            try record(["seq": 1, "windows": 1, "count": 2_560, "pcm": Data(count: 10_240).base64EncodedString(),
                        "adjustments": [], "threeWayOverlap": [], "residualReplies": rows])
        }
        for bad in [[span, span], [["start": -1, "end": 2_560]], [["start": 0, "end": 2_561]],
                    [["start": 10, "end": 20]]] {
            XCTAssertThrowsError(try cursor.accept(message(bad), inputCount: 1_280, final: false))
        }
        XCTAssertNotNil(try cursor.accept(message([span]), inputCount: 1_280, final: false))
    }

    func testThirdVoiceWarningSurvivesSilenceAndDoesNotExtendIntoAdjacentCaptions() throws {
        var cursor = IsolationCursor(speakerContext: true)
        for i in 0..<3 {
            let pending = try record(["seq": i, "adjustments": [], "threeWayOverlap": []])
            XCTAssertNil(try cursor.accept(pending, inputCount: 1_280, final: false))
        }
        let span = ["start": 320, "end": 2_880]
        func flush(_ rows: [[String: Int]]) throws -> IsolationCursor.Message {
            try record(["type": "end", "seq": 3, "count": 3_840, "windows": 1,
                        "pcm": Data(count: 3_840 * 4).base64EncodedString(),
                        "adjustments": [], "held": [[0, 3_840]], "threeWayOverlap": rows])
        }
        for bad in [["start": -1], ["end": 3_841], ["start": 1_200], ["end": 0]] {
            let entry = span.merging(bad) { _, value in value }
            XCTAssertThrowsError(try cursor.accept(flush([entry]), inputCount: 0, final: true))
        }
        XCTAssertThrowsError(try cursor.accept(flush([span, span]), inputCount: 0, final: true))
        XCTAssertEqual(cursor.sequence, 3)
        XCTAssertNotNil(try cursor.accept(flush([span]), inputCount: 0, final: true))
        XCTAssertNil(cursor.threeWayOverlap(start: 0, end: 0.02))
        XCTAssertEqual(cursor.threeWayOverlap(start: 0.02, end: 0.03), [IsolationSpan(start: 320, end: 2_880)])
        XCTAssertNil(cursor.threeWayOverlap(start: 0.18, end: 0.24))
        let timing = try XCTUnwrap(cursor.report(PairTiming(frames: 3_840)).isolation)
        XCTAssertEqual(timing.heldFrames, 3_840)
        XCTAssertEqual(timing.speakerContext?.threeWayOverlapSamples, 2_560)
        XCTAssertEqual(timing.speakerContext?.adjustedWindows, 0)
    }
}
