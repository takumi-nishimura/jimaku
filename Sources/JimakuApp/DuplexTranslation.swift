import Foundation
import JimakuCore

struct DuplexTranslation {
    static let flags: Set<String> = [
        "--json", "--tts-profile", "--drafts", "--no-vad", "--speech-stream", "--speak", "--speech-interrupt", "--turn-taking"
    ]
    static let values: Set<String> = [
        "--local-language", "--engine", "--speech-device", "--speech-model", "--local-model", "--peer-model",
        "--local-output", "--peer-output", "--speech-wav", "--voice-reference", "--voice-transcript",
        "--unattributed-replies"
    ]

    let local: LiveOptions
    let peer: LiveOptions
    let replies: LiveOptions?
    let localOutput: String?
    let peerOutput: String?
    let directory: URL?
    let estimated: Bool
    let turnTaking: Bool
    var captionSettings: CaptionTranslationSettings {
        CaptionTranslationSettings(translateDrafts: false, joinForcedTranslations: estimated || local.speak)
    }

    init(_ options: [String: String], files: Bool, inputUIDs: [String], estimated: Bool = false) throws {
        self.estimated = estimated
        turnTaking = options["--turn-taking"] != nil
        guard !turnTaking || !estimated else {
            throw JimakuError("--turn-taking は話者ごとに独立した2つの入力が必要です．")
        }
        let language = options["--local-language"] ?? "ja"
        guard language == "ja" || language == "en" else {
            throw JimakuError("--local-language に ja または en を指定する．")
        }
        let other = language == "ja" ? "en" : "ja"
        localOutput = options["--local-output"]
        peerOutput = options["--peer-output"]
        directory = options["--speech-wav"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if options["--speak"] != nil {
            if files {
                guard directory != nil, localOutput == nil, peerOutput == nil, options["--speech-interrupt"] == nil else {
                    throw JimakuError("ファイル通訳の読み上げには --speech-wav だけを指定する．")
                }
            } else {
                guard directory == nil, let localOutput, let peerOutput, localOutput != peerOutput,
                      !inputUIDs.contains(localOutput), !inputUIDs.contains(peerOutput) else {
                    throw JimakuError("入力と異なる2つの出力先を --local-output と --peer-output に指定する．")
                }
            }
        } else if directory != nil || localOutput != nil || peerOutput != nil {
            throw JimakuError("音声の出力先には --speak が必要です．")
        }
        if options["--local-model"] != nil || options["--peer-model"] != nil {
            guard options["--speech-model"] == nil, options["--local-model"] != nil,
                  options["--peer-model"] != nil else {
                throw JimakuError("--speech-model を共通で指定するか，--local-model と --peer-model を組み合わせる．")
            }
        }

        // Reuse the single-direction engine and reference-voice validation.
        func direction(_ from: String, _ to: String, isLocal: Bool) throws -> LiveOptions {
            var args = ["--headless", "--from", from, "--to", to, "--translate-final-only"]
            for flag in ["--drafts", "--no-vad", "--speech-stream", "--speak", "--speech-interrupt"]
                where options[flag] != nil {
                args.append(flag)
            }
            for key in ["--engine", "--speech-device"] {
                if let value = options[key] { args += [key, value] }
            }
            if let model = options[isLocal ? "--local-model" : "--peer-model"] ?? options["--speech-model"] {
                args += ["--speech-model", model]
            }
            if isLocal {
                if options["--tts-profile"] != nil { args.append("--tts-profile") }
                for key in ["--voice-reference", "--voice-transcript"] {
                    if let value = options[key] { args += [key, value] }
                }
            }
            return try LiveOptions(args)
        }
        local = try direction(language, other, isLocal: true)
        peer = try direction(other, language, isLocal: false)
        if let source = options["--unattributed-replies"] {
            guard estimated, ["auto", "ja", "en"].contains(source) else {
                throw JimakuError("--unattributed-replies は単一入力の --json 専用です．auto，ja，en を指定する．")
            }
            // For auto detection use the model that accepts English. The
            // Japanese direction may be configured with a Japanese-only model.
            let modelLanguage = source == "auto" ? "en" : source
            replies = try direction(source, "off", isLocal: language == modelLanguage)
        } else {
            replies = nil
        }
    }

    func validateRoutes(inputs: [SpeechDevice]) throws {
        guard let localOutput, let peerOutput else { return }
        let outputs = try SpeechDevice.outputs()
        guard let first = outputs.first(where: { $0.uid == localOutput }),
              let second = outputs.first(where: { $0.uid == peerOutput }),
              first.id != second.id, !inputs.contains(where: { $0.id == first.id || $0.id == second.id }) else {
            throw JimakuError("音声出力が見つからないか入力と重複している．--list-output-devices で確認する．")
        }
    }
}
