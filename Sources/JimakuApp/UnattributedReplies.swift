import Foundation
import JimakuCore

/// This path has no translator, listener, reference voice or speech queue.
@MainActor
final class UnattributedReplies {
    struct Update: Encodable {
        let side = "unknown"
        let sourceOnly = true
        let replyAudio: ReplyAudio.Origin
        let speakerUpdatePossible: Bool?
        let threeWayOverlap: [IsolationSpan]?
        let from: CaptionLanguage?
        let caption: Caption
    }

    struct CaptionKey: Encodable {
        let side = "unknown"
        let block: Int
        let revision: Int
    }

    /// A label for an existing source caption. It cannot be played or translated.
    struct SpeakerUpdate: Encodable {
        let speakerUpdate: CaptionKey
        let estimatedSide: TranslationChannel.Side
        let estimated = true
        let sourceOnly = true
        let anchor: IsolationSpan
    }

    struct Statistics: Encodable {
        var attempted = 0
        var emitted = 0
        var rejectedTones = 0
        var resolved: Int?
    }

    private struct Pending {
        let key: CaptionKey
        let span: Range<Int>
        let side: TranslationChannel.Side
    }

    private let recognizer: any LanguageDetectingSpeechRecognizer & LanguageDetectionResetting
    private let fixed: CaptionLanguage?
    private let resolveReplies: Bool
    private var pending: Pending?
    private(set) var statistics = Statistics()

    init(recognizer: any LanguageDetectingSpeechRecognizer & LanguageDetectionResetting, language: String,
         resolveReplies: Bool = false) {
        self.recognizer = recognizer
        fixed = CaptionLanguage(rawValue: language)
        self.resolveReplies = resolveReplies
        if resolveReplies { statistics.resolved = 0 }
    }

    /// Consume the opportunity on the next speech window, even on abstention.
    /// During quiet, expire it on the committed sample clock, never wall time.
    func advance(through end: Int, speech: Bool, link: ReplyLink?) -> SpeakerUpdate? {
        guard speech else {
            if let pending, end - pending.span.upperBound > 2 * AudioPair.rate { self.pending = nil }
            return nil
        }
        guard let link, !link.usesPreviousTurn else {
            pending = nil
            return nil
        }
        return resolve(link)
    }

    /// For preceding evidence, call this only after writing the source caption.
    func resolve(_ link: ReplyLink) -> SpeakerUpdate? {
        guard let previous = pending else { return nil }
        pending = nil
        guard previous.span.lowerBound == link.start, previous.span.upperBound == link.end,
              previous.side == link.side else { return nil }
        statistics.resolved? += 1
        return SpeakerUpdate(speakerUpdate: previous.key, estimatedSide: link.side,
                             anchor: IsolationSpan(start: link.anchorStart, end: link.anchorEnd))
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

    func transcribe(_ audio: ReplyAudio, overlaps: [IsolationSpan]? = nil, projection: AudioPair? = nil) async throws -> Update? {
        if Self.singleTone(audio.samples) {
            statistics.rejectedTones += 1
            return nil
        }
        statistics.attempted += 1
        let block = statistics.attempted
        // Padding affects only decoding, never the public sample clock.
        let samples = audio.decodingSamples
        let window = AudioWindow.recording(block: block, samples: samples, start: 0, owned: 0..<samples.count)
        if fixed == nil { await recognizer.resetLanguageDetection() }
        let result = try await recognizer.recognizeWithLanguage(window)
        let text = CaptionTextFilter.clean(result.text)
        guard !text.isEmpty else { return nil }
        let language = fixed ?? result.language
        let caption = Caption.recording(block: block, span: audio.span, source: text, language: language)
        statistics.emitted += 1
        if resolveReplies, audio.origin == .mixture, overlaps == nil, let projection,
           projection.start == audio.start, (8_000...24_000).contains(audio.samples.count),
           projection.local.count >= audio.samples.count + 6_400, let side = projection.soleProjection {
            pending = Pending(key: CaptionKey(block: caption.block, revision: caption.revision), span: audio.span, side: side)
        }
        return Update(replyAudio: audio.origin,
                      speakerUpdatePossible: resolveReplies ? pending?.key.block == block : nil,
                      threeWayOverlap: overlaps, from: language, caption: caption)
    }
}
