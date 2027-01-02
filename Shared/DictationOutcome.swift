import Foundation

public struct DictationOutcome: Sendable {
    public let rawTranscript: String
    public let finalText: String
    public let audioSeconds: Double
    public let asrMs: Int
    public let cleanupMs: Int
    public let totalMs: Int
    public let providerSummary: String
    public let usage: TokenUsage?
    public let expandedSnippetTrigger: String?
    public let didRunCleanup: Bool

    public init(
        rawTranscript: String,
        finalText: String,
        audioSeconds: Double,
        asrMs: Int,
        cleanupMs: Int,
        totalMs: Int,
        providerSummary: String,
        usage: TokenUsage?,
        expandedSnippetTrigger: String? = nil,
        didRunCleanup: Bool = false
    ) {
        self.rawTranscript = rawTranscript
        self.finalText = finalText
        self.audioSeconds = audioSeconds
        self.asrMs = asrMs
        self.cleanupMs = cleanupMs
        self.totalMs = totalMs
        self.providerSummary = providerSummary
        self.usage = usage
        self.expandedSnippetTrigger = expandedSnippetTrigger
        self.didRunCleanup = didRunCleanup
    }
}

/// Both transports use the same accounting rules. The actual models can differ
/// from the selected ones during fallback. Keep per-stage usage until pricing.
struct DictationRecord {
    let outcome: DictationOutcome
    let speechModel: String
    let speechUsage: TokenUsage?
    let cleanupModel: String?
    let editUsage: TokenUsage?

    func historyEntry(text: String, settings: VoketSettings, telemetry: DictationTelemetry) -> DictationHistoryEntry {
        let cost = ModelPricingEstimator.estimate(
            asrProvider: settings.asrProvider,
            asrBaseURL: settings.asrBaseURL,
            asrModel: speechModel,
            audioSeconds: outcome.audioSeconds,
            asrUsage: speechUsage,
            outputCharCount: text.count,
            cleanupProvider: cleanupModel != nil ? settings.effectiveCleanupProvider : nil,
            cleanupBaseURL: cleanupModel != nil ? settings.effectiveCleanupBaseURL : nil,
            cleanupModel: cleanupModel,
            cleanupUsage: editUsage
        )
        return DictationHistoryEntry(
            providerSummary: outcome.providerSummary,
            audioSeconds: outcome.audioSeconds,
            asrMs: outcome.asrMs,
            cleanupMs: outcome.cleanupMs,
            totalMs: outcome.totalMs,
            rawTranscript: outcome.rawTranscript,
            finalText: text,
            usage: outcome.usage,
            cost: cost,
            telemetry: telemetry
        )
    }
}
