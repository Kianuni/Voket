import Foundation

/// Multi-currency API cost estimate kept strictly in each provider's native billing currency (CNY ¥ / USD $).
public struct CostEstimate: Codable, Equatable, Sendable {
    public let cny: Double
    public let usd: Double

    public static let zero = CostEstimate(cny: 0, usd: 0)

    public init(cny: Double = 0, usd: Double = 0) {
        self.cny = max(0, cny)
        self.usd = max(0, usd)
    }

    public var isZero: Bool {
        cny < 1e-9 && usd < 1e-9
    }

    public static func + (lhs: CostEstimate, rhs: CostEstimate) -> CostEstimate {
        CostEstimate(cny: lhs.cny + rhs.cny, usd: lhs.usd + rhs.usd)
    }

    public static func formatSingle(symbol: String, amount: Double) -> String {
        if amount < 1e-9 {
            return "\(symbol)0.00"
        }
        if amount < 0.0001 {
            return "< \(symbol)0.0001"
        }
        if amount < 0.01 {
            return String(format: "%@%.4f", symbol, amount)
        }
        if amount < 1.0 {
            return String(format: "%@%.3f", symbol, amount)
        }
        return String(format: "%@%.2f", symbol, amount)
    }

    /// Formats native currency cost (e.g. `¥0.0034`, `$0.0012`, `¥0.0034 + $0.0012`, or `免费`).
    public func formatted(zeroLabel: String = "¥0.00", prefix: String = "") -> String {
        let hasCNY = cny >= 1e-9
        let hasUSD = usd >= 1e-9
        switch (hasCNY, hasUSD) {
        case (false, false):
            return zeroLabel
        case (true, false):
            return "\(prefix)\(Self.formatSingle(symbol: "¥", amount: cny))"
        case (false, true):
            return "\(prefix)\(Self.formatSingle(symbol: "$", amount: usd))"
        case (true, true):
            let cnyStr = Self.formatSingle(symbol: "¥", amount: cny)
            let usdStr = Self.formatSingle(symbol: "$", amount: usd)
            return "\(prefix)\(cnyStr) + \(usdStr)"
        }
    }
}

/// Official list-price estimator (as of Jan 2027) covering per-second audio models and per-1M-token text/multimodal models.
public enum ModelPricingEstimator {
    private static let oneMillion = 1_000_000.0

    public static func estimate(
        asrProvider: CloudProviderKind,
        asrBaseURL: String,
        asrModel: String,
        audioSeconds: Double,
        asrUsage: TokenUsage?,
        outputCharCount: Int,
        cleanupProvider: CloudProviderKind?,
        cleanupBaseURL: String?,
        cleanupModel: String?,
        cleanupUsage: TokenUsage?
    ) -> CostEstimate {
        let asrCost = estimateStage(
            provider: asrProvider,
            baseURL: asrBaseURL,
            model: asrModel,
            audioSeconds: audioSeconds,
            usage: asrUsage,
            outputCharCount: outputCharCount
        )
        let cleanupCost: CostEstimate
        if let cleanupProvider,
           let cleanupModel,
           !cleanupModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let cleanupUsage,
           cleanupUsage.totalTokens > 0 {
            cleanupCost = estimateStage(
                provider: cleanupProvider,
                baseURL: cleanupBaseURL ?? "",
                model: cleanupModel,
                audioSeconds: 0,
                usage: cleanupUsage,
                outputCharCount: outputCharCount
            )
        } else {
            cleanupCost = .zero
        }
        return asrCost + cleanupCost
    }

    public static func estimateStage(
        provider: CloudProviderKind,
        baseURL: String,
        model: String,
        audioSeconds: Double,
        usage: TokenUsage?,
        outputCharCount: Int
    ) -> CostEstimate {
        let lowerModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerURL = baseURL.lowercased()
        let inTok = Double(usage?.inputTokens ?? 0)
        let outTok = Double((usage?.outputTokens ?? 0) + (usage?.thoughtTokens ?? 0))

        switch provider {
        case .dashscope:
            let isIntl = lowerURL.contains("dashscope-intl")
                || lowerURL.contains("ap-southeast-1")
                || lowerURL.contains("us-east-1")
                || lowerURL.contains("eu-central-1")
            if lowerModel.contains("qwen-audio-4-asr-streaming") {
                // Official DashScope billing: rounded to whole seconds (Beijing ¥0.00025/s, Intl ¥0.000365/s)
                let billedSec = audioSeconds > 0 ? max(1.0, audioSeconds.rounded()) : 0
                return CostEstimate(cny: billedSec * (isIntl ? 0.000365 : 0.00025))
            }
            if lowerModel.contains("qwen3-asr-flash-realtime") {
                let billedSec = audioSeconds > 0 ? max(1.0, audioSeconds.rounded()) : 0
                return CostEstimate(cny: billedSec * (isIntl ? 0.00066 : 0.00033))
            }
            if lowerModel.contains("-asr") {
                let billedSec = max(0, audioSeconds)
                return CostEstimate(cny: billedSec * (isIntl ? 0.000219 : 0.00020))
            }
            if lowerModel.contains("qwen-flash") || lowerModel.contains("qwen-turbo") {
                return CostEstimate(cny: (inTok * 0.15 + outTok * 1.50) / oneMillion)
            }
            if lowerModel.contains("omni") || lowerModel.contains("qwen3.8-flash") {
                return CostEstimate(cny: (inTok * 0.80 + outTok * 2.70) / oneMillion)
            }
            if lowerModel.contains("qwen-plus") {
                return CostEstimate(cny: (inTok * 0.80 + outTok * 2.00) / oneMillion)
            }
            return CostEstimate(cny: (inTok * 0.80 + outTok * 2.00) / oneMillion)

        case .gemini:
            // Gemini Live / Transcribe fallback when WebSocket returns no usage metadata: ~25 audio tok/s + ~2 tok/char
            let effectiveIn = inTok > 0 ? inTok : max(0, audioSeconds) * 25.0
            let effectiveOut = outTok > 0 ? outTok : Double(max(0, outputCharCount)) * 2.0

            if lowerModel.contains("transcribe-live-1") {
                return CostEstimate(usd: (effectiveIn * 2.50 + effectiveOut * 15.00) / oneMillion)
            }
            if lowerModel.contains("transcribe-live") {
                return CostEstimate(usd: (effectiveIn * 3.50 + effectiveOut * 21.00) / oneMillion)
            }
            if lowerModel.contains("transcribe") {
                return CostEstimate(usd: (effectiveIn * 1.25 + effectiveOut * 7.50) / oneMillion)
            }
            if lowerModel.contains("flash-lite") {
                return CostEstimate(usd: (effectiveIn * 0.30 + effectiveOut * 2.50) / oneMillion)
            }
            if lowerModel.contains("helium") || lowerModel.contains("3.6-flash") {
                return CostEstimate(usd: (effectiveIn * 1.50 + effectiveOut * 7.50) / oneMillion)
            }
            if lowerModel.contains("3.8-flash") {
                return CostEstimate(usd: (effectiveIn * 0.75 + effectiveOut * 3.75) / oneMillion)
            }
            return CostEstimate(usd: (effectiveIn * 0.30 + effectiveOut * 2.50) / oneMillion)

        case .openAICompatible:
            // SiliconFlow (CNY)
            if lowerURL.contains("siliconflow") || lowerModel.contains("sensevoice") || lowerModel.contains("telespeech") {
                if lowerModel.contains("sensevoice") || lowerModel.contains("telespeech") || lowerModel.contains("qwen2.5-7b") {
                    return .zero
                }
                if lowerModel.contains("qwen2.5-32b") {
                    return CostEstimate(cny: (inTok * 1.26 + outTok * 1.26) / oneMillion)
                }
                return CostEstimate(cny: (inTok * 0.50 + outTok * 0.50) / oneMillion)
            }
            // Groq (USD)
            if lowerURL.contains("groq.com") || lowerModel.contains("whisper-large-v3") || lowerModel.contains("gpt-oss") {
                if lowerModel.contains("whisper-large-v3-turbo") {
                    return CostEstimate(usd: max(0, audioSeconds) / 3600.0 * 0.04)
                }
                if lowerModel.contains("whisper-large-v3") {
                    return CostEstimate(usd: max(0, audioSeconds) / 3600.0 * 0.111)
                }
                if lowerModel.contains("gpt-oss-120b") {
                    return CostEstimate(usd: (inTok * 0.15 + outTok * 0.60) / oneMillion)
                }
                if lowerModel.contains("qwen3.8-27b") {
                    return CostEstimate(usd: (inTok * 0.30 + outTok * 0.90) / oneMillion)
                }
                // Default Groq self-serve (`openai/gpt-oss-20b`)
                return CostEstimate(usd: (inTok * 0.17 + outTok * 0.36) / oneMillion)
            }
            // Mistral (USD)
            if lowerURL.contains("mistral.ai") || lowerModel.contains("voxtral") || lowerModel.contains("ministral") {
                if lowerModel.contains("voxtral") {
                    return CostEstimate(usd: max(0, audioSeconds) / 60.0 * 0.0035)
                }
                if lowerModel.contains("mistral-small") {
                    return CostEstimate(usd: (inTok * 0.10 + outTok * 0.30) / oneMillion)
                }
                return CostEstimate(usd: (inTok * 0.15 + outTok * 0.15) / oneMillion)
            }
            // OpenAI & OpenAI-compatible default (USD)
            if lowerModel.contains("gpt-4o-mini-transcribe") {
                return CostEstimate(usd: max(0, audioSeconds) / 60.0 * 0.003)
            }
            if lowerModel.contains("gpt-4o-transcribe") || lowerModel.contains("whisper-1") {
                return CostEstimate(usd: max(0, audioSeconds) / 60.0 * 0.006)
            }
            if lowerModel.contains("gpt-audio") || lowerModel.contains("audio-preview") {
                return CostEstimate(usd: (inTok * 2.50 + outTok * 10.00) / oneMillion)
            }
            return CostEstimate(usd: (inTok * 0.15 + outTok * 0.60) / oneMillion)
        }
    }

    /// Retroactively estimates official list cost for previously saved history entries lacking stored cost fields.
    public static func estimateForLegacyEntry(_ entry: DictationHistoryEntry) -> CostEstimate {
        if let err = entry.errorMessage, !err.isEmpty {
            return .zero
        }
        let summary = entry.providerSummary
        let usage: TokenUsage? = (entry.totalTokens ?? 0) > 0
            ? TokenUsage(
                inputTokens: entry.inputTokens ?? 0,
                outputTokens: entry.outputTokens ?? 0,
                thoughtTokens: entry.thoughtTokens ?? 0,
                totalTokens: entry.totalTokens ?? 0
            )
            : nil

        if summary.contains("百炼") {
            let asrModel = summary.contains("实时") ? "qwen-audio-4-asr-streaming" : "qwen-audio-4-asr"
            let hasCleanupTokens = usage != nil && (entry.cleanupMs > 0 || summary.contains("实时"))
            return estimate(
                asrProvider: .dashscope,
                asrBaseURL: "https://dashscope.aliyuncs.com",
                asrModel: asrModel,
                audioSeconds: entry.audioSeconds,
                asrUsage: hasCleanupTokens ? nil : usage,
                outputCharCount: entry.finalText.count,
                cleanupProvider: hasCleanupTokens ? .dashscope : nil,
                cleanupBaseURL: "https://dashscope.aliyuncs.com",
                cleanupModel: hasCleanupTokens ? "qwen-flash" : nil,
                cleanupUsage: hasCleanupTokens ? usage : nil
            )
        }
        if summary.contains("Gemini") {
            let model: String
            if summary.contains("实时") {
                model = "gemini-transcribe-live-1"
            } else if summary.contains("helium") {
                model = "gemini-helium"
            } else if summary.contains("transcribe") {
                model = "gemini-transcribe-1"
            } else {
                model = "gemini-3.5-flash-lite"
            }
            return estimateStage(
                provider: .gemini,
                baseURL: "https://generativelanguage.googleapis.com",
                model: model,
                audioSeconds: entry.audioSeconds,
                usage: usage,
                outputCharCount: entry.finalText.count
            )
        }
        if summary.contains("硅基流动") {
            return .zero
        }
        if summary.contains("Groq") {
            return estimate(
                asrProvider: .openAICompatible,
                asrBaseURL: "https://api.groq.com/openai/v1",
                asrModel: "whisper-large-v3-turbo",
                audioSeconds: entry.audioSeconds,
                asrUsage: nil,
                outputCharCount: entry.finalText.count,
                cleanupProvider: usage != nil ? .openAICompatible : nil,
                cleanupBaseURL: "https://api.groq.com/openai/v1",
                cleanupModel: usage != nil ? "openai/gpt-oss-20b" : nil,
                cleanupUsage: usage
            )
        }
        if summary.contains("Mistral") {
            return estimate(
                asrProvider: .openAICompatible,
                asrBaseURL: "https://api.mistral.ai/v1",
                asrModel: "voxtral-mini-latest",
                audioSeconds: entry.audioSeconds,
                asrUsage: nil,
                outputCharCount: entry.finalText.count,
                cleanupProvider: usage != nil ? .openAICompatible : nil,
                cleanupBaseURL: "https://api.mistral.ai/v1",
                cleanupModel: usage != nil ? "ministral-8b-latest" : nil,
                cleanupUsage: usage
            )
        }
        return estimate(
            asrProvider: .openAICompatible,
            asrBaseURL: "https://api.openai.com/v1",
            asrModel: "gpt-4o-mini-transcribe",
            audioSeconds: entry.audioSeconds,
            asrUsage: nil,
            outputCharCount: entry.finalText.count,
            cleanupProvider: usage != nil ? .openAICompatible : nil,
            cleanupBaseURL: "https://api.openai.com/v1",
            cleanupModel: usage != nil ? "gpt-4o-mini" : nil,
            cleanupUsage: usage
        )
    }
}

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
        cost: CostEstimate? = nil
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

public final class DictationHistoryStore: @unchecked Sendable {
    public static let shared = DictationHistoryStore()

    private static let storageKey = "voket.history.v1"
    private static let totalsKey = "voket.usage.totals.v1"
    private let maxItems = 25
    private let defaults: UserDefaults

    public init(defaults: UserDefaults? = UserDefaults(suiteName: VoketConfigStore.appGroupID)) {
        self.defaults = defaults ?? .standard
    }

    public func loadEntries() -> [DictationHistoryEntry] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let entries = try? JSONDecoder().decode([DictationHistoryEntry].self, from: data)
        else {
            return []
        }
        return entries
    }

    public func loadTotals() -> CumulativeUsageTotals {
        if let data = defaults.data(forKey: Self.totalsKey),
           let decoded = try? JSONDecoder().decode(CumulativeUsageTotals.self, from: data) {
            return decoded
        }
        // Seed cumulative totals once from existing rolling entries (handles upgrades cleanly)
        let entries = loadEntries()
        guard !entries.isEmpty else { return .zero }
        var seeded = CumulativeUsageTotals.zero
        for entry in entries {
            seeded.accumulate(entry)
        }
        if let data = try? JSONEncoder().encode(seeded) {
            defaults.set(data, forKey: Self.totalsKey)
            defaults.synchronize()
        }
        return seeded
    }

    public func append(_ entry: DictationHistoryEntry) {
        var totals = loadTotals()
        totals.accumulate(entry)
        if let totalsData = try? JSONEncoder().encode(totals) {
            defaults.set(totalsData, forKey: Self.totalsKey)
        }

        var entries = loadEntries()
        entries.insert(entry, at: 0)
        if entries.count > maxItems {
            entries = Array(entries.prefix(maxItems))
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey)
        }
        defaults.synchronize()
    }

    public func clear() {
        defaults.removeObject(forKey: Self.storageKey)
        defaults.removeObject(forKey: Self.totalsKey)
        defaults.synchronize()
        FailedDictationVault.shared.clear()
    }
}

// MARK: - Zero-Dirty-Memory Failed Dictation Vault (Survives Keyboard Dismiss & Network Switches)

public struct FailedDictationMeta: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let audioSeconds: Double
    public let selectedTextForEdit: String?
    public let errorSummary: String

    public init(
        timestamp: Date = Date(),
        audioSeconds: Double,
        selectedTextForEdit: String?,
        errorSummary: String
    ) {
        self.timestamp = timestamp
        self.audioSeconds = audioSeconds
        self.selectedTextForEdit = selectedTextForEdit
        self.errorSummary = errorSummary
    }
}

public struct FailedDictationSnapshot: Equatable, Sendable {
    public let meta: FailedDictationMeta
    public let pcmData: Data
}

/// Persists only the single most recent failed recording in App Group `Library/Caches` (0 KB resident dirty RAM
/// in the keyboard extension, mapped read-only via `.mappedIfSafe` on retry, auto-purged after 15 minutes or on success).
public final class FailedDictationVault: @unchecked Sendable {
    public static let shared = FailedDictationVault()

    public let maxAgeSeconds: TimeInterval
    private let directoryURL: URL
    private var pcmURL: URL { directoryURL.appendingPathComponent("last_failed.pcm") }
    private var metaURL: URL { directoryURL.appendingPathComponent("last_failed_meta.json") }

    public init(directoryURL: URL? = nil, maxAgeSeconds: TimeInterval = 15 * 60) {
        self.maxAgeSeconds = maxAgeSeconds
        if let directoryURL {
            self.directoryURL = directoryURL
        } else if let groupContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: VoketConfigStore.appGroupID
        ) {
            self.directoryURL = groupContainer
                .appendingPathComponent("Library/Caches/failed_dictation", isDirectory: true)
        } else {
            self.directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("voket_failed_dictation", isDirectory: true)
        }
    }

    @discardableResult
    public func save(
        pcmData: Data,
        selectedTextForEdit: String?,
        errorSummary: String,
        now: Date = Date()
    ) -> FailedDictationMeta? {
        guard WAVEncoder.hasAudibleSpeech(pcmData) else { return nil }
        let fm = FileManager.default
        #if os(iOS)
        let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let writeOptions: Data.WritingOptions = [.atomic]
        #endif
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try pcmData.write(to: pcmURL, options: writeOptions)
            let trimmedEdit = selectedTextForEdit?.trimmingCharacters(in: .whitespacesAndNewlines)
            let meta = FailedDictationMeta(
                timestamp: now,
                audioSeconds: WAVEncoder.durationSeconds(pcmByteCount: pcmData.count),
                selectedTextForEdit: (trimmedEdit?.isEmpty == false) ? trimmedEdit : nil,
                errorSummary: errorSummary
            )
            let encoded = try JSONEncoder().encode(meta)
            try encoded.write(to: metaURL, options: writeOptions)
            return meta
        } catch {
            return nil
        }
    }

    /// Lightweight metadata check (does NOT read PCM into memory) used by `viewWillAppear` / `updateIdleHint`.
    public func peekValidMeta(now: Date = Date()) -> FailedDictationMeta? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: metaURL.path),
              fm.fileExists(atPath: pcmURL.path),
              let raw = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(FailedDictationMeta.self, from: raw)
        else {
            return nil
        }
        if now.timeIntervalSince(meta.timestamp) > maxAgeSeconds {
            clear()
            return nil
        }
        return meta
    }

    /// Loads the saved snapshot using clean-page memory mapping (`.mappedIfSafe`) when the user taps Retry.
    public func loadSnapshot(now: Date = Date()) -> FailedDictationSnapshot? {
        guard let meta = peekValidMeta(now: now),
              let pcm = try? Data(contentsOf: pcmURL, options: [.mappedIfSafe]),
              !pcm.isEmpty
        else {
            return nil
        }
        return FailedDictationSnapshot(meta: meta, pcmData: pcm)
    }

    public func clear() {
        let fm = FileManager.default
        try? fm.removeItem(at: pcmURL)
        try? fm.removeItem(at: metaURL)
    }
}
