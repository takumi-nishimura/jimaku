import Foundation

/// Return only words owned by window.span. Extra samples provide decoding
/// context. Consecutive windows may contain genuinely repeated words.
public protocol SpeechRecognizer: Sendable {
    func recognize(_ window: AudioWindow) async throws -> String
}

/// Marks recognizers whose draft and final decode paths are equivalent for an identical window.
public protocol DraftRecognitionReusable: SpeechRecognizer {}

public enum CaptionLanguage: String, Codable, Sendable {
    case english = "en"
    case japanese = "ja"
}

public struct DetectedSpeech: Sendable {
    public struct Continuation: Sendable {
        public let text: String
        public let endSample: Int

        public init(text: String, endSample: Int) {
            self.text = text
            self.endSample = endSample
        }
    }

    public let text: String
    public let language: CaptionLanguage?
    public let continuation: Continuation?

    public init(text: String, language: CaptionLanguage?, continuation: Continuation? = nil) {
        self.text = text
        self.language = language
        self.continuation = continuation
    }
}

public protocol LanguageDetectingSpeechRecognizer: SpeechRecognizer {
    func recognizeWithLanguage(_ window: AudioWindow) async throws -> DetectedSpeech
}

public protocol ForcedBoundarySpeechRecognizer: LanguageDetectingSpeechRecognizer {
    func recognizeCompletingForcedBoundary(_ window: AudioWindow) async throws -> DetectedSpeech
}

public protocol LanguageDetectionResetting: Sendable {
    func resetLanguageDetection() async
}

public protocol ContextualSpeechRecognizer: SpeechRecognizer {
    func recognize(_ window: AudioWindow, prompt: String) async throws -> String
}

public protocol StreamingSpeechRecognizer: SpeechRecognizer {
    func recognizeStreaming(
        _ window: AudioWindow,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String
}

public protocol StreamingContextualSpeechRecognizer: ContextualSpeechRecognizer, StreamingSpeechRecognizer {
    func recognizeStreaming(
        _ window: AudioWindow,
        prompt: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String
}

public enum CaptionTextFilter {
    private static let markerPattern = try? NSRegularExpression(
        pattern: #"(?:\[[^\]]*(?:music|applause|laughter|silence|blank_audio|inaudible|音楽|拍手|笑|無音)[^\]]*\]|\([^)]*(?:music|applause|laughter|silence|音楽|拍手|笑|無音)[^)]*\)|（[^）]*(?:音楽|拍手|笑|無音)[^）]*）|[♪♫♬]+)"#,
        options: [.caseInsensitive]
    )

    public static func clean(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = markerPattern, !text.isEmpty {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
        }
        let collapsed = collapseRepetitionLoops(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        guard collapsed.contains(where: { $0.isLetter || $0.isNumber }) else {
            return ""
        }
        return collapsed
    }

    /// Collapses pathological Whisper repetition loops (e.g. "the United States, " x 10 or CJK phrase repeats)
    /// when a phrase/word sequence repeats 3 or more consecutive times.
    public static func collapseRepetitionLoops(_ text: String) -> String {
        var result = collapseWordLoops(text)
        result = collapseCharacterLoops(result)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapseWordLoops(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        guard words.count >= 6 else { return text }
        var out: [String] = []
        var i = 0
        while i < words.count {
            var matched = false
            let maxUnit = min(12, (words.count - i) / 3)
            if maxUnit >= 1 {
                for unit in 1...maxUnit {
                    var repeats = 1
                    while i + (repeats + 1) * unit <= words.count {
                        var equal = true
                        for k in 0..<unit {
                            if normalizeLoopWord(words[i + k]) != normalizeLoopWord(words[i + repeats * unit + k]) {
                                equal = false
                                break
                            }
                        }
                        if !equal { break }
                        repeats += 1
                    }
                    if repeats >= 3 {
                        out.append(contentsOf: words[i..<(i + unit)])
                        i += repeats * unit
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                out.append(words[i])
                i += 1
            }
        }
        return out.joined(separator: " ")
    }

    private static func normalizeLoopWord(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)
    }

    private static func collapseCharacterLoops(_ text: String) -> String {
        let chars = Array(text)
        guard chars.count >= 12 else { return text }
        var out: [Character] = []
        var i = 0
        while i < chars.count {
            var matched = false
            let maxUnit = min(24, (chars.count - i) / 3)
            if maxUnit >= 3 {
                for unit in 3...maxUnit {
                    var repeats = 1
                    while i + (repeats + 1) * unit <= chars.count {
                        var equal = true
                        for k in 0..<unit {
                            if chars[i + k] != chars[i + repeats * unit + k] {
                                equal = false
                                break
                            }
                        }
                        if !equal { break }
                        repeats += 1
                    }
                    if repeats >= 3 {
                        out.append(contentsOf: chars[i..<(i + unit)])
                        i += repeats * unit
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                out.append(chars[i])
                i += 1
            }
        }
        return String(out)
    }
}

public protocol CaptionTranslator: Sendable {
    func translate(_ text: String, context: String) async throws -> String
}

public protocol StreamingCaptionTranslator: CaptionTranslator {
    func translateStreaming(
        _ text: String,
        context: String,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String
}

public protocol CooperativelyCancellableCaptionTranslator: CaptionTranslator {}

public struct CaptionTranslationSettings: Sendable {
    public var translateDrafts: Bool
    public var joinForcedTranslations: Bool
    public var draftThrottleInterval: TimeInterval
    public var draftMinimumCharacterDelta: Int
    public var partialPublishInterval: TimeInterval

    public init(
        translateDrafts: Bool = true,
        joinForcedTranslations: Bool = false,
        draftThrottleInterval: TimeInterval = 0.8,
        draftMinimumCharacterDelta: Int = 12,
        partialPublishInterval: TimeInterval = 0.12
    ) {
        self.translateDrafts = translateDrafts && !joinForcedTranslations
        self.joinForcedTranslations = joinForcedTranslations
        self.draftThrottleInterval = draftThrottleInterval
        self.draftMinimumCharacterDelta = draftMinimumCharacterDelta
        self.partialPublishInterval = partialPublishInterval
    }
}

public struct CaptionTiming: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case recognition
        case translation
    }

    public let stage: CaptionStage
    public let block: Int
    public let kind: Kind
    public let audioSeconds: Double
    public let elapsedSeconds: Double

    public init(
        stage: CaptionStage,
        block: Int,
        kind: Kind,
        audioSeconds: Double,
        elapsedSeconds: Double
    ) {
        self.stage = stage
        self.block = block
        self.kind = kind
        self.audioSeconds = audioSeconds
        self.elapsedSeconds = elapsedSeconds
    }
}

public struct Caption: Codable, Sendable, Equatable {
    public let block: Int
    public let revision: Int
    public let stage: CaptionStage
    public let start: Double
    public let end: Double
    public let source: String
    public private(set) var cleanup: CaptionCleanup?
    public var displaySource: String { cleanup?.text ?? source }

    public func cleaned(using processor: JapaneseCleanup?, language: CaptionLanguage?) -> Caption {
        var result = self
        result.cleanup = stage == .final && (language ?? sourceLanguage) == .japanese
            ? processor?.apply(source) : nil
        return result
    }

    public let sourceLanguage: CaptionLanguage?
    public var translation: String?
    /// Stable draft prefix committed by exact LocalAgreement. Once committed,
    /// emitted source text preserves this prefix even in the final caption.
    public let committedSource: String?
    /// Stable draft translation prefix committed by exact LocalAgreement. Once
    /// committed, emitted translation text preserves this prefix even in the final caption.
    public let committedTranslation: String?
    public private(set) var translationComplete = false
    /// First ASR block covered by a translation spanning several consecutive blocks.
    public fileprivate(set) var translationStartBlock: Int?

    private enum CodingKeys: String, CodingKey {
        case block, revision, stage, start, end, source, sourceLanguage, translation
        case committedSource, committedTranslation, translationComplete, translationStartBlock, cleanup
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            block: try fields.decode(Int.self, forKey: .block),
            revision: try fields.decode(Int.self, forKey: .revision),
            stage: try fields.decode(CaptionStage.self, forKey: .stage),
            start: try fields.decode(Double.self, forKey: .start),
            end: try fields.decode(Double.self, forKey: .end),
            source: try fields.decode(String.self, forKey: .source),
            sourceLanguage: try fields.decodeIfPresent(CaptionLanguage.self, forKey: .sourceLanguage),
            translation: try fields.decodeIfPresent(String.self, forKey: .translation),
            committedSource: try fields.decodeIfPresent(String.self, forKey: .committedSource),
            committedTranslation: try fields.decodeIfPresent(String.self, forKey: .committedTranslation),
            // Older streams cannot distinguish a partial translation of final ASR.
            translationComplete: try fields.decodeIfPresent(Bool.self, forKey: .translationComplete) ?? false
        )
        cleanup = try fields.decodeIfPresent(CaptionCleanup.self, forKey: .cleanup)
        translationStartBlock = try fields.decodeIfPresent(Int.self, forKey: .translationStartBlock)
    }

    package static func recording(block: Int, span: Range<Int>, source: String, language: CaptionLanguage?) -> Caption {
        let rate = Double(AudioWindows.sampleRate)
        return Caption(
            block: block, revision: block, stage: .final,
            start: Double(span.lowerBound) / rate, end: Double(span.upperBound) / rate,
            source: source, sourceLanguage: language, translation: nil,
            committedSource: nil, committedTranslation: nil, translationComplete: false
        )
    }

    fileprivate init(
        window: AudioWindow, revision: Int, source: String,
        sourceLanguage: CaptionLanguage? = nil, endSample: Int? = nil,
        committedSource: String? = nil, committedTranslation: String? = nil
    ) {
        let rate = Double(AudioWindows.sampleRate)
        self.block = window.block
        self.revision = revision
        self.stage = window.stage
        self.start = Double(window.span.lowerBound) / rate
        self.end = Double(endSample ?? window.span.upperBound) / rate
        self.source = source
        self.sourceLanguage = sourceLanguage
        self.committedSource = committedSource
        self.committedTranslation = committedTranslation
    }

    fileprivate init(
        block: Int,
        revision: Int,
        stage: CaptionStage,
        start: Double,
        end: Double,
        source: String,
        sourceLanguage: CaptionLanguage?,
        translation: String?,
        committedSource: String?,
        committedTranslation: String?,
        translationComplete: Bool
    ) {
        self.block = block
        self.revision = revision
        self.stage = stage
        self.start = start
        self.end = end
        self.source = source
        self.sourceLanguage = sourceLanguage
        self.translation = translation
        self.committedSource = committedSource
        self.committedTranslation = committedTranslation
        self.translationComplete = translationComplete
    }

    fileprivate func updating(
        revision: Int? = nil,
        source: String? = nil,
        translation: String?,
        complete: Bool = false,
        committedSource: String?,
        committedTranslation: String?
    ) -> Caption {
        var result = Caption(
            block: block,
            revision: revision ?? self.revision,
            stage: stage,
            start: start,
            end: end,
            source: source ?? self.source,
            sourceLanguage: sourceLanguage,
            translation: translation,
            committedSource: committedSource,
            committedTranslation: committedTranslation,
            translationComplete: complete
        )
        result.translationStartBlock = translationStartBlock
        return result
    }
}

public struct ASRCoverage: Sendable, Equatable {
    public let startSample: Int
    public let endSample: Int

    public init(startSample: Int, endSample: Int) {
        self.startSample = startSample
        self.endSample = endSample
    }
}

public enum InputUnprocessedReason: String, Sendable, Equatable {
    case shortSegmentFiltered = "short_segment_filtered"
}

public struct InputUnprocessed: Sendable, Equatable {
    public let startSample: Int
    public let endSample: Int
    public let reason: InputUnprocessedReason

    public init(startSample: Int, endSample: Int, reason: InputUnprocessedReason) {
        self.startSample = startSample
        self.endSample = endSample
        self.reason = reason
    }

    public var range: Range<Int> { startSample..<endSample }
}

public enum CaptionFailureReason: String, Sendable, Equatable {
    case recognitionBacklog = "recognition_backlog"
    case asrWorkerFailure = "asr_worker_failure"
    case translationBacklog = "translation_backlog"
    case translatorFailure = "translator_failure"
}

public struct CaptionFailure: Sendable, Equatable {
    public let reason: CaptionFailureReason
    public let message: String

    public init(reason: CaptionFailureReason, message: String) {
        self.reason = reason
        self.message = message
    }
}

public enum CaptionEvent: Sendable {
    case caption(Caption)
    case asrCoverage(ASRCoverage)
    case inputUnprocessed(InputUnprocessed)
    case failure(CaptionFailure)
}

public actor CaptionSession {
    public nonisolated let events: AsyncStream<CaptionEvent>

    private static let maximumPendingFinals = 6
    private static let languageRedetectionGap: Double = 12
    private static let coverageEmissionQuantum = AudioWindows.sampleRate

    private struct Translation: Sendable {
        var caption: Caption
        let context: String
        let translator: any CaptionTranslator
        let canCommitDraft: Bool
        var joinedSource: String?
        var source: String { joinedSource ?? caption.source }
        var rawTranslation: String?
    }

    private struct TranslationContext {
        private static let maximumBlocks = 3
        private static let maximumCharacters = 420
        private static let resetGap: Double = 12

        private var sources: [String] = []
        private var lastEnd: Double?

        mutating func reference(startingAt start: Double) -> String {
            if let lastEnd, start - lastEnd >= Self.resetGap {
                sources.removeAll(keepingCapacity: true)
                self.lastEnd = nil
            }
            return sources.joined(separator: "\n")
        }

        mutating func remember(_ request: Translation) {
            sources.append(String(request.source.suffix(Self.maximumCharacters)))
            while sources.count > Self.maximumBlocks ||
                sources.joined(separator: "\n").count > Self.maximumCharacters {
                sources.removeFirst()
            }
            lastEnd = request.caption.end
        }
    }

    private struct RecognitionCache {
        let window: AudioWindow
        let text: String
        let language: CaptionLanguage?
    }

    private let eventSink: AsyncStream<CaptionEvent>.Continuation
    private let recognizer: any SpeechRecognizer
    private let translator: (any CaptionTranslator)?
    private let languageRecognizer: (any LanguageDetectingSpeechRecognizer)?
    private let detectEachUtterance: Bool
    private let boundaryRecognizer: (any ForcedBoundarySpeechRecognizer)?
    private let translators: [CaptionLanguage: any CaptionTranslator]
    private let emitTranslationPartials: Bool
    private let translationSettings: CaptionTranslationSettings
    private let onTiming: (@Sendable (CaptionTiming) -> Void)?
    private let onFinalWindow: (@Sendable (AudioWindow) -> Void)?
    private var windows: AudioWindows
    private var draft: AudioWindow?
    private var finals: [AudioWindow] = []
    private var translationDraft: Translation?
    private var translationDraftReadyAt: ContinuousClock.Instant?
    private var translationFinals: [Translation] = []
    private var deferredTranslation: Translation?
    private var recognizing = false
    private var translating = false
    private var offlineDrain: CheckedContinuation<Void, Never>?
    private var inputEnded = false
    private var failed = false
    private var inputPosition = 0
    private var presegmentedInput = false
    private var coverageCursor = 0
    private var pendingUnprocessed: [InputUnprocessed] = []
    private var activeRecognitionJob: AudioWindow?
    private var closedThrough = 0
    private var revision = 0
    private var latestDraftRevision: Int?
    private var lastDraftTranslationBlock = 0
    private var lastDraftTranslationSourceRevision = 0
    private var activeRecognitionID = 0
    private var activeRecognitionLastPartial: String?
    private var lastDraftSourceBlock = 0
    private var lastDraftSourceText = ""
    private var lastDraftSourceLanguage: CaptionLanguage?
    private var activeTranslationID = 0
    private var activeTranslationEmittedPartial = false
    private var activeTranslationLastPartial: String?
    private var activeTranslationTask: Task<Void, Never>?
    private var activeTranslationWasCancelled = false
    private var activeTranslationIsDraft = false
    private var activeTranslationIsCooperativelyCancellable = false
    private var activeTranslationSource: String?
    private var activeTranslationSourceLanguage: CaptionLanguage?
    private var lastTranslationPartialEmittedAt: ContinuousClock.Instant?
    private var lastDraftTranslationSubmittedAt: ContinuousClock.Instant?
    private var lastDraftTranslationSubmittedCharacterCount: Int?
    private var lastDraftTranslationSubmittedBlock = 0
    private var draftTranslationTimer: Task<Void, Never>?
    private var draftTranslationTimerGeneration = 0
    private var lastRecognition: RecognitionCache?
    private var nextBlockStart: (block: Int, sample: Int)?
    private var lastTranslation: Translation?
    private var draftAgreement = DraftBlockAgreement()
    private var lockedSourceLanguage: CaptionLanguage?
    private var lastSpeechEnd: Double?
    private var asrContext = ""
    private var translationContexts: [CaptionLanguage?: TranslationContext] = [:]

    public init(
        recognizer: any SpeechRecognizer,
        translator: (any CaptionTranslator)?,
        emitTranslationPartials: Bool = true,
        enableDrafts: Bool = true,
        previewForcedContinuations: Bool = false,
        completeEnglishForcedBoundaries: Bool = false,
        completeForcedBoundaries: Bool = false,
        incrementalRecognition: Bool = false,
        bridgeQuietSpeech: Bool = false,
        translationSettings: CaptionTranslationSettings = CaptionTranslationSettings(),
        onTiming: (@Sendable (CaptionTiming) -> Void)? = nil,
        onFinalWindow: (@Sendable (AudioWindow) -> Void)? = nil
    ) {
        let completesForcedBoundaries = completeEnglishForcedBoundaries || completeForcedBoundaries
        let forcedBoundaryRecognizer = completesForcedBoundaries ? recognizer as? any ForcedBoundarySpeechRecognizer : nil
        self.recognizer = recognizer
        self.translator = translator
        self.languageRecognizer = nil
        self.detectEachUtterance = false
        self.boundaryRecognizer = forcedBoundaryRecognizer
        self.translators = [:]
        self.emitTranslationPartials = emitTranslationPartials
        self.translationSettings = translationSettings
        self.onTiming = onTiming
        self.onFinalWindow = onFinalWindow
        self.windows = AudioWindows(
            enableDrafts: enableDrafts,
            previewForcedContinuations: previewForcedContinuations,
            sampleAccurateForcedBoundaries: forcedBoundaryRecognizer == nil,
            incrementalRecognition: incrementalRecognition,
            bridgeQuietSpeech: bridgeQuietSpeech
        )
        (events, eventSink) = AsyncStream.makeStream(of: CaptionEvent.self)
    }

    public init(
        detecting recognizer: any LanguageDetectingSpeechRecognizer,
        translators: [CaptionLanguage: any CaptionTranslator],
        detectEachUtterance: Bool = false,
        emitTranslationPartials: Bool = true,
        enableDrafts: Bool = true,
        previewForcedContinuations: Bool = false,
        completeEnglishForcedBoundaries: Bool = false,
        completeForcedBoundaries: Bool = false,
        incrementalRecognition: Bool = false,
        translationSettings: CaptionTranslationSettings = CaptionTranslationSettings(),
        onTiming: (@Sendable (CaptionTiming) -> Void)? = nil,
        onFinalWindow: (@Sendable (AudioWindow) -> Void)? = nil
    ) {
        let completesForcedBoundaries = completeEnglishForcedBoundaries || completeForcedBoundaries
        let forcedBoundaryRecognizer = completesForcedBoundaries ? recognizer as? any ForcedBoundarySpeechRecognizer : nil
        self.recognizer = recognizer
        self.translator = nil
        self.languageRecognizer = recognizer
        self.detectEachUtterance = detectEachUtterance
        self.boundaryRecognizer = forcedBoundaryRecognizer
        self.translators = translators
        self.emitTranslationPartials = emitTranslationPartials
        self.translationSettings = translationSettings
        self.onTiming = onTiming
        self.onFinalWindow = onFinalWindow
        self.windows = AudioWindows(
            enableDrafts: enableDrafts,
            previewForcedContinuations: previewForcedContinuations,
            sampleAccurateForcedBoundaries: forcedBoundaryRecognizer == nil,
            incrementalRecognition: incrementalRecognition
        )
        (events, eventSink) = AsyncStream.makeStream(of: CaptionEvent.self)
    }

    public func append(_ samples: [Float]) {
        guard !inputEnded, !failed else { return }
        inputPosition += samples.count
        let jobs = windows.append(samples)
        collectDroppedInput()
        enqueue(jobs)
        settleCoverage()
    }

    public func appendOffline(_ samples: [Float]) async {
        guard !inputEnded, !failed else { return }
        inputPosition += samples.count
        let completed = windows.append(samples).filter { $0.stage == .final }
        collectDroppedInput()
        guard !completed.isEmpty else {
            settleCoverage()
            return
        }
        await enqueueOffline(completed)
        settleCoverage()
    }

    /// Submits one complete utterance without passing it through the live window builder.
    public func appendFinalUtterance(_ samples: [Float], block: Int, start: Int) async {
        guard !inputEnded, !failed, !samples.isEmpty else { return }
        presegmentedInput = true
        inputPosition = max(inputPosition, start)
        let window = AudioWindow(
            block: block, stage: .final, samples: samples, audioStart: start,
            span: start..<(start + samples.count), retainsTail: false,
            requiresWholeWindowDecoding: false, diagnostics: nil
        )
        inputPosition = max(inputPosition, start + samples.count)
        await enqueueOffline([window])
        settleCoverage(force: true)
    }

    private func enqueueOffline(_ jobs: [AudioWindow]) async {
        enqueue(jobs)
        if recognizing || translating || !finals.isEmpty || !translationFinals.isEmpty {
            await withCheckedContinuation { offlineDrain = $0 }
        }
    }

    public func finish(inputEnd: Int? = nil) {
        guard !inputEnded, !failed else { return }
        inputEnded = true
        if let inputEnd {
            inputPosition = max(inputPosition, inputEnd)
        }
        if !presegmentedInput {
            let jobs = windows.finish()
            collectDroppedInput()
            enqueue(jobs)
        }
        settleCoverage(force: true)
        finishEventsIfReady()
    }

    private func enqueue(_ jobs: [AudioWindow]) {
        for job in jobs {
            switch job.stage {
            case .draft:
                draft = job
            case .final:
                onFinalWindow?(job)
                closedThrough = job.block
                if let pending = draft, pending.block <= job.block { draft = nil }
                cancelActiveDraftTranslation()
                if let pending = translationDraft, pending.caption.block <= job.block {
                    translationDraft = nil
                    translationDraftReadyAt = nil
                    cancelDraftTranslationTimer()
                }
                finals.append(job)
            }
        }
        guard finals.count <= Self.maximumPendingFinals else {
            fail(.recognitionBacklog, message: "音声認識が追いつかず，確定処理が滞留したため停止した．")
            return
        }
        recognizeNext()
    }

    private func recognizeNext() {
        guard !recognizing, !failed else { return }
        let queued: AudioWindow
        if !finals.isEmpty {
            queued = finals.removeFirst()
        } else if let pending = draft {
            queued = pending
            draft = nil
        } else {
            finishEventsIfReady()
            return
        }
        let job: AudioWindow
        if let nextBlockStart, nextBlockStart.block == queued.block {
            job = queued.starting(at: nextBlockStart.sample)
            if job.stage == .final { self.nextBlockStart = nil }
        } else {
            job = queued
        }
        recognizing = true
        activeRecognitionJob = job
        activeRecognitionID += 1
        let recognitionID = activeRecognitionID
        activeRecognitionLastPartial = nil
        if job.stage == .final, recognizer is any DraftRecognitionReusable, let cached = lastRecognition,
           canReuseDraftRecognition(cached, for: job) {
            recognized(job, text: cached.text, language: cached.language, elapsedSeconds: nil)
            return
        }
        let languageResetter: (any LanguageDetectionResetting)?
        if shouldResetLanguageDetection(for: job) {
            languageResetter = languageRecognizer as? any LanguageDetectionResetting
            if languageResetter != nil { lockedSourceLanguage = nil }
        } else {
            languageResetter = nil
        }
        let currentPrompt = asrContext
        let boundaryRecognizer = job.retainsTail ? self.boundaryRecognizer : nil
        Task {
            let started = ContinuousClock.now
            do {
                if let languageResetter {
                    await languageResetter.resetLanguageDetection()
                }
                if let boundaryRecognizer {
                    let result = try await boundaryRecognizer.recognizeCompletingForcedBoundary(job)
                    recognized(
                        job, text: result.text, language: languageRecognizer == nil ? nil : result.language,
                        continuation: result.continuation,
                        elapsedSeconds: Self.seconds(since: started)
                    )
                    return
                }
                if let languageRecognizer {
                    let result = try await languageRecognizer.recognizeWithLanguage(job)
                    recognized(job, text: result.text, language: result.language, elapsedSeconds: Self.seconds(since: started))
                    return
                }
                let text: String
                if job.stage == .draft, let streaming = recognizer as? any StreamingContextualSpeechRecognizer {
                    text = try await streaming.recognizeStreaming(job, prompt: currentPrompt) { partial in
                        await self.recognizedPartial(job, id: recognitionID, text: partial)
                    }
                } else if job.stage == .draft, let streaming = recognizer as? any StreamingSpeechRecognizer {
                    text = try await streaming.recognizeStreaming(job) { partial in
                        await self.recognizedPartial(job, id: recognitionID, text: partial)
                    }
                } else if let contextual = recognizer as? any ContextualSpeechRecognizer {
                    text = try await contextual.recognize(job, prompt: currentPrompt)
                } else {
                    text = try await recognizer.recognize(job)
                }
                recognized(job, text: text, elapsedSeconds: Self.seconds(since: started))
            } catch {
                fail(.asrWorkerFailure, message: "音声認識に失敗した．\(error.localizedDescription)")
            }
        }
    }

    private func canReuseDraftRecognition(_ cached: RecognitionCache, for job: AudioWindow) -> Bool {
        let draft = cached.window
        guard !job.retainsTail,
              draft.stage == .draft,
              draft.block == job.block,
              draft.audioStart == job.audioStart,
              draft.span.lowerBound == job.span.lowerBound else {
            return false
        }
        if draft.span == job.span, draft.audioEnd == job.audioEnd {
            return true
        }
        guard job.span.upperBound >= draft.span.upperBound,
              job.audioEnd >= draft.audioEnd,
              let draftDiagnostics = draft.diagnostics,
              let finalDiagnostics = job.diagnostics else {
            return false
        }
        return draftDiagnostics.speechEnd == finalDiagnostics.speechEnd
    }

    private func shouldResetLanguageDetection(for job: AudioWindow) -> Bool {
        if detectEachUtterance { return true }
        guard languageRecognizer != nil, let lastSpeechEnd else { return false }
        let start = Double(job.span.lowerBound) / Double(AudioWindows.sampleRate)
        return start - lastSpeechEnd >= Self.languageRedetectionGap
    }

    private func commitments(for block: Int) -> (source: String?, translation: String?) {
        (draftAgreement.committedSource(for: block), draftAgreement.committedTranslation(for: block))
    }

    private func enforcingCommittedSource(in caption: Caption, commitment: String?) -> String {
        guard caption.stage == .draft, let commitment else { return caption.source }
        return DraftPrefixAgreement.enforcing(committed: commitment, hypothesis: caption.source)
    }

    private func recognizedPartial(_ job: AudioWindow, id: Int, text: String) {
        guard !failed, id == activeRecognitionID, job.stage == .draft, job.block > closedThrough else {
            return
        }
        let cleaned = CaptionTextFilter.clean(text)
        guard let partial = draftAgreement.enforceSourcePartial(block: job.block, hypothesis: cleaned),
              !partial.isEmpty, partial != activeRecognitionLastPartial else { return }
        if lastDraftSourceBlock == job.block,
           partial.count < lastDraftSourceText.count,
           lastDraftSourceText.lowercased().hasPrefix(partial.lowercased()) {
            return
        }
        activeRecognitionLastPartial = partial
        windows.updateDraftEndpoint(block: job.block, source: partial, audioEnd: job.span.upperBound)
        lastDraftSourceBlock = job.block
        lastDraftSourceText = partial
        revision += 1
        latestDraftRevision = revision
        let commitment = commitments(for: job.block)
        let caption = Caption(
            window: job, revision: revision, source: partial,
            committedSource: commitment.source, committedTranslation: commitment.translation
        )
        eventSink.yield(.caption(caption))
    }

    private func recognized(
        _ job: AudioWindow, text: String, language: CaptionLanguage? = nil,
        continuation: DetectedSpeech.Continuation? = nil, elapsedSeconds: Double?
    ) {
        recognizing = false
        activeRecognitionJob = nil
        guard !failed else { return }
        if let elapsedSeconds {
            onTiming?(CaptionTiming(
                stage: job.stage,
                block: job.block,
                kind: .recognition,
                audioSeconds: Double(job.samples.count) / Double(AudioWindows.sampleRate),
                elapsedSeconds: elapsedSeconds
            ))
        }
        var source = CaptionTextFilter.clean(text)
        var endSample = job.span.upperBound
        if let continuation, endSample < continuation.endSample, continuation.endSample < job.audioEnd {
            let completed = CaptionTextFilter.clean(continuation.text)
            if !source.isEmpty, !completed.isEmpty {
                source = completed
                endSample = continuation.endSample
                nextBlockStart = (job.block + 1, endSample)
            }
        }
        var effectiveLanguage = language
        // Each incremental decoder starts with fresh language detection. An
        // acronym from a draft must not lock later turns to the wrong language.
        if languageRecognizer != nil && !windows.incrementalRecognition && !detectEachUtterance {
            if let lockedSourceLanguage {
                effectiveLanguage = lockedSourceLanguage
            } else if let language {
                lockedSourceLanguage = language
            }
        }
        let jobEnd = Double(endSample) / Double(AudioWindows.sampleRate)
        lastSpeechEnd = max(lastSpeechEnd ?? jobEnd, jobEnd)

        let recognizedSource = source
        if job.stage == .draft {
            if job.block > closedThrough {
                if job.canCommitDraft {
                    source = draftAgreement.observeSource(
                        block: job.block, hypothesis: source, settled: windows.incrementalRecognition
                    )
                } else if let prefix = commitments(for: job.block).source {
                    source = DraftPrefixAgreement.enforcing(committed: prefix, hypothesis: source)
                }
            }
            windows.updateDraftEndpoint(block: job.block, source: source, audioEnd: job.span.upperBound)
        } else {
            if let committedSource = commitments(for: job.block).source {
                source = DraftPrefixAgreement.enforcing(committed: committedSource, hypothesis: source)
            }
        }
        lastRecognition = RecognitionCache(
            window: job,
            text: job.stage == .draft ? recognizedSource : source,
            language: effectiveLanguage
        )
        let unchangedStreamDraft = windows.incrementalRecognition && job.stage == .draft &&
            job.block == lastDraftSourceBlock && source == lastDraftSourceText &&
            effectiveLanguage == lastDraftSourceLanguage
        if job.stage == .final || (job.block > closedThrough && !source.isEmpty && !unchangedStreamDraft) {
            revision += 1
            let commitment = commitments(for: job.block)
            let caption = Caption(
                window: job, revision: revision, source: source, sourceLanguage: effectiveLanguage,
                endSample: endSample, committedSource: commitment.source, committedTranslation: commitment.translation
            )
            if job.stage == .draft {
                latestDraftRevision = revision
                lastDraftSourceBlock = job.block
                lastDraftSourceText = source
                lastDraftSourceLanguage = effectiveLanguage
                if translationDraft?.caption.sourceLanguage != effectiveLanguage {
                    translationDraft = nil
                    translationDraftReadyAt = nil
                    cancelDraftTranslationTimer()
                }
            } else if languageRecognizer == nil, !source.isEmpty {
                let joined = asrContext.isEmpty ? source : "\(asrContext) \(source)"
                asrContext = String(joined.suffix(180))
            }
            eventSink.yield(.caption(caption))
            let hasWords = source.contains(where: { $0.isLetter || $0.isNumber })
            let endsPhrase = source.last.map { ".!?。！？、,".contains($0) } ?? false
            let readyToTranslate = job.stage == .final || source.count >= 6 || endsPhrase
            let selectedTranslator = effectiveLanguage.flatMap { translators[$0] } ?? translator
            if job.stage == .final, let pending = deferredTranslation,
               !hasWords || selectedTranslator == nil || pending.caption.sourceLanguage != effectiveLanguage ||
                pending.caption.block + 1 != caption.block || pending.caption.end != caption.start {
                flushDeferredTranslation()
            }
            if let selectedTranslator, hasWords, readyToTranslate {
                let context = translationContexts[effectiveLanguage, default: TranslationContext()].reference(startingAt: caption.start)
                let request = Translation(
                    caption: caption, context: context, translator: selectedTranslator,
                    canCommitDraft: job.canCommitDraft && (!windows.incrementalRecognition || languageRecognizer == nil)
                )
                if job.stage == .final {
                    queueFinalTranslation(request, reason: job.diagnostics?.closeReason)
                } else {
                    scheduleDraftTranslation(request)
                }
            }
        }
        guard translationFinals.count <= Self.maximumPendingFinals else {
            fail(.translationBacklog, message: "確定訳の処理が追いつかないため停止した．")
            return
        }
        translateNext()
        recognizeNext()
        settleCoverage(force: job.stage == .final)
    }

    /// Leave original captions and timings intact. An ASR time limit can
    /// split a word, so defer its translation until the next source arrives.
    private func queueFinalTranslation(_ request: Translation, reason: AudioWindowCloseReason?) {
        var group = request
        if let previous = deferredTranslation {
            let left = previous.source
            let right = request.source
            let space = left.last?.isASCII == true && right.first?.isASCII == true
            group.joinedSource = left + (space ? " " : "") + right
            group.caption.translationStartBlock = previous.caption.translationStartBlock ?? previous.caption.block
        }
        deferredTranslation = group
        let first = group.caption.translationStartBlock ?? group.caption.block
        let forced = reason == .forcedPause || reason == .forcedFallback
        let terminal = group.source.last.map { ".!?。．！？".contains($0) } ?? false
        // Bound latency and the source length even in continuous speech.
        if !translationSettings.joinForcedTranslations || !forced || terminal || group.caption.block - first >= 2 {
            flushDeferredTranslation()
        }
    }

    private func flushDeferredTranslation() {
        guard let request = deferredTranslation else { return }
        deferredTranslation = nil
        translationFinals.append(request)
        translationContexts[request.caption.sourceLanguage, default: TranslationContext()].remember(request)
    }

    private func scheduleDraftTranslation(_ request: Translation) {
        guard translationSettings.translateDrafts else { return }
        if translating, activeTranslationIsDraft,
           activeTranslationSource == request.caption.source,
           activeTranslationSourceLanguage == request.caption.sourceLanguage {
            return
        }
        let source = request.caption.source
        let endsPhrase = source.last.map { ".!?。！？、,".contains($0) } ?? false
        let continuesSameBlock = request.caption.block == lastDraftTranslationSubmittedBlock
        if continuesSameBlock,
           let lastCount = lastDraftTranslationSubmittedCharacterCount,
           abs(source.count - lastCount) < translationSettings.draftMinimumCharacterDelta,
           !endsPhrase {
            return
        }

        cancelActiveDraftTranslation()
        var delay = 0.0
        if continuesSameBlock, let lastSubmittedAt = lastDraftTranslationSubmittedAt {
            let elapsed = Self.seconds(lastSubmittedAt.duration(to: .now))
            delay = max(0, translationSettings.draftThrottleInterval - elapsed)
        }
        translationDraft = request
        if delay > 0 {
            let milliseconds = max(1, Int((delay * 1000).rounded(.up)))
            translationDraftReadyAt = ContinuousClock.now.advanced(by: .milliseconds(milliseconds))
        } else {
            translationDraftReadyAt = nil
        }
        scheduleDraftTranslationTimerIfNeeded()
    }

    private func scheduleDraftTranslationTimerIfNeeded() {
        cancelDraftTranslationTimer()
        guard translationDraft != nil else { return }
        guard let readyAt = translationDraftReadyAt else {
            translateNext()
            return
        }
        let delay = Self.seconds(ContinuousClock.now.duration(to: readyAt))
        guard delay > 0 else {
            translateNext()
            return
        }

        draftTranslationTimerGeneration += 1
        let generation = draftTranslationTimerGeneration
        let milliseconds = max(1, Int((delay * 1000).rounded(.up)))
        draftTranslationTimer = Task {
            do {
                try await Task.sleep(for: .milliseconds(milliseconds))
            } catch {
                return
            }
            draftTranslationTimerFired(generation: generation)
        }
    }

    private func draftTranslationTimerFired(generation: Int) {
        guard generation == draftTranslationTimerGeneration else { return }
        draftTranslationTimer = nil
        translateNext()
    }

    private func cancelDraftTranslationTimer() {
        draftTranslationTimerGeneration += 1
        draftTranslationTimer?.cancel()
        draftTranslationTimer = nil
    }

    private func cancelActiveDraftTranslation() {
        guard translating, activeTranslationIsDraft, activeTranslationIsCooperativelyCancellable,
              !activeTranslationWasCancelled else { return }
        activeTranslationWasCancelled = true
        activeTranslationTask?.cancel()
    }

    private func clearActiveTranslationState() {
        activeTranslationTask = nil
        activeTranslationWasCancelled = false
        activeTranslationIsDraft = false
        activeTranslationIsCooperativelyCancellable = false
        activeTranslationSource = nil
        activeTranslationSourceLanguage = nil
        activeTranslationEmittedPartial = false
        activeTranslationLastPartial = nil
        lastTranslationPartialEmittedAt = nil
    }

    private func translationCancelled(id: Int) {
        guard id == activeTranslationID else { return }
        translating = false
        clearActiveTranslationState()
        translateNext()
        finishEventsIfReady()
    }

    private func translateNext() {
        guard !translating, !failed else { return }
        let request: Translation
        if !translationFinals.isEmpty {
            request = translationFinals.removeFirst()
        } else if let pending = translationDraft {
            if let readyAt = translationDraftReadyAt,
               Self.seconds(ContinuousClock.now.duration(to: readyAt)) > 0 {
                finishEventsIfReady()
                return
            }
            request = pending
            translationDraft = nil
            translationDraftReadyAt = nil
            cancelDraftTranslationTimer()
        } else {
            finishEventsIfReady()
            return
        }
        translating = true
        activeTranslationID += 1
        let translationID = activeTranslationID
        activeTranslationEmittedPartial = false
        activeTranslationLastPartial = nil
        activeTranslationWasCancelled = false
        activeTranslationIsDraft = request.caption.stage == .draft
        activeTranslationIsCooperativelyCancellable = request.translator is any CooperativelyCancellableCaptionTranslator
        activeTranslationSource = request.source
        activeTranslationSourceLanguage = request.caption.sourceLanguage
        lastTranslationPartialEmittedAt = nil
        if activeTranslationIsDraft {
            lastDraftTranslationSubmittedAt = .now
            lastDraftTranslationSubmittedCharacterCount = request.caption.source.count
            lastDraftTranslationSubmittedBlock = request.caption.block
        }

        if let cached = lastTranslation, cached.source == request.source,
           cached.caption.sourceLanguage == request.caption.sourceLanguage,
           cached.context == request.context, let translation = cached.rawTranslation {
            translated(request, id: translationID, text: translation, elapsedSeconds: nil)
            return
        }
        let task = Task {
            let started = ContinuousClock.now
            do {
                let text: String
                if emitTranslationPartials, let streaming = request.translator as? any StreamingCaptionTranslator {
                    text = try await streaming.translateStreaming(
                        request.source,
                        context: request.context
                    ) { partial in
                        await self.translatedPartial(request, id: translationID, text: partial)
                    }
                } else {
                    text = try await request.translator.translate(request.source, context: request.context)
                }
                translated(request, id: translationID, text: text, elapsedSeconds: Self.seconds(since: started))
            } catch is CancellationError {
                translationCancelled(id: translationID)
            } catch {
                if activeTranslationWasCancelled || Task.isCancelled {
                    translationCancelled(id: translationID)
                } else {
                    fail(.translatorFailure, message: "翻訳に失敗した．\(error.localizedDescription)")
                }
            }
        }
        activeTranslationTask = task
    }

    private func canDeliverDraftTranslation(_ caption: Caption) -> Bool {
        guard caption.block > closedThrough else { return false }
        if caption.block == lastDraftSourceBlock && caption.sourceLanguage != lastDraftSourceLanguage {
            return false
        }
        if lastDraftTranslationBlock > caption.block { return false }
        if lastDraftTranslationBlock == caption.block &&
            lastDraftTranslationSourceRevision > caption.revision {
            return false
        }
        return true
    }

    private func translatedPartial(_ request: Translation, id: Int, text: String) {
        guard emitTranslationPartials, !failed, id == activeTranslationID, !activeTranslationWasCancelled else { return }
        let partial = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !partial.isEmpty, partial != activeTranslationLastPartial else { return }
        let now = ContinuousClock.now
        if translationSettings.partialPublishInterval > 0,
           let lastEmittedAt = lastTranslationPartialEmittedAt,
           Self.seconds(lastEmittedAt.duration(to: now)) < translationSettings.partialPublishInterval {
            return
        }
        let caption = request.caption
        var presented = partial
        if caption.stage == .draft {
            guard canDeliverDraftTranslation(caption) else { return }
            guard let enforced = draftAgreement.enforceTranslationPartial(
                block: caption.block,
                hypothesis: partial
            ) else { return }
            presented = enforced
        } else if let committed = caption.committedTranslation {
            if partial.unicodeScalars.count < committed.unicodeScalars.count,
               DraftPrefixAgreement.hasExactPrefix(committed, prefix: partial) {
                return
            }
            let enforced = DraftPrefixAgreement.enforcing(committed: committed, hypothesis: partial)
            guard enforced != committed else { return }
            presented = enforced
        }
        activeTranslationLastPartial = presented
        activeTranslationEmittedPartial = true
        lastTranslationPartialEmittedAt = now
        revision += 1
        if caption.stage == .draft {
            latestDraftRevision = revision
            lastDraftTranslationBlock = caption.block
            lastDraftTranslationSourceRevision = caption.revision
        }
        let commitment = caption.stage == .final
            ? (source: caption.committedSource, translation: caption.committedTranslation)
            : commitments(for: caption.block)
        eventSink.yield(.caption(caption.updating(
            revision: revision,
            source: enforcingCommittedSource(in: caption, commitment: commitment.source),
            translation: presented,
            committedSource: commitment.source,
            committedTranslation: commitment.translation
        )))
    }

    private func translated(_ request: Translation, id: Int, text: String, elapsedSeconds: Double?) {
        let isCurrent = id == activeTranslationID
        let wasCancelled = isCurrent && activeTranslationWasCancelled
        let hadPartial = isCurrent && activeTranslationEmittedPartial
        translating = false
        clearActiveTranslationState()
        guard !failed else { return }
        if wasCancelled {
            translateNext()
            finishEventsIfReady()
            return
        }
        if let elapsedSeconds {
            onTiming?(CaptionTiming(
                stage: request.caption.stage,
                block: request.caption.block,
                kind: .translation,
                audioSeconds: max(0, request.caption.end - request.caption.start),
                elapsedSeconds: elapsedSeconds
            ))
        }

        var presented = text
        var deliverDraft = false
        if request.caption.stage == .draft {
            deliverDraft = canDeliverDraftTranslation(request.caption)
            if deliverDraft && request.canCommitDraft {
                // This captioner only translates between English and Japanese, so
                // every draft translation uses the stricter reordering-safe rule.
                presented = draftAgreement.observeTranslation(
                    block: request.caption.block,
                    hypothesis: text,
                    requiresPhraseBoundary: true
                )
            } else if deliverDraft, let prefix = commitments(for: request.caption.block).translation {
                presented = DraftPrefixAgreement.enforcing(committed: prefix, hypothesis: text)
            }
        }
        if request.caption.stage == .final, let committed = request.caption.committedTranslation {
            presented = DraftPrefixAgreement.enforcing(committed: committed, hypothesis: presented)
        }
        var response = request
        response.rawTranslation = text
        response.caption.translation = presented
        if response.caption.stage == .final || deliverDraft {
            lastTranslation = response
        }
        let caption = response.caption
        let commitment = caption.stage == .final
            ? (source: caption.committedSource, translation: caption.committedTranslation)
            : commitments(for: caption.block)
        if caption.stage == .final {
            if hadPartial {
                revision += 1
                eventSink.yield(.caption(caption.updating(
                    revision: revision,
                    translation: presented,
                    complete: true,
                    committedSource: commitment.source,
                    committedTranslation: commitment.translation
                )))
            } else {
                eventSink.yield(.caption(caption.updating(
                    translation: presented,
                    complete: true,
                    committedSource: commitment.source,
                    committedTranslation: commitment.translation
                )))
            }
        } else if deliverDraft {
            if caption.revision < (latestDraftRevision ?? 0) {
                revision += 1
                latestDraftRevision = revision
                eventSink.yield(.caption(caption.updating(
                    revision: revision,
                    source: enforcingCommittedSource(in: caption, commitment: commitment.source),
                    translation: presented,
                    committedSource: commitment.source,
                    committedTranslation: commitment.translation
                )))
            } else {
                eventSink.yield(.caption(caption.updating(
                    source: enforcingCommittedSource(in: caption, commitment: commitment.source),
                    translation: presented,
                    committedSource: commitment.source,
                    committedTranslation: commitment.translation
                )))
            }
            lastDraftTranslationBlock = caption.block
            lastDraftTranslationSourceRevision = caption.revision
        }
        translateNext()
        finishEventsIfReady()
    }

    private func collectDroppedInput() {
        for range in windows.takeDroppedInput() where !range.isEmpty {
            pendingUnprocessed.append(InputUnprocessed(
                startSample: range.lowerBound,
                endSample: range.upperBound,
                reason: .shortSegmentFiltered
            ))
        }
        pendingUnprocessed.sort { $0.startSample < $1.startSample }
    }

    private var segmentationCoverageBoundary: Int {
        if presegmentedInput || inputEnded { return inputPosition }
        return min(inputPosition, windows.coverageBoundary)
    }

    private var firstIncompleteFinalStart: Int? {
        var result: Int?
        if let active = activeRecognitionJob, active.stage == .final {
            result = active.span.lowerBound
        }
        if let queued = finals.first {
            result = min(result ?? queued.span.lowerBound, queued.span.lowerBound)
        }
        return result
    }

    private func settleCoverage(force: Bool = false) {
        guard !failed else { return }
        while coverageCursor < inputPosition {
            var limit = min(segmentationCoverageBoundary, inputPosition)
            if let firstIncomplete = firstIncompleteFinalStart {
                limit = min(limit, firstIncomplete)
            }
            guard limit > coverageCursor else { return }
            let nextDrop = pendingUnprocessed.first
            let settlesDrop = nextDrop.map { $0.startSample < limit } ?? false
            if !force, !settlesDrop, limit - coverageCursor < Self.coverageEmissionQuantum {
                return
            }
            if let drop = nextDrop, drop.startSample < limit {
                if coverageCursor < drop.startSample {
                    let coverageEnd = min(drop.startSample, limit)
                    emitCoverage(coverageCursor..<coverageEnd)
                    coverageCursor = coverageEnd
                }
                guard coverageCursor >= drop.startSample, drop.endSample <= limit else { return }
                eventSink.yield(.inputUnprocessed(drop))
                coverageCursor = max(coverageCursor, drop.endSample)
                pendingUnprocessed.removeFirst()
                continue
            }
            emitCoverage(coverageCursor..<limit)
            coverageCursor = limit
        }
    }

    private func emitCoverage(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        eventSink.yield(.asrCoverage(ASRCoverage(startSample: range.lowerBound, endSample: range.upperBound)))
    }

    private func finishEventsIfReady() {
        guard !recognizing, !translating, draft == nil, finals.isEmpty,
              translationDraft == nil, translationFinals.isEmpty else { return }
        if inputEnded && !failed && deferredTranslation != nil {
            flushDeferredTranslation()
            translateNext()
            return
        }
        offlineDrain?.resume()
        offlineDrain = nil
        if inputEnded {
            settleCoverage(force: true)
            eventSink.finish()
        }
    }

    private func fail(_ reason: CaptionFailureReason, message: String) {
        guard !failed else { return }
        failed = true
        offlineDrain?.resume()
        offlineDrain = nil
        eventSink.yield(.failure(CaptionFailure(reason: reason, message: message)))
        eventSink.finish()
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        seconds(start.duration(to: .now))
    }
}
