import Accelerate
import Foundation

/// Conservatively mask delayed copies between close microphones. This does not
/// estimate an identity, infer a language, or pick a winner by volume alone.
struct MicrophoneBleed {
    struct Counts: Encodable, Equatable {
        var localMuted = 0
        var peerMuted = 0
        var ambiguous = 0
        var localCorrected = 0
        var peerCorrected = 0
    }

    private static let window = 1_280
    private static let lag = 192
    private var a = [Float](repeating: 0, count: lag)
    private var b = [Float](repeating: 0, count: lag)
    private var position = 0
    private var toLocal = Leakage()
    private var toPeer = Leakage()
    private(set) var counts = Counts()

    mutating func append(_ pair: AudioPair) -> [AudioPair] {
        a.append(contentsOf: pair.local)
        b.append(contentsOf: pair.peer)
        return drain(final: false)
    }

    mutating func finish() -> [AudioPair] {
        a.append(contentsOf: repeatElement(0, count: Self.lag))
        b.append(contentsOf: repeatElement(0, count: Self.lag))
        return drain(final: true)
    }

    private enum Mask {
        case none, local(Int, Float?), peer(Int, Float?), both
    }

    /// Estimate a direct path only from several strong single-speaker matches.
    /// Forget an estimate when the path changes or has not been observed recently.
    private struct Leakage {
        private var offset = 0
        private var gain = Float(0)
        private var observations = 0
        private var last = 0

        mutating func learn(_ offset: Int, _ scale: Float, at position: Int) {
            let different = abs(self.offset - offset) > 2 || gain * scale <= 0
            // A periodic vowel may match a neighbouring pitch cycle more
            // closely than the direct path. Require a sustained change.
            if different, observations >= 3, position - last <= 4 * MicrophoneBleed.window { return }
            if position - last > AudioPair.rate * 30 || different {
                observations = 0
            }
            self.offset = offset
            last = position
            observations = min(observations + 1, 8)
            gain += (scale - gain) / Float(observations)
        }

        func continues(_ offset: Int, _ scale: Float, at position: Int) -> Bool {
            // Allow small clock and level variations for up to four windows
            // after a confirmed match. Never learn from this weaker evidence.
            observations >= 3 && position - last <= 4 * MicrophoneBleed.window &&
                abs(self.offset - offset) <= 2 && gain * scale > 0 &&
                abs(gain - scale) <= 0.4 * abs(gain)
        }

        func remove(from signal: inout [Float], using other: [Float], at position: Int) -> Bool {
            guard observations >= 3, position - last <= AudioPair.rate * 30 else { return false }
            var product: Float = 0
            var power: Float = 0
            for i in signal.indices {
                let estimate = gain * other[offset + i]
                product += signal[i] * estimate
                power += estimate * estimate
            }
            // Only subtract a component supported by the current window. In
            // particular, never insert the other voice into a quiet channel.
            guard power > Float(signal.count) * 0.000001, product > 0.65 * power else { return false }
            for i in signal.indices { signal[i] -= gain * other[offset + i] }
            return true
        }
    }

    private mutating func drain(final: Bool) -> [AudioPair] {
        var result = [AudioPair]()
        while a.count > 2 * Self.lag {
            let count = min(Self.window, a.count - 2 * Self.lag)
            if !final && count < Self.window { break }
            let range = Self.lag..<(Self.lag + count)
            var local = Array(a[range]), peer = Array(b[range])
            switch Self.mask(a, b, length: count, localPath: toLocal, peerPath: toPeer, at: position) {
            case .local(let offset, let gain):
                counts.localMuted += count
                if let gain { toLocal.learn(offset, gain, at: position) }
                local = Array(repeating: 0, count: count)
            case .peer(let offset, let gain):
                counts.peerMuted += count
                if let gain { toPeer.learn(offset, gain, at: position) }
                peer = Array(repeating: 0, count: count)
            case .both:
                counts.ambiguous += count
                local = Array(repeating: 0, count: count)
                peer = local
            case .none:
                if toLocal.remove(from: &local, using: b, at: position) { counts.localCorrected += count }
                if toPeer.remove(from: &peer, using: a, at: position) { counts.peerCorrected += count }
            }
            result.append(AudioPair(start: position, local: local, peer: peer))
            position += count
            a.removeFirst(count)
            b.removeFirst(count)
        }
        return result
    }

    private static func mask(_ local: [Float], _ peer: [Float], length: Int,
                             localPath: Leakage, peerPath: Leakage, at position: Int) -> Mask {
        // Short tails have too little evidence for a delay search.
        guard length >= 320 else { return .none }
        return local.withUnsafeBufferPointer { left in
            peer.withUnsafeBufferPointer { right in
                guard let a = left.baseAddress, let b = right.baseAddress else { return .none }
                let n = vDSP_Length(length)
                var x: Float = 0, y: Float = 0
                vDSP_svesq(a + lag, 1, &x, n)
                vDSP_svesq(b + lag, 1, &y, n)
                let lower = min(x, y)
                guard lower > Float(length) * 0.000001 else { return .none }
                let weak = (x < y ? a : b) + lag
                let strong = x < y ? b : a
                var best: Float = 0, matchedPower: Float = 0
                var bestOffset = 0, gain: Float = 0
                for offset in 0...(2 * lag) {
                    let shifted = strong + offset
                    var product: Float = 0, power: Float = 0
                    vDSP_dotpr(weak, 1, shifted, 1, &product, n)
                    vDSP_svesq(shifted, 1, &power, n)
                    guard power > 0 else { continue }
                    let similarity = product * product / (lower * power)
                    if similarity > best {
                        best = similarity
                        matchedPower = power
                        bestOffset = offset
                        gain = product / power
                    }
                }
                // Require both a strong match and at least 6 dB of separation.
                // Retain unrelated simultaneous speech even at unequal levels.
                if best >= 0.92 * 0.92, matchedPower >= 4 * lower {
                    return x < y ? .local(bestOffset, gain) : .peer(bestOffset, gain)
                }
                let path = x < y ? localPath : peerPath
                if best >= 0.80 * 0.80, matchedPower >= 2.25 * lower,
                   path.continues(bestOffset, gain, at: position) {
                    return x < y ? .local(bestOffset, nil) : .peer(bestOffset, nil)
                }
                // A nearly identical feed at similar levels cannot identify a side.
                if best >= 0.995 * 0.995 { return .both }
                return .none
            }
        }
    }
}
