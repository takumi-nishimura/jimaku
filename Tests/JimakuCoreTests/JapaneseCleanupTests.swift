import Foundation
import XCTest
@testable import JimakuCore

final class JapaneseCleanupTests: XCTestCase {
    let processor = JapaneseCleanup()

    func testFillersAndPunctuation() {
        for (input, expected) in [
            ("えっと、確認します。", "確認します．"),
            ("えーっと…", ""), ("うんと。", ""), ("えっと。はい。", "はい．"),
            ("で、あの、次です。", "で，次です．"),
            ("次は… えっと…", "次は…"),
            ("ええと、えっと、1.5です。", "1.5です．"),
            ("まず、えっと。", "まず．"),
            ("ただテクニカルに、テクニカルに、確認する", "ただテクニカルに，確認する"),
            ("つかむ入力をしたら、つかむ入力をしたら、次へ", "つかむ入力をしたら，次へ"),
        ] {
            XCTAssertEqual(processor.apply(input)?.text, expected, input)
            XCTAssertNil(processor.apply(expected), expected)
        }
    }

    func testPreservesMeaningAndEmphasis() {
        for phrase in [
            "あの内容そのもの", "いや，違う", "うんと大きい", "まあまあ", "えと", "ええところ",
            "「えっと」と言った", "『あの，えっと』", "えっと言う", "付け足して，付け足して，付け足してって",
            "付け足して，付け足して，付け足して，付け足して，続ける", "そのあの",
        ] {
            XCTAssertNil(processor.apply(phrase), phrase)
        }
    }

    func testLiteralDictionaryUsesLongestMatchOnce() throws {
        let dictionary = Data(#"{"共有":"別","共有捜査":"共有操作","共有操作":"次","a.b":"$1"}"#.utf8)
        let cleaner = try JapaneseCleanup(dictionary: dictionary)
        let result = try XCTUnwrap(cleaner.apply("共有捜査，a.b，axb，「共有」"))
        XCTAssertEqual(result.text, "共有操作，$1，axb，「共有」")
        XCTAssertEqual(result.rules, ["dictionary"])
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
