import Foundation
import XCTest
@testable import JimakuCore

final class JapaneseCleanupTests: XCTestCase {
    let processor = JapaneseCleanup()

    func testSharedJapaneseFixtures() throws {
        struct Example: Decodable {
            let source: String
            let text: String
            let rules: [String]
            let dictionary: [String: String]?
        }
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/ja-cleanup.json")
        let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: fixtures))
        XCTAssertFalse(examples.isEmpty)
        for example in examples {
            let cleaner = try example.dictionary.map {
                try JapaneseCleanup(dictionary: JSONEncoder().encode($0))
            } ?? processor
            let result = cleaner.apply(example.source)
            XCTAssertEqual(result?.text ?? example.source, example.text, example.source)
            XCTAssertEqual(result?.rules ?? [], example.rules, example.source)
            if example.dictionary == nil {
                XCTAssertNil(cleaner.apply(example.text), example.source)
            }
        }
    }

    func testInvalidDictionary() {
        XCTAssertThrowsError(try JapaneseCleanup(dictionary: Data(#"{"":"a"}"#.utf8)))
    }

    func testOnlyFinalJapaneseAndPreserveRawJSON() throws {
        let raw = #"{"block":1,"revision":2,"stage":"final","start":0,"end":1,"source":"えっと、確認","committedSource":"えっと","translation":"Check"}"#
        func decode(_ json: String) throws -> Caption {
            try JSONDecoder().decode(Caption.self, from: Data(json.utf8))
        }
        let caption = try decode(raw)
        XCTAssertEqual(caption.cleaned(using: processor, language: .english), caption)
        XCTAssertEqual(caption.cleaned(using: processor, language: nil), caption)
        XCTAssertEqual(caption.cleaned(using: nil, language: .japanese), caption)
        let draft = try decode(raw.replacingOccurrences(of: "final", with: "draft"))
        XCTAssertEqual(draft.cleaned(using: processor, language: .japanese), draft)
        let result = caption.cleaned(using: processor, language: .japanese)
        XCTAssertEqual(result.source, caption.source)
        XCTAssertEqual(result.translation, caption.translation)
        XCTAssertEqual(result.committedSource, caption.committedSource)
        XCTAssertEqual(result.displaySource, "確認")
        XCTAssertEqual(try JSONDecoder().decode(Caption.self, from: JSONEncoder().encode(result)), result)
    }
}
