import Foundation
import JimakuCore

extension JapaneseCleanup {
    static func loadDictionary(_ path: String) throws -> JapaneseCleanup {
        do {
            return try JapaneseCleanup(dictionary: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            throw JimakuError("個人辞書を読み込めません．空でない文字列同士を対応付けたJSONを指定してください．")
        }
    }
}

/// Accept only the transcript stream supplied by the ordinary session reader.
enum CleanupReview {
    private struct Input: Decodable {
        let source: String
        let utterance: Int
        let start: Double
        let end: Double
        let cleanup: CaptionCleanup?
    }

    private struct Output: Encodable {
        let utterance: Int
        let start: Double
        let end: Double
        let source: String
        let previous: String
        let text: String
        let rules: [String]
        let version: Int
    }

    static func run(_ arguments: [String]) throws {
        var args = arguments
        let changesOnly = args.last == "--changes-only"
        if changesOnly { args.removeLast() }
        let processor: JapaneseCleanup
        if args.isEmpty {
            processor = JapaneseCleanup()
        } else if args.count == 2, args[0] == "--dictionary" {
            processor = try JapaneseCleanup.loadDictionary(args[1])
        } else {
            throw JimakuError("Expected review-cleanup [--dictionary FILE] [--changes-only].")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let decoder = JSONDecoder()
        while let line = readLine() {
            let row = try decoder.decode(Input.self, from: Data(line.utf8))
            let result = processor.apply(row.source)
            let output = Output(
                utterance: row.utterance, start: row.start, end: row.end, source: row.source,
                previous: row.cleanup?.text ?? row.source, text: result?.text ?? row.source,
                rules: result?.rules ?? [], version: JapaneseCleanup.version
            )
            if changesOnly && output.previous == output.text { continue }
            var data = try encoder.encode(output)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}
