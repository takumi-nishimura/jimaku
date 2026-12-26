import AVFoundation
import CoreAudio
import Foundation

/// A channel of a particular input device. A disappearing device must never
/// cause a switch to the system default microphone.
@MainActor
final class DeviceInput: AudioInput {
    let samples: AsyncThrowingStream<AudioPacket, Error>
    let backlog: CaptureBacklog? = CaptureBacklog()
    private let sink: AsyncThrowingStream<AudioPacket, Error>.Continuation
    private let device: AudioObjectID
    private var ioProc: AudioDeviceIOProcID?
    private var started = false

    init(device: SpeechDevice, channel: Int) throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard status != .denied && status != .restricted else {
            throw JimakuError("マイクの使用が許可されていない．macOSのプライバシー設定を確認する．")
        }
        self.device = device.id
        (samples, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(CaptureBacklog.limit))
        do {
            try start(channel: channel)
        } catch {
            stop()
            throw error
        }
    }

    private func start(channel: Int) throws {
        let formats = try SpeechDevice.inputFormats(device)
        guard let rate = formats.first?.mSampleRate, rate.isFinite, rate > 0,
              formats.allSatisfy({
                  $0.mSampleRate == rate && $0.mFormatID == kAudioFormatLinearPCM &&
                  $0.mFormatFlags & kAudioFormatFlagIsFloat != 0 && $0.mBitsPerChannel == 32
              }), channel >= 1, channel <= formats.reduce(0, { $0 + Int($1.mChannelsPerFrame) }) else {
            throw JimakuError("指定した入力チャンネルまたは音声形式を利用できない．")
        }
        let clock = CaptureClock()
        let resampler = try MonoResampler(rate: rate)
        let continuation = sink
        let backlog = backlog
        let queue = DispatchQueue(label: "jimaku.device-input.\(device).\(channel)")
        let status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, queue) { _, input, inputTime, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            var index = channel - 1
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                if index >= channels {
                    index -= channels
                    continue
                }
                guard let data = buffer.mData, buffer.mDataByteSize > 0 else { return }
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                let source = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count)
                let frames = count / channels
                do {
                    let mono: [Float]
                    if channels == 1 {
                        mono = try resampler.convert(source)
                    } else {
                        let channel = (0..<frames).map { source[$0 * channels + index] }
                        mono = try channel.withUnsafeBufferPointer { try resampler.convert($0) }
                    }
                    let stamp = inputTime.pointee
                    let packet = clock.packet(
                        mono, hostTime: stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : nil,
                        frames: frames, rate: rate
                    )
                    guard !mono.isEmpty else { return }
                    try backlog?.enqueue(mono.count)
                    if case .dropped = continuation.yield(packet) {
                        continuation.finish(throwing: JimakuError("指定した音声入力の処理が追いつかなかった．"))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
                return
            }
            continuation.finish(throwing: JimakuError("指定した入力チャンネルが見つからなくなった．"))
        }
        guard status == noErr, let ioProc else {
            throw JimakuError("入力デバイスの登録に失敗した（OSStatus \(status)）．")
        }
        let result = AudioDeviceStart(device, ioProc)
        guard result == noErr else {
            throw JimakuError("入力デバイスを開始できなかった（OSStatus \(result)）．")
        }
        started = true
    }

    func stop() {
        if let ioProc {
            if started { AudioDeviceStop(device, ioProc) }
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }
        started = false
        sink.finish()
    }
}
