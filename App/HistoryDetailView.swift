import SwiftUI
import UIKit

struct HistoryDetailView: View {
    @Binding var history: [DictationHistoryEntry]
    let historyStore: DictationHistoryStore
    @State private var totals: CumulativeUsageTotals = .zero

    var body: some View {
        List {
            if totals.recordCount > 0 || !history.isEmpty {
                Section {
                    LabeledContent("累计记录条数", value: "\(totals.recordCount) 条")
                    LabeledContent("累计语音时长", value: formatDuration(totals.totalAudioSeconds))
                    LabeledContent("累计消耗 Token", value: "\(totals.totalTokens) tok")
                    LabeledContent(
                        "预估累计费用",
                        value: totals.totalCost.formatted(
                            zeroLabel: totals.successCount > 0 ? "免费" : "¥0.00"
                        )
                    )
                } footer: {
                    Text("按各服务商官方标准刊例价估算（含语音时长与文本 Token，不含新人免费额度或折扣），失败记录不计费。")
                }
            }

            Section("明细") {
                if history.isEmpty {
                    Text("暂无记录")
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
                            if let detailLine = formatUsageAndCost(item) {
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
                                    Text("原句：\(item.rawTranscript)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            if !item.finalText.isEmpty {
                                Button("复制结果") {
                                    UIPasteboard.general.string = item.finalText
                                }
                            }
                        }
                    }
                }
            }

            if !history.isEmpty || totals.recordCount > 0 {
                Section {
                    Button("清空历史记录", role: .destructive) {
                        historyStore.clear()
                        history = []
                        totals = .zero
                    }
                }
            }
        }
        .navigationTitle("历史与用量")
        .onAppear {
            refreshData()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新") {
                    refreshData()
                }
            }
        }
    }

    private func refreshData() {
        history = historyStore.loadEntries()
        totals = historyStore.loadTotals()
    }

    private func formatDuration(_ seconds: Double) -> String {
        if seconds < 60 {
            return String(format: "%.1f 秒", seconds)
        }
        let mins = Int(seconds) / 60
        let rem = seconds - Double(mins * 60)
        return String(format: "%d 分 %.0f 秒", mins, rem)
    }

    private func formatMetrics(_ entry: DictationHistoryEntry) -> String {
        let audio = String(format: "%.1fs语音", entry.audioSeconds)
        let total = String(format: "%.2fs", Double(entry.totalMs) / 1000.0)
        if entry.cleanupMs > 0 {
            let asr = String(format: "%.2f", Double(entry.asrMs) / 1000.0)
            let clean = String(format: "%.2f", Double(entry.cleanupMs) / 1000.0)
            return "\(audio) · \(asr)+\(clean)s"
        }
        return "\(audio) · \(total)"
    }

    private func formatUsageAndCost(_ entry: DictationHistoryEntry) -> String? {
        if let err = entry.errorMessage, !err.isEmpty { return nil }
        var segments: [String] = []
        if let total = entry.totalTokens, total > 0 {
            let input = entry.inputTokens ?? 0
            let output = entry.outputTokens ?? 0
            let thought = entry.thoughtTokens ?? 0
            if thought > 0 {
                segments.append("\(total) tok（入 \(input) · 思 \(thought) · 出 \(output)）")
            } else {
                segments.append("\(total) tok（入 \(input) · 出 \(output)）")
            }
        }
        let cost = entry.resolvedCost
        let costText = cost.formatted(zeroLabel: "免费", prefix: "≈ ")
        segments.append(costText)
        return segments.joined(separator: " · ")
    }
}
