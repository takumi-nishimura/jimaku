import Foundation
import JimakuCore

/// This path has no translator, listener, reference voice or speech queue.
@MainActor
final class UnattributedReplies {
    struct Update: Encodable {
        let side = "unknown"
        let sourceOnly = true
        let replyAudio: ReplyAudio.Origin
        let threeWayOverlap: [IsolationSpan]?
        let from: CaptionLanguage?
        let caption: Caption
    }

    struct Statistics: Encodable {
        var attempted = 0
        var emitted = 0
        var rejectedTones = 0
    }

    private let recognizer: any LanguageDetectingSpeechRecognizer & LanguageDetectionResetting
    private let fixed: CaptionLanguage?
    private(set) var statistics = Statistics()

    init(recognizer: any LanguageDetectingSpeechRecognizer & LanguageDetectionResetting, language: String) {
        self.recognizer = recognizer
        fixed = CaptionLanguage(rawValue: language)
    }

    /// A single stable sinusoid obeys x[n-k] + x[n+k] = c * x[n].
    /// Ignore the two partial edge frames and reject only a very close fit
    /// (residual power below -40 dB). A vowel normally includes harmonics.
    private static func singleTone(_ samples: [Float]) -> Bool {
        let edge = AudioPair.rate / 50
        let lag = 8
        guard samples.count > 2 * edge else { return false }
        var power = 0.0, product = 0.0, neighbors = 0.0
        for i in edge..<(samples.count - edge) {
            let current = Double(samples[i])
            let sum = Double(samples[i - lag]) + Double(samples[i + lag])
            power += current * current
            product += current * sum
            neighbors += sum * sum
        }
        return power > 0 && neighbors - product * product / power < 0.0001 * power
    }

    func transcribe(_ audio: ReplyAudio, overlaps: [IsolationSpan]? = nil) async throws -> Update? {
        if Self.singleTone(audio.samples) {
            statistics.rejectedTones += 1
            return nil
        }
        statistics.attempted += 1
        let block = statistics.attempted
        // Give the decoder quiet boundaries, never preceding or following voices.
        // The public caption uses the unpadded range on the original clock.
        let samples = [Float](repeating: 0, count: AudioPair.rate / 5) + audio.samples
            + [Float](repeating: 0, count: AudioPair.rate * 35 / 100)
        let window = AudioWindow.recording(block: block, samples: samples, start: 0, owned: 0..<samples.count)
        if fixed == nil { await recognizer.resetLanguageDetection() }
        let result = try await recognizer.recognizeWithLanguage(window)
        let text = CaptionTextFilter.clean(result.text)
        guard !text.isEmpty else { return nil }
        let language = fixed ?? result.language
        let caption = Caption.recording(block: block, span: audio.span, source: text, language: language)
        statistics.emitted += 1
        return Update(replyAudio: audio.origin, threeWayOverlap: overlaps, from: language, caption: caption)
    }
}
