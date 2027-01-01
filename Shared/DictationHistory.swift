import Foundation

public struct DictationHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let providerSummary: String
    public let audioSeconds: Double
    public let asrMs: Int
    public let cleanupMs: Int
    public let totalMs: Int
    public let rawTranscript: String
    public let finalText: String
    public let errorMessage: String?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let thoughtTokens: Int?
    public let totalTokens: Int?
    public let estimatedCostCNY: Double?
    public let estimatedCostUSD: Double?
    public let micStartupMs: Int?
    public let firstPartialMs: Int?
    public let postStopMs: Int?
    public let residentMemoryMB: Double?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        providerSummary: String,
        audioSeconds: Double,
        asrMs: Int,
        cleanupMs: Int,
        totalMs: Int,
        rawTranscript: String,
        finalText: String,
        errorMessage: String? = nil,
        usage: TokenUsage? = nil,
        cost: CostEstimate? = nil,
        telemetry: DictationTelemetry? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.providerSummary = providerSummary
        self.audioSeconds = audioSeconds
        self.asrMs = asrMs
        self.cleanupMs = cleanupMs
        self.totalMs = totalMs
        self.rawTranscript = rawTranscript
        self.finalText = finalText
        self.errorMessage = errorMessage
        self.inputTokens = usage?.inputTokens
        self.outputTokens = usage?.outputTokens
        self.thoughtTokens = usage?.thoughtTokens
        self.totalTokens = usage?.totalTokens
        self.estimatedCostCNY = cost?.cny
        self.estimatedCostUSD = cost?.usd
        self.micStartupMs = telemetry?.micStartupMs
        self.firstPartialMs = telemetry?.firstPartialMs
        self.postStopMs = telemetry?.postStopMs
        self.residentMemoryMB = telemetry?.residentMemoryMB
    }

    public var resolvedCost: CostEstimate {
        if let err = errorMessage, !err.isEmpty {
            return .zero
        }
        if estimatedCostCNY != nil || estimatedCostUSD != nil {
            return CostEstimate(cny: estimatedCostCNY ?? 0, usd: estimatedCostUSD ?? 0)
        }
        return ModelPricingEstimator.estimateForLegacyEntry(self)
    }
}

/// Persistent cumulative usage counters that survive beyond the 25-entry rolling detail log until explicitly cleared.
public struct CumulativeUsageTotals: Codable, Equatable, Sendable {
    public var recordCount: Int
    public var successCount: Int
    public var totalAudioSeconds: Double
    public var totalTokens: Int
    public var totalCostCNY: Double
    public var totalCostUSD: Double

    public static let zero = CumulativeUsageTotals(
        recordCount: 0,
        successCount: 0,
        totalAudioSeconds: 0,
        totalTokens: 0,
        totalCostCNY: 0,
        totalCostUSD: 0
    )

    public var totalCost: CostEstimate {
        CostEstimate(cny: totalCostCNY, usd: totalCostUSD)
    }

    public mutating func accumulate(_ entry: DictationHistoryEntry) {
        recordCount += 1
        if entry.errorMessage == nil || entry.errorMessage?.isEmpty == true {
            successCount += 1
            totalAudioSeconds += max(0, entry.audioSeconds)
            totalTokens += max(0, entry.totalTokens ?? 0)
            let cost = entry.resolvedCost
            totalCostCNY += cost.cny
            totalCostUSD += cost.usd
        }
    }
}

/// Serialized non-blocking history & usage persistence backed by the App Group container.
/// Writes execute asynchronously off the main thread on a serial `.utility` queue while reads synchronize cleanly
/// against that same FIFO queue so tests and UI refreshes observe every previously enqueued write deterministically.
public final class DictationHistoryStore: @unchecked Sendable {
    public static let shared = DictationHistoryStore()

    private static let storageKey = "voket.history.v1"
    private static let totalsKey = "voket.usage.totals.v1"
    private let maxItems = 25
    private let defaults: UserDefaults
    private let ioQueue = DispatchQueue(label: "dev.voket.history.io", qos: .utility)

    public init(defaults: UserDefaults? = UserDefaults(suiteName: VoketConfigStore.appGroupID)) {
        self.defaults = defaults ?? .standard
    }

    public func loadEntries() -> [DictationHistoryEntry] {
        ioQueue.sync { loadEntriesLocked() }
    }

    public func loadTotals() -> CumulativeUsageTotals {
        ioQueue.sync { loadTotalsLocked() }
    }

    public func append(_ entry: DictationHistoryEntry) {
        ioQueue.async {
            var totals = self.loadTotalsLocked()
            totals.accumulate(entry)
            if let totalsData = try? JSONEncoder().encode(totals) {
                self.defaults.set(totalsData, forKey: Self.totalsKey)
            }

            var entries = self.loadEntriesLocked()
            entries.insert(entry, at: 0)
            if entries.count > self.maxItems {
                entries = Array(entries.prefix(self.maxItems))
            }
            if let data = try? JSONEncoder().encode(entries) {
                self.defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    public func clear() {
        ioQueue.sync {
            defaults.removeObject(forKey: Self.storageKey)
            defaults.removeObject(forKey: Self.totalsKey)
        }
        FailedDictationVault.shared.clear()
    }

    // MARK: - Queue-Confined Helpers

    private func loadEntriesLocked() -> [DictationHistoryEntry] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let entries = try? JSONDecoder().decode([DictationHistoryEntry].self, from: data)
        else {
            return []
        }
        return entries
    }

    private func loadTotalsLocked() -> CumulativeUsageTotals {
        if let data = defaults.data(forKey: Self.totalsKey),
           let decoded = try? JSONDecoder().decode(CumulativeUsageTotals.self, from: data) {
            return decoded
        }
        let entries = loadEntriesLocked()
        guard !entries.isEmpty else { return .zero }
        var seeded = CumulativeUsageTotals.zero
        for entry in entries {
            seeded.accumulate(entry)
        }
        if let data = try? JSONEncoder().encode(seeded) {
            defaults.set(data, forKey: Self.totalsKey)
        }
        return seeded
    }
}
