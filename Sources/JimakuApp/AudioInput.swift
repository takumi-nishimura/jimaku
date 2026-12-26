import AVFoundation
import CoreAudio
import Foundation
import os

struct JimakuError: LocalizedError {
    let message: String
    let failureReason: String?
    init(_ message: String, failureReason: String? = nil) {
        self.message = message
        self.failureReason = failureReason
    }
    var errorDescription: String? { message }
}

struct AudioPacket: Sendable {
    let samples: [Float]
    var missingSeconds: Double? = nil
    var startSeconds: Double? = nil
}

/// Callback sizes differ between devices. Limit paired live input by time,
/// independently of how many callbacks deliver the same amount of audio.
final class CaptureBacklog: Sendable {
    static let limit = 5 * AudioPair.rate
    private struct State {
        var queued = 0
        var peak = 0
        var overrun = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var peak: Int { state.withLock { $0.peak } }

    func enqueue(_ count: Int) throws {
        let accepted = state.withLock { value in
            guard !value.overrun, count > 0, count <= Self.limit - value.queued else {
                value.overrun = true
                return false
            }
            value.queued += count
            value.peak = max(value.peak, value.queued)
            return true
        }
        guard accepted else { throw Self.failure }
    }

    func dequeue(_ count: Int) throws {
        // Stop on the first read after overflow. Draining buffered packets
        // could otherwise conceal the loss when a duration limit is reached.
        let valid = state.withLock { value in
            guard !value.overrun, count > 0, count <= value.queued else { return false }
            value.queued -= count
            return true
        }
        guard valid else { throw Self.failure }
    }

    private static var failure: JimakuError {
        JimakuError("双方向通訳で未処理の音声が5秒分の上限を超えた．")
    }
}

final class CaptureClock {
    private var expected: Double?
    private var inputFrames: Int64 = 0
    private var outputFrames: Int64 = 0

    func packet(_ samples: [Float], hostTime: UInt64?, frames: Int, rate: Double) -> AudioPacket {
        // Converters can retain part of a buffer for the next call. Advance both
        // counters even when no samples were returned by this call.
        let pending = Double(inputFrames) / rate - Double(outputFrames) / 16_000
        inputFrames += Int64(frames)
        outputFrames += Int64(samples.count)
        guard let hostTime else {
            expected = nil
            return AudioPacket(samples: samples)
        }
        let now = Double(AudioConvertHostTimeToNanos(hostTime)) / 1_000_000_000
        let gap = expected.map { now - $0 }
        expected = now + Double(frames) / rate
        return AudioPacket(samples: samples, missingSeconds: gap.flatMap { $0 >= 0.25 ? $0 : nil },
                           startSeconds: now - pending)
    }
}

@MainActor
protocol AudioInput: AnyObject {
    var samples: AsyncThrowingStream<AudioPacket, Error> { get }
    var backlog: CaptureBacklog? { get }
    func stop()
}

extension AudioInput {
    var backlog: CaptureBacklog? { nil }

    var pairedPackets: AsyncThrowingMapSequence<AsyncThrowingStream<AudioPacket, Error>, AudioPacket> {
        let backlog = backlog
        return samples.map { packet in
            try backlog?.dequeue(packet.samples.count)
            return packet
        }
    }
}

@MainActor
final class SystemAudio: AudioInput {
    let samples: AsyncThrowingStream<AudioPacket, Error>
    let backlog: CaptureBacklog?
    private let sink: AsyncThrowingStream<AudioPacket, Error>.Continuation
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var started = false

    init(excludePlayback: Bool = false, onlyProcess: AudioObjectID? = nil, duplex: Bool = false) throws {
        backlog = duplex ? CaptureBacklog() : nil
        (samples, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(duplex ? CaptureBacklog.limit : 128))
        do {
            try start(excludePlayback: excludePlayback, onlyProcess: onlyProcess)
        } catch {
            stop()
            throw error
        }
    }

    private func start(excludePlayback: Bool, onlyProcess: AudioObjectID?) throws {
        let description: CATapDescription
        if let process = onlyProcess {
            description = CATapDescription(monoMixdownOfProcesses: [process])
        } else {
            let excluded = excludePlayback ? [try SpeechDevice.ownProcess()] : []
            description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        }
        description.name = "jimaku"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "再生音声の取得準備")

        // Start the input device even if playback has not started yet.
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "jimaku Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "音声入力の作成")
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "音声形式の取得")
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame == 1 else {
            throw JimakuError("再生音声の形式を読み取れなかった．")
        }
        let rate = format.mSampleRate
        let resampler = try MonoResampler(rate: rate)
        let clock = CaptureClock()
        let queue = DispatchQueue(label: "jimaku.audio-tap")
        let continuation = sink
        let backlog = backlog
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, queue) { _, input, inputTime, _, _ in
            guard input.pointee.mNumberBuffers > 0 else { return }
            let buffer = input.pointee.mBuffers
            guard let bytes = buffer.mData, buffer.mDataByteSize > 0 else { return }
            do {
                let pcm = UnsafeBufferPointer(
                    start: bytes.assumingMemoryBound(to: Float.self),
                    count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
                )
                let converted = try resampler.convert(pcm)
                let stamp = inputTime.pointee
                let packet = clock.packet(
                    converted, hostTime: stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : nil,
                    frames: pcm.count, rate: rate
                )
                guard !converted.isEmpty else { return }
                try backlog?.enqueue(converted.count)
                if case .dropped = continuation.yield(packet) {
                    continuation.finish(throwing: JimakuError("再生音声の入力バッファが上限に達した．"))
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }, "音声コールバックの登録")
        guard let ioProc else { throw JimakuError("音声コールバックを登録できなかった．") }
        try check(AudioDeviceStart(device, ioProc), "再生音声の取得開始")
        started = true
    }

    func stop() {
        if let ioProc {
            if started { AudioDeviceStop(device, ioProc) }
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }
        started = false
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
        sink.finish()
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw JimakuError("\(operation)に失敗した（OSStatus \(status)）．システム設定のシステムオーディオ収録の許可を確認する．")
        }
    }
}

final class MonoResampler {
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    private let converter: AVAudioConverter?

    init(rate: Double) throws {
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw JimakuError("音声のサンプルレートを読み取れなかった．")
        }
        self.source = source
        self.target = target
        if source == target {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: source, to: target) else {
                throw JimakuError("音声のリサンプラーを作成できなかった．")
            }
            self.converter = converter
        }
    }

    func convert(_ samples: UnsafeBufferPointer<Float>, final: Bool = false) throws -> [Float] {
        guard let converter, let address = samples.baseAddress else { return Array(samples) }
        let frameCount = AVAudioFrameCount(samples.count)
        let capacity = AVAudioFrameCount(ceil(Double(frameCount) * target.sampleRate / source.sampleRate)) + 64
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frameCount),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity),
              let channel = input.floatChannelData?[0] else {
            throw JimakuError("変換用の音声バッファを作成できなかった．")
        }
        input.frameLength = frameCount
        channel.update(from: address, count: samples.count)
        var suppliedInput = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, disposition in
            if suppliedInput {
                disposition.pointee = final ? .endOfStream : .noDataNow
                return nil
            }
            suppliedInput = true
            disposition.pointee = .haveData
            return input
        }
        if status == .error {
            throw error ?? JimakuError("音声のリサンプルに失敗した．")
        }
        guard let resampled = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: resampled, count: Int(output.frameLength)))
    }
}

@MainActor
final class FileAudio: AudioInput {
    let started: ContinuousClock.Instant
    let samples: AsyncThrowingStream<AudioPacket, Error>
    private let sink: AsyncThrowingStream<AudioPacket, Error>.Continuation
    private var playback: Task<Void, Never>?

    init(url: URL, realtime: Bool = true, alignEnd: Bool = false) throws {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount >= 1, format.sampleRate > 0 else {
            throw JimakuError("ファイルの音声形式を読み取れなかった．")
        }
        let resampler = try MonoResampler(rate: format.sampleRate)
        (samples, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(4))
        let continuation = sink
        let start = ContinuousClock.now
        started = start
        playback = Task.detached {
            let size = AVAudioFrameCount(format.sampleRate * 0.08)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size) else {
                continuation.finish(throwing: JimakuError("ファイル再生用のバッファを作成できなかった．"))
                return
            }
            do {
                let clock = ContinuousClock()
                var position = 0
                while !Task.isCancelled, file.framePosition < file.length {
                    try file.read(into: buffer)
                    let count = Int(buffer.frameLength)
                    guard count > 0, let channels = buffer.floatChannelData else { break }
                    var mono = [Float](repeating: 0, count: count)
                    for channel in 0..<Int(format.channelCount) {
                        for index in 0..<count {
                            mono[index] += channels[channel][index] / Float(format.channelCount)
                        }
                    }
                    if realtime {
                        try await clock.sleep(until: start.advanced(by: .seconds(Double(file.framePosition) / format.sampleRate)))
                    }
                    let final = alignEnd && file.framePosition == file.length
                    var pcm = try mono.withUnsafeBufferPointer { try resampler.convert($0, final: final) }
                    if final {
                        let remaining = Int((Double(file.length) * 16_000 / format.sampleRate).rounded()) - position
                        if pcm.count > remaining { pcm.removeLast(pcm.count - max(remaining, 0)) }
                    }
                    guard !pcm.isEmpty else { continue }
                    let packet = AudioPacket(samples: pcm, startSeconds: Double(position) / 16_000)
                    position += pcm.count
                    while !Task.isCancelled {
                        switch continuation.yield(packet) {
                        case .enqueued: break
                        case .terminated: return
                        case .dropped:
                            guard !realtime else { throw JimakuError("ファイル入力の処理が追いつかなかった．") }
                            try await Task.sleep(for: .milliseconds(5))
                            continue
                        @unknown default: return
                        }
                        break
                    }
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func stop() {
        playback?.cancel()
        playback = nil
        sink.finish()
    }
}

@MainActor
final class MicrophoneAudio: AudioInput {
    let samples: AsyncThrowingStream<AudioPacket, Error>
    private let sink: AsyncThrowingStream<AudioPacket, Error>.Continuation
    private let engine = AVAudioEngine()
    private var tapInstalled = false

    init() throws {
        (samples, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(128))
        do {
            try start()
        } catch {
            stop()
            throw error
        }
    }

    private func start() throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            throw JimakuError("マイクの使用が許可されていない．macOS システム設定 → プライバシーとセキュリティ → マイク で許可する．")
        }

        let inputNode = engine.inputNode
        let hardwareFormat = inputNode.inputFormat(forBus: 0)
        guard hardwareFormat.channelCount >= 1,
              hardwareFormat.sampleRate > 0,
              hardwareFormat.sampleRate.isFinite else {
            throw JimakuError("マイク入力が利用できない．接続や入力設定を確認する．")
        }

        let tapFormat: AVAudioFormat
        if hardwareFormat.commonFormat == .pcmFormatFloat32 && !hardwareFormat.isInterleaved {
            tapFormat = hardwareFormat
        } else if let layout = hardwareFormat.channelLayout {
            tapFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: hardwareFormat.sampleRate,
                interleaved: false,
                channelLayout: layout
            )
        } else if let standard = AVAudioFormat(
            standardFormatWithSampleRate: hardwareFormat.sampleRate,
            channels: hardwareFormat.channelCount
        ) {
            tapFormat = standard
        } else {
            throw JimakuError("マイクの音声形式を読み取れなかった．")
        }

        let rate = tapFormat.sampleRate
        let resampler = try MonoResampler(rate: rate)
        let clock = CaptureClock()
        let continuation = sink

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { buffer, time in
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            guard frameCount > 0, channelCount > 0, let channels = buffer.floatChannelData else {
                return
            }
            do {
                let converted: [Float]
                if channelCount == 1 {
                    let pcm = UnsafeBufferPointer(start: channels[0], count: frameCount)
                    converted = try resampler.convert(pcm)
                } else {
                    var mono = [Float](repeating: 0, count: frameCount)
                    let scale = 1.0 / Float(channelCount)
                    for channel in 0..<channelCount {
                        let source = channels[channel]
                        for index in 0..<frameCount {
                            mono[index] += source[index] * scale
                        }
                    }
                    converted = try mono.withUnsafeBufferPointer { try resampler.convert($0) }
                }
                let packet = clock.packet(
                    converted, hostTime: time.isHostTimeValid ? time.hostTime : nil,
                    frames: frameCount, rate: rate
                )
                if !converted.isEmpty, case .dropped = continuation.yield(packet) {
                    continuation.finish(throwing: JimakuError("マイク音声の入力バッファが上限に達した．"))
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }
        tapInstalled = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw JimakuError("マイク音声の取得開始に失敗した（\(error.localizedDescription)）．")
        }
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        sink.finish()
    }
}
