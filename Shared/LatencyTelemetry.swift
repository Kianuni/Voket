import Darwin
import Foundation

extension ContinuousClock.Instant {
    /// Milliseconds since this instant, rounded consistently across streaming and HTTP.
    var elapsedMilliseconds: Int {
        let parts = duration(to: .now).components
        let milliseconds = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        return max(0, Int(milliseconds.rounded()))
    }
}

/// Segmented end-to-end latency and Jetsam memory telemetry captured automatically on every dictation.
public struct DictationTelemetry: Codable, Equatable, Sendable {
    /// Tap/press down -> WebKit `getUserMedia` + `AudioWorklet` streaming active (`ms`).
    public let micStartupMs: Int?
    /// Mic active -> first non-empty streaming token received (`ms`, realtime streaming only).
    public let firstPartialMs: Int?
    /// User finger release / stop tap (including post-roll, worklet flush, network finalize, and Speak-to-Edit) -> text ready (`ms`).
    public let postStopMs: Int?
    /// Current process physical footprint (`task_vm_info.phys_footprint`, dirty + compressed MB tracked by iOS Jetsam).
    public let residentMemoryMB: Double?

    public init(
        micStartupMs: Int? = nil,
        firstPartialMs: Int? = nil,
        postStopMs: Int? = nil,
        residentMemoryMB: Double? = ProcessMemorySampler.currentPhysicalFootprintMB()
    ) {
        self.micStartupMs = micStartupMs
        self.firstPartialMs = firstPartialMs
        self.postStopMs = postStopMs
        self.residentMemoryMB = residentMemoryMB
    }
}

/// Samples the exact Mach `phys_footprint` metric used by iOS Jetsam to enforce keyboard extension memory limits.
public enum ProcessMemorySampler {
    public static func currentPhysicalFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS, info.phys_footprint > 0 else {
            return nil
        }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}

/// Aggregates reproducible P50 / P90 release-to-text latency and peak physical memory across saved history entries.
public struct LatencyBenchmarkSummary: Equatable, Sendable {
    public let sampleCount: Int
    public let p50PostStopMs: Int
    public let p90PostStopMs: Int
    public let p50MicStartupMs: Int?
    public let peakMemoryMB: Double?

    public static func summarize(entries: [DictationHistoryEntry]) -> LatencyBenchmarkSummary? {
        let valid = entries.filter { $0.errorMessage == nil || $0.errorMessage?.isEmpty == true }
        let postStops = valid.compactMap { entry -> Int? in
            let ms = entry.postStopMs ?? entry.totalMs
            return ms > 0 ? ms : nil
        }.sorted()
        guard !postStops.isEmpty else {
            return nil
        }

        let micStarts = valid.compactMap { $0.micStartupMs }.filter { $0 > 0 }.sorted()
        let memories = valid.compactMap { $0.residentMemoryMB }.filter { $0 > 0 }

        return LatencyBenchmarkSummary(
            sampleCount: postStops.count,
            p50PostStopMs: percentile(postStops, quantile: 0.50),
            p90PostStopMs: percentile(postStops, quantile: 0.90),
            p50MicStartupMs: micStarts.isEmpty ? nil : percentile(micStarts, quantile: 0.50),
            peakMemoryMB: memories.max()
        )
    }

    public static func percentile(_ sorted: [Int], quantile: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let clamped = min(1.0, max(0.0, quantile))
        let rank = Int(ceil(Double(sorted.count) * clamped)) - 1
        let idx = min(sorted.count - 1, max(0, rank))
        return sorted[idx]
    }
}
