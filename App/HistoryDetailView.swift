import SwiftUI
import UIKit

struct HistoryDetailView: View {
    @Binding var history: [DictationHistoryEntry]
    let historyStore: DictationHistoryStore
    @State private var totals: CumulativeUsageTotals = .zero
    @State private var pendingFailedMeta: FailedDictationMeta?
    @State private var showClearConfirm = false

    var body: some View {
        let benchmark = LatencyBenchmarkSummary.summarize(entries: history)

        List {
            if totals.recordCount > 0 || !history.isEmpty {
                Section {
                    LabeledContent(VoketL10n.tr("history.total_count"), value: VoketL10n.tr("history.count_value", totals.recordCount))
                    LabeledContent(VoketL10n.tr("history.total_audio"), value: formatDuration(totals.totalAudioSeconds))
                    LabeledContent(VoketL10n.tr("history.total_tokens"), value: "\(totals.totalTokens) tok")
                    LabeledContent(
                        VoketL10n.tr("history.estimated_cost"),
                        value: totals.totalCost.formatted(
                            zeroLabel: totals.successCount > 0 ? VoketL10n.tr("history.cost_free") : VoketL10n.tr("history.cost_zero")
                        )
                    )
                    if let benchmark {
                        LabeledContent(
                            VoketL10n.tr("history.latency_p50_p90"),
                            value: String(
                                format: "%.2fs / %.2fs",
                                Double(benchmark.p50PostStopMs) / 1000.0,
                                Double(benchmark.p90PostStopMs) / 1000.0
                            )
                        )
                        if let micP50 = benchmark.p50MicStartupMs {
                            LabeledContent(VoketL10n.tr("history.mic_p50"), value: "\(micP50) ms")
                        }
                        if let peakMB = benchmark.peakMemoryMB {
                            LabeledContent(VoketL10n.tr("history.peak_memory"), value: String(format: "%.1f MB", peakMB))
                        }
                    }
                } footer: {
                    Text(VoketL10n.tr("history.summary_footer", history.count))
                }
            }

            Section(VoketL10n.tr("history.section_entries")) {
                if history.isEmpty {
                    Text(VoketL10n.tr("history.empty"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(history) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(item.providerSummary)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(formatMetrics(item))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let detailLine = formatUsageCostAndTelemetry(item) {
                                Text(detailLine)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            if let error = item.errorMessage, !error.isEmpty {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                            } else {
                                Text(item.finalText)
                                    .font(.subheadline)
                                    .textSelection(.enabled)
                                if !item.rawTranscript.isEmpty && item.rawTranscript != item.finalText {
                                    Text(VoketL10n.tr("history.raw_prefix", item.rawTranscript))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            if !item.finalText.isEmpty {
                                Button(VoketL10n.tr("history.copy_result")) {
                                    UIPasteboard.general.string = item.finalText
                                }
                            }
                        }
                    }
                }
            }

            if let failedMeta = pendingFailedMeta {
                Section {
                    Button(
                        VoketL10n.tr("history.pending_failed_clear", max(1, Int(failedMeta.audioSeconds.rounded()))),
                        role: .destructive
                    ) {
                        FailedDictationVault.shared.clear()
                        pendingFailedMeta = nil
                    }
                }
            }

            if !history.isEmpty || totals.recordCount > 0 {
                Section {
                    Button(VoketL10n.tr("history.clear_button"), role: .destructive) {
                        showClearConfirm = true
                    }
                }
            }
        }
        .navigationTitle(VoketL10n.tr("history.nav_title"))
        .confirmationDialog(VoketL10n.tr("history.clear_confirm_title"), isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button(VoketL10n.tr("history.clear_button"), role: .destructive) {
                historyStore.clear()
                FailedDictationVault.shared.clear()
                history = []
                totals = .zero
                pendingFailedMeta = nil
            }
            Button(VoketL10n.tr("history.cancel"), role: .cancel) {}
        }
        .onAppear {
            refreshData()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(VoketL10n.tr("history.refresh")) {
                    refreshData()
                }
            }
        }
    }

    private func refreshData() {
        history = historyStore.loadEntries()
        totals = historyStore.loadTotals()
        pendingFailedMeta = FailedDictationVault.shared.peekValidMeta()
    }

    private func formatDuration(_ seconds: Double) -> String {
        if seconds < 60 {
            return VoketL10n.tr("history.duration_seconds", seconds)
        }
        let mins = Int(seconds) / 60
        let rem = seconds - Double(mins * 60)
        return VoketL10n.tr("history.duration_minutes_seconds", mins, rem)
    }

    private func formatMetrics(_ entry: DictationHistoryEntry) -> String {
        let audio = VoketL10n.tr("history.entry_audio", entry.audioSeconds)
        let effectiveMs = entry.postStopMs ?? entry.totalMs
        let total = String(format: "%.2fs", Double(effectiveMs) / 1000.0)
        if entry.cleanupMs > 0 {
            let asr = String(format: "%.2f", Double(entry.asrMs) / 1000.0)
            let clean = String(format: "%.2f", Double(entry.cleanupMs) / 1000.0)
            return "\(audio) · \(asr)+\(clean)s"
        }
        return "\(audio) · \(total)"
    }

    private func formatUsageCostAndTelemetry(_ entry: DictationHistoryEntry) -> String? {
        if let err = entry.errorMessage, !err.isEmpty { return nil }
        var segments: [String] = []
        if let total = entry.totalTokens, total > 0 {
            let input = entry.inputTokens ?? 0
            let output = entry.outputTokens ?? 0
            let thought = entry.thoughtTokens ?? 0
            if thought > 0 {
                segments.append(VoketL10n.tr("history.entry_tokens_thought", total, input, thought, output))
            } else {
                segments.append(VoketL10n.tr("history.entry_tokens", total, input, output))
            }
        }
        let cost = entry.resolvedCost
        segments.append(cost.formatted(zeroLabel: VoketL10n.tr("history.cost_free"), prefix: "≈ "))

        if let micMs = entry.micStartupMs {
            segments.append(VoketL10n.tr("history.entry_mic", micMs))
        }
        if let firstMs = entry.firstPartialMs {
            segments.append(VoketL10n.tr("history.entry_first_partial", firstMs))
        }
        if let memMB = entry.residentMemoryMB {
            segments.append(String(format: "%.1fMB", memMB))
        }
        return segments.joined(separator: " · ")
    }
}
