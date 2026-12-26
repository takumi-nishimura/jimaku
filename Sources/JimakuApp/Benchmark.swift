import Darwin
import Foundation
import JimakuCore

enum ReplayMode: String {
    case realtime, offline
}

/// Measure the same monotonic timeline that paces file input, after model loading.
final class Benchmark {
    private struct Update: Encodable {
        let at: Double
        let caption: Caption
    }

    private struct Summary: Encodable {
        let mode: String
        let inputSamples: Int
        let submittedSamples: Int
        let unprocessedSamples: Int
        let seconds: Double
        let processCount: Int
        let cpuSeconds: Double?
        let energyJoules: Double?
        let sampledPeakBytes: UInt64?
        let synthesis: [SynthesisTiming]?
    }

    private struct Usage {
        var cpu: UInt64 = 0
        var energy: UInt64 = 0
        var footprint: UInt64 = 0

        init?(_ pids: [pid_t]) {
            for pid in pids {
                var info = rusage_info_v6()
                let code = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
                    }
                }
                guard code == 0 else { return nil }
                cpu += info.ri_user_time + info.ri_system_time
                energy += info.ri_energy_nj
                footprint += info.ri_phys_footprint
            }
        }
    }

    private let mode: ReplayMode
    private let pids: [pid_t]
    private let start: ContinuousClock.Instant
    private let initial: Usage?
    private var peak: UInt64 = 0
    private var samples = 0
    private var unprocessed = 0
    private var synthesis: [SynthesisTiming] = []
    private let encoder = JSONEncoder()

    init(mode: ReplayMode, start: ContinuousClock.Instant, children: [pid_t]) {
        self.start = start
        self.mode = mode
        pids = [getpid()] + children
        initial = Usage(pids)
    }

    private var elapsed: Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    func append(samples count: Int) {
        samples += count
        if let usage = Usage(pids) { peak = max(peak, usage.footprint) }
    }

    func skipped(_ count: Int) { unprocessed += count }
    func synthesized(_ timing: SynthesisTiming) { synthesis.append(timing) }

    func emit(_ caption: Caption) throws {
        try write(Update(at: elapsed, caption: caption))
    }

    func finish(submittedSamples: Int) throws {
        let seconds = elapsed
        let final = Usage(pids)
        var cpu: Double?
        var energy: Double?
        if let initial, let final {
            peak = max(peak, initial.footprint, final.footprint)
            var scale = mach_timebase_info_data_t()
            mach_timebase_info(&scale)
            if final.cpu >= initial.cpu {
                cpu = Double(final.cpu - initial.cpu) * Double(scale.numer) / Double(scale.denom) / 1e9
            }
            if final.energy > initial.energy {
                energy = Double(final.energy - initial.energy) / 1e9
            }
        }
        try write(Summary(
            mode: mode.rawValue, inputSamples: samples, submittedSamples: submittedSamples,
            unprocessedSamples: unprocessed,
            seconds: seconds, processCount: pids.count, cpuSeconds: cpu, energyJoules: energy,
            sampledPeakBytes: peak > 0 ? peak : nil, synthesis: synthesis.isEmpty ? nil : synthesis
        ))
    }

    private func write(_ value: some Encodable) throws {
        var data = try encoder.encode(value)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}
