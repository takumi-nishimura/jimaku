import Foundation
import JimakuCore

@MainActor
final class WholeFileAudio {
    private let directory: URL
    private let pcm: FileHandle
    private let segmenter: Process?
    private var sampleCount = 0
    private let errorOutput: FileHandle
    var totalSamples: Int { sampleCount }

    init(state: URL, models: URL, useSilero: Bool = true, errorOutput: FileHandle = .standardError) throws {
        self.errorOutput = errorOutput
        if useSilero {
            guard let worker = ASRWorkerRecognizer.resolveExecutable(state: state),
                  let vad = ASRWorkerRecognizer.defaultVadModelURL(in: models),
                  FileManager.default.isReadableFile(atPath: vad.path) else {
                throw JimakuError("--whole-file に必要な Silero VAD またはワーカーが見つからない．./jimaku setup を実行する．")
            }
            segmenter = Process()
            segmenter?.executableURL = worker
            segmenter?.arguments = ["--segment-file", vad.path]
        } else {
            segmenter = nil
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jimaku-whole-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let pcmPath = directory.appendingPathComponent("audio.f32")
        do {
            try Data().write(to: pcmPath)
            pcm = try FileHandle(forUpdating: pcmPath)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.directory = directory
        segmenter?.arguments?.append(pcmPath.path)
    }

    func append(_ samples: [Float]) throws {
        try samples.withUnsafeBytes { try pcm.write(contentsOf: Data($0)) }
        sampleCount += samples.count
    }

    func utterances() async throws -> [Range<Int>] {
        guard let segmenter else { throw JimakuError("Silero VAD を準備していない．") }
        guard sampleCount > 0 else { return [] }
        let output = Pipe()
        segmenter.standardInput = FileHandle.nullDevice
        segmenter.standardOutput = output
        segmenter.standardError = errorOutput
        try segmenter.run()
        defer { stopSegmentation() }
        var speech: [Range<Int>] = []
        for try await line in output.fileHandleForReading.bytes.lines {
            let values = line.split(separator: ",", omittingEmptySubsequences: false)
            guard values.count == 2, let start = Int(values[0]), let end = Int(values[1]),
                  start >= (speech.last?.upperBound ?? 0), start < end, end <= sampleCount else {
                throw JimakuError("Silero VAD ワーカーの発話区間が不正だった．")
            }
            speech.append(start..<end)
        }
        segmenter.waitUntilExit()
        guard segmenter.terminationStatus == 0 else {
            throw JimakuError("Silero VAD による録音全体の音声区間検出に失敗した．")
        }
        return OfflineUtterances.paddedRanges(speech: speech, sampleCount: sampleCount)
    }

    func samples(in span: Range<Int>) throws -> [Float] {
        let stride = MemoryLayout<Float>.stride
        let byteCount = span.count * stride
        try pcm.seek(toOffset: UInt64(span.lowerBound * stride))
        guard let bytes = try pcm.read(upToCount: byteCount), bytes.count == byteCount else {
            throw JimakuError("録音の発話区間を最後まで読み取れなかった．")
        }
        return Array(unsafeUninitializedCapacity: span.count) { buffer, count in
            bytes.copyBytes(to: UnsafeMutableRawBufferPointer(buffer))
            count = span.count
        }
    }

    func stopSegmentation() {
        if let segmenter, segmenter.isRunning { segmenter.terminate() }
    }

    func close() {
        try? pcm.close()
        try? FileManager.default.removeItem(at: directory)
    }
}
