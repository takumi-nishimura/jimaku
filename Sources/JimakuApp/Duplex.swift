import Foundation

struct DuplexOptions {
    static let help = """
    jimaku duplex (--mic | --local-input UID) (--system | --peer-input UID)
                  [--local-channel N] [--peer-channel N] --pcm [--seconds N]
    jimaku duplex --local-file AUDIO --peer-file AUDIO --pcm [--seconds N]

    --mic pins the current default input. Channels start at 1 (default 1).
    --system captures system playback. Use headphones to avoid acoustic echo.
    --pcm writes raw stereo PCM16LE at 16 kHz to stdout, local then peer.
    Timing and per-channel diagnostics go to stderr. Use Ctrl+C to finish.
    """

    enum Source: Equatable {
        case file(URL)
        case device(uid: String?, channel: Int)
        case system
    }

    let local: Source
    let peer: Source
    let limit: Int?
    var live: Bool {
        if case .file = local { return false }
        return true
    }

    init(_ arguments: [String]) throws {
        let flags: Set<String> = ["--mic", "--system", "--pcm"]
        let values: Set<String> = ["--local-input", "--peer-input", "--local-file", "--peer-file",
                                   "--local-channel", "--peer-channel", "--seconds"]
        var options: [String: String] = [:]
        var iterator = arguments.makeIterator()
        while let key = iterator.next() {
            guard options[key] == nil else { throw JimakuError("\(key) が重複している．") }
            if flags.contains(key) {
                options[key] = ""
            } else if values.contains(key), let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") {
                options[key] = value
            } else {
                throw JimakuError("duplex の引数を確認する．jimaku duplex --help")
            }
        }
        func number(_ key: String, maximum: Int) throws -> Int? {
            guard let raw = options[key] else { return nil }
            guard let value = Int(raw), (1...maximum).contains(value) else {
                throw JimakuError("\(key) には1から\(maximum)までの整数を指定する．")
            }
            return value
        }
        guard options["--pcm"] != nil else { throw JimakuError("同期した音声を出力するには --pcm を指定する．") }
        limit = try number("--seconds", maximum: 86_400).map { $0 * AudioPair.rate }
        let localChannel = try number("--local-channel", maximum: 65_535)
        let peerChannel = try number("--peer-channel", maximum: 65_535)
        let mic = options["--mic"] != nil, system = options["--system"] != nil
        let a = options["--local-input"], b = options["--peer-input"]
        if options["--local-file"] != nil || options["--peer-file"] != nil {
            guard let first = options["--local-file"], let second = options["--peer-file"],
                  !mic, !system, a == nil, b == nil, localChannel == nil, peerChannel == nil else {
                throw JimakuError("ファイル入力には --local-file と --peer-file だけを組み合わせる．")
            }
            let left = URL(fileURLWithPath: first), right = URL(fileURLWithPath: second)
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileResourceIdentifierKey]
            let x = try left.resourceValues(forKeys: keys), y = try right.resourceValues(forKeys: keys)
            guard x.isRegularFile == true, y.isRegularFile == true,
                  let id = x.fileResourceIdentifier, let other = y.fileResourceIdentifier,
                  !id.isEqual(other) else { throw JimakuError("別々の音声ファイルを指定する．") }
            local = .file(left)
            peer = .file(right)
        } else {
            guard mic != (a != nil), system != (b != nil), !system || peerChannel == nil else {
                throw JimakuError("自分の入力と相手の入力を1つずつ指定する．jimaku duplex --help")
            }
            local = .device(uid: a, channel: localChannel ?? 1)
            peer = system ? .system : .device(uid: b, channel: peerChannel ?? 1)
            guard local != peer else { throw JimakuError("入力デバイスまたはチャンネルを分ける．") }
        }
    }

    @MainActor
    func open() throws -> PairedInput {
        let inputs = live ? try SpeechDevice.inputs() : []
        func resolve(_ source: Source) throws -> SpeechDevice? {
            guard case let .device(uid, channel) = source else { return nil }
            guard let device = inputs.first(where: { item in uid.map { $0 == item.uid } ?? item.isDefault }),
                  let count = device.channels, channel <= count else {
                throw JimakuError("入力デバイスまたはチャンネルが見つからない．--list-input-devices で確認する．")
            }
            return device
        }
        let x = try resolve(local), y = try resolve(peer)
        if let x, let y, x.id == y.id, case .device(_, let a) = local,
           case .device(_, let b) = peer, a == b {
            throw JimakuError("同一の入力チャンネルは両側に使用できない．")
        }
        func make(_ source: Source, _ device: SpeechDevice?) throws -> any AudioInput {
            switch source {
            case .file(let url): return try FileAudio(url: url, realtime: false, alignEnd: true)
            case .device(_, let channel):
                guard let device else { throw JimakuError("音声入力が見つからない．") }
                return try DeviceInput(device: device, channel: channel)
            case .system: return try SystemAudio()
            }
        }
        let first = try make(local, x)
        do {
            return try PairedInput(local: first, peer: make(peer, y), live: live)
        } catch {
            first.stop()
            throw error
        }
    }
}

@MainActor
final class DuplexRun {
    private let options: DuplexOptions
    private var input: PairedInput?
    private var interrupted = false

    init(_ options: DuplexOptions) { self.options = options }

    func run() async -> Int32 {
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.interrupted { exit(130) }
                self.interrupted = true
                self.input?.stop()
            }
            source.resume()
            return source
        }
        defer {
            input?.stop()
            signals.forEach { $0.cancel() }
        }
        do {
            guard isatty(STDOUT_FILENO) == 0 else {
                throw JimakuError("--pcm の標準出力はパイプまたはファイルに接続する．")
            }
            let source = try options.open()
            input = source
            let timing = try await source.read(limit: options.limit) { pair in
                try FileHandle.standardOutput.write(contentsOf: pair.pcm)
            }
            var data = try JSONEncoder().encode(timing)
            data.append(10)
            try FileHandle.standardError.write(contentsOf: data)
            return interrupted ? 130 : 0
        } catch {
            if interrupted { return 130 }
            printError(error.localizedDescription)
            return 1
        }
    }
}
