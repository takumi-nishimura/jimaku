import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import JimakuCore

struct SpeechDevice: Encodable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let isDefault: Bool
    let running: Bool
    var channels: Int?

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func value(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private static func label(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr,
              let result else { return nil }
        return result.takeRetainedValue() as String
    }

    static func outputs() throws -> [Self] {
        try devices(input: false)
    }

    static func inputs() throws -> [Self] {
        try devices(input: true)
    }

    private static func devices(input: Bool) throws -> [Self] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devices = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else {
            throw JimakuError("音声デバイスの一覧を取得できなかった．")
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !ids.isEmpty else { return [] }
        guard AudioObjectGetPropertyData(system, &devices, 0, nil, &size, &ids) == noErr else {
            throw JimakuError("音声デバイスの一覧が変わった．もう一度確認する．")
        }
        let current = value(system, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams)
            streams.mScope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
            var length: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &length) == noErr, length > 0,
                  let uid = label(id, kAudioDevicePropertyDeviceUID), let name = label(id, kAudioObjectPropertyName)
            else { return nil }
            let channels = input ? try? inputFormats(id).reduce(0) { $0 + Int($1.mChannelsPerFrame) } : nil
            return Self(id: id, uid: uid, name: name, isDefault: current == id,
                        running: value(id, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0,
                        channels: channels)
        }
    }

    static func inputFormats(_ id: AudioObjectID) throws -> [AudioStreamBasicDescription] {
        var streams = address(kAudioDevicePropertyStreams)
        streams.mScope = kAudioDevicePropertyScopeInput
        var size: UInt32 = 0
        let error = JimakuError("入力デバイスの音声形式を取得できなかった．")
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0 else { throw error }
        var ids = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(id, &streams, 0, nil, &size, &ids) == noErr else { throw error }
        return try ids.map { stream in
            var property = address(kAudioStreamPropertyVirtualFormat)
            var format = AudioStreamBasicDescription()
            var length = UInt32(MemoryLayout.size(ofValue: format))
            guard AudioObjectGetPropertyData(stream, &property, 0, nil, &length, &format) == noErr else { throw error }
            return format
        }
    }

    static func ownProcess() throws -> AudioObjectID {
        guard let process = processID(for: getpid()) else {
            throw JimakuError("合成音声をシステム音声の取得対象から除外できなかった．")
        }
        return process
    }

    static func processID(for id: pid_t) -> AudioObjectID? {
        var pid = id
        var process = AudioObjectID(kAudioObjectUnknown)
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout.size(ofValue: process))
        let result = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &property, UInt32(MemoryLayout.size(ofValue: pid)),
            &pid, &size, &process
        )
        guard result == noErr, process != kAudioObjectUnknown else { return nil }
        return process
    }
}

@MainActor
final class SpeechPlayback {
    private let engine = AVAudioEngine()
    private var players: [Int: AVAudioPlayerNode] = [:]
    private let device: SpeechDevice
    private var generation = 0
    private var pending = 0

    init(uid: String?) throws {
        guard let selected = try SpeechDevice.outputs().first(where: { item in
            uid.map { $0 == item.uid } ?? item.isDefault
        }) else { throw JimakuError("音声出力先が見つからない．--list-output-devices でUIDを確認する．") }
        device = selected
        guard let unit = engine.outputNode.audioUnit else { throw JimakuError("音声出力を開けなかった．") }
        var id = device.id
        let code = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                        0, &id, UInt32(MemoryLayout.size(ofValue: id)))
        guard code == noErr else { throw JimakuError("指定した音声出力先を開けなかった．") }
        for rate in [24_000, 48_000] {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            players[rate] = player
        }
        engine.prepare()
        try engine.start()
        try validateRoute()
    }

    private func validateRoute() throws {
        var current = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: current))
        guard engine.isRunning, let unit = engine.outputNode.audioUnit,
              AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &current, &size) == noErr, current == device.id else {
            cancel()
            throw JimakuError("音声出力先が変わったため読み上げを停止した．")
        }
    }

    func play(_ data: Data, rate: Int) throws {
        try validateRoute()
        let frames = AVAudioFrameCount(data.count / 2)
        guard let player = players[rate], let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let output = buffer.floatChannelData?[0] else { throw JimakuError("再生用の音声を準備できなかった．") }
        buffer.frameLength = frames
        data.withUnsafeBytes { bytes in
            for i in 0..<Int(frames) {
                output[i] = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
            }
        }
        let ticket = generation
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, ticket == self.generation else { return }
                self.pending -= 1
            }
        }
        if !player.isPlaying { player.play() }
    }

    func finish(seconds: Double) async throws {
        let ticket = generation
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds + 5))
        while ticket == generation && pending > 0 {
            try validateRoute()
            guard ContinuousClock.now < deadline else {
                cancel()
                throw JimakuError("音声の再生完了を確認できなかった．")
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func cancel() {
        generation += 1
        pending = 0
        for player in players.values { player.stop() }
    }

    func stop() {
        cancel()
        engine.stop()
    }
}

enum SpeechWAV {
    /// Mono, 16-bit little-endian PCM, at the original synthesis sample rate.
    static func encode(_ pcm: Data, rate: Int) -> Data {
        var data = Data()
        func field(_ value: Int, bytes: Int = 4) {
            for byte in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * byte))) }
        }
        data.append(contentsOf: "RIFF".utf8)
        field(36 + pcm.count)
        data.append(contentsOf: "WAVEfmt ".utf8)
        field(16)
        field(1, bytes: 2)
        field(1, bytes: 2)
        field(rate)
        field(rate * 2)
        field(2, bytes: 2)
        field(16, bytes: 2)
        data.append(contentsOf: "data".utf8)
        field(pcm.count)
        data.append(pcm)
        return data
    }
}
