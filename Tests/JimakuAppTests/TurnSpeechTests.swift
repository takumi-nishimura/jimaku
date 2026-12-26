import JimakuCore
import XCTest
@testable import JimakuApp

@MainActor
final class TurnSpeechTests: XCTestCase {
    private final class Worker: SpeechProducing {
        let pid: pid_t = 0
        let rate = 24_000
        var requests: [Int] = []
        var cancellations = 0
        var chunk = Data([1, 2])
        var beforeAudio: (() throws -> Void)?
        var afterAudio: (() throws -> Void)?
        func ready() async throws {}
        func synthesize(_ request: SpeechRequest, receive: (Data) throws -> Void) async throws -> Bool {
            requests.append(request.block)
            let start = cancellations
            try beforeAudio?()
            try receive(chunk)
            try afterAudio?()
            // A real worker can have a chunk in flight when cancel reaches it.
            try receive(Data([3, 4]))
            return start == cancellations
        }
        func cancel() throws { cancellations += 1 }
        func stop() {}
    }

    private final class Events {
        var completed: [Int] = []
        var actions: [String] = []
        var cancelled: [Int] = []
    }

    private func queue(_ worker: Worker, _ events: Events, interrupt: Bool = false) -> SpeechQueue {
        SpeechQueue(interrupt: interrupt, workers: [.english: worker], turn: { block, action in
            events.actions.append("\(block) \(action.rawValue)")
        }, report: { events.completed.append($0.block) },
           cancelled: { events.cancelled.append($0) }, fail: { XCTFail("unexpected failure") })
    }

    private func say(_ n: Int, _ queue: SpeechQueue) throws {
        let line: [String: Any] = ["block": n, "revision": n, "stage": "final", "source": "はい",
                                   "start": 0, "end": 1, "translation": "Yes", "translationComplete": true]
        let caption = try JSONDecoder().decode(Caption.self, from: JSONSerialization.data(withJSONObject: line))
        try queue.receive(caption, target: .english)
    }

    func testNoPredictionsAndEndDuringHoldNeverForceSpeech() async throws {
        let worker = Worker(), events = Events()
        let q = queue(worker, events)
        try say(1, q)
        try q.waitForListener(false)
        try q.waitForListener(true)
        try say(2, q)
        await Task.yield()
        try await q.finish()
        try q.waitForListener(false)
        try await q.finish()
        XCTAssertEqual(worker.requests, [])
        XCTAssertEqual(events.actions, ["1 deferred", "2 deferred", "1 withheld", "2 withheld"])
    }

    func testQuietResumesInOrderAndDoesNotDuplicateFinalCaptions() async throws {
        let worker = Worker(), events = Events()
        let q = queue(worker, events)
        try say(1, q)
        try say(1, q)
        try say(2, q)
        try q.waitForListener(false)
        try q.waitForListener(false)
        try await q.finish()
        XCTAssertEqual(worker.requests, [1, 2])
        XCTAssertEqual(events.completed, [1, 2])
        XCTAssertEqual(events.actions, ["1 deferred", "2 deferred", "1 started", "2 started"])
    }

    func testOnlyUnheardAudioCanBeRetriedAfterListenerResumes() async throws {
        for begun in [false, true] {
            let worker = Worker(), events = Events()
            let q = queue(worker, events)
            let resume: () throws -> Void = { [weak worker, weak q] in
                guard worker?.requests.count == 1 else { return }
                try q?.waitForListener(true)
                try q?.waitForListener(true)
                try q?.waitForListener(false)
            }
            if begun { worker.afterAudio = resume } else { worker.beforeAudio = resume }
            try q.waitForListener(false)
            try say(1, q)
            try say(2, q)
            try await q.finish()
            XCTAssertEqual(worker.cancellations, 1)
            XCTAssertEqual(worker.requests, begun ? [1, 2] : [1, 1, 2])
            XCTAssertEqual(events.completed, begun ? [2] : [1, 2])
            XCTAssertEqual(events.cancelled, begun ? [1] : [])
            XCTAssertEqual(events.actions, begun ? ["1 started", "1 interrupted", "2 started"]
                                                 : ["1 deferred", "1 started", "2 started"])
        }
    }

    func testQueuedSpeechCanBeSupersededWithoutAffectingAnotherListener() async throws {
        let worker = Worker(), events = Events()
        let q = queue(worker, events, interrupt: true)
        let other = Worker(), otherEvents = Events()
        let second = queue(other, otherEvents)
        try say(1, q)
        try say(1, second)
        try second.waitForListener(false)
        try say(2, q)
        try await second.finish()
        XCTAssertEqual(worker.requests, [])
        XCTAssertEqual(otherEvents.completed, [1])
        try q.waitForListener(false)
        try await q.finish()
        XCTAssertEqual(events.completed, [2])
        XCTAssertEqual(events.actions, ["1 deferred", "1 superseded", "2 deferred", "2 started"])
    }

    func testBoundedQueueReportsOldestDiscardDuringLongHold() async throws {
        let worker = Worker(), events = Events()
        let q = queue(worker, events)
        for n in 1...9 { try say(n, q) }
        try q.waitForListener(false)
        try await q.finish()
        XCTAssertTrue(events.actions.contains("1 superseded"))
        XCTAssertEqual(worker.requests, Array(2...9))
    }

    func testFileRehearsalCanBeInterruptedAfterSynthesisEnds() async throws {
        let worker = Worker(), events = Events()
        worker.chunk = Data(repeating: 1, count: worker.rate * 2)
        let q = queue(worker, events)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try await q.prepare(state: folder, languages: [.english], device: nil, wav: folder,
                            benchmark: false, reference: nil, errorOutput: .nullDevice)
        defer { try? FileManager.default.removeItem(at: folder) }
        worker.afterAudio = { [weak q] in
            Task { @MainActor in try q?.waitForListener(true) }
        }
        try q.waitForListener(false)
        try say(1, q)
        try await q.finish()
        XCTAssertEqual(events.actions, ["1 started", "1 interrupted"])
        XCTAssertEqual(events.completed, [])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
