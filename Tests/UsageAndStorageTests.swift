import Foundation
import XCTest

final class UsageAndStorageTests: XCTestCase {
    func testOfficialPricingEstimatorAndCumulativeUsageTotals() {
        // 1. DashScope streaming (2.1s -> rounded 2s * ¥0.00025 = ¥0.0005) + qwen-flash (139 in, 2 out)
        let dashCost = ModelPricingEstimator.estimate(
            asrProvider: .dashscope,
            asrBaseURL: "https://dashscope.aliyuncs.com",
            asrModel: "qwen-audio-4-asr-streaming",
            audioSeconds: 2.1,
            asrUsage: nil,
            outputCharCount: 2,
            cleanupProvider: .dashscope,
            cleanupBaseURL: "https://dashscope.aliyuncs.com",
            cleanupModel: "qwen-flash",
            cleanupUsage: TokenUsage(inputTokens: 139, outputTokens: 2, totalTokens: 141)
        )
        XCTAssertEqual(dashCost.cny, 0.0005 + (139.0 * 0.15 + 2.0 * 1.50) / 1_000_000.0, accuracy: 1e-9)
        XCTAssertEqual(dashCost.usd, 0)
        XCTAssertEqual(dashCost.formatted(), "¥0.0005")

        // 2. Gemini Transcribe Live 1 (4s -> fallback 100 audio tok @ $2.50/1M + 20 output tok @ $15/1M)
        let geminiCost = ModelPricingEstimator.estimateStage(
            provider: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-transcribe-live-1",
            audioSeconds: 4.0,
            usage: TokenUsage(inputTokens: 100, outputTokens: 20, totalTokens: 120),
            outputCharCount: 10
        )
        XCTAssertEqual(geminiCost.usd, (100.0 * 2.50 + 20.0 * 15.00) / 1_000_000.0, accuracy: 1e-9)
        XCTAssertEqual(geminiCost.formatted(), "$0.0006")

        // 3. Combined native-currency formatting (CNY + USD)
        let combined = dashCost + geminiCost
        XCTAssertEqual(combined.formatted(), "¥0.0005 + $0.0006")

        // 4. SiliconFlow SenseVoiceSmall + Qwen2.5-7B-Instruct are free-tier (¥0)
        let sfCost = ModelPricingEstimator.estimate(
            asrProvider: .openAICompatible,
            asrBaseURL: "https://api.siliconflow.cn/v1",
            asrModel: "FunAudioLLM/SenseVoiceSmall",
            audioSeconds: 5.0,
            asrUsage: nil,
            outputCharCount: 12,
            cleanupProvider: .openAICompatible,
            cleanupBaseURL: "https://api.siliconflow.cn/v1",
            cleanupModel: "Qwen/Qwen2.5-7B-Instruct",
            cleanupUsage: TokenUsage(inputTokens: 200, outputTokens: 20, totalTokens: 220)
        )
        XCTAssertTrue(sfCost.isZero)
        XCTAssertEqual(sfCost.formatted(zeroLabel: "免费"), "免费")

        // 5. Cumulative totals persist beyond 25 rolling history items and ignore failed entries
        let suiteName = "dev.voket.Voket.tests.totals.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = DictationHistoryStore(defaults: defaults)

        for _ in 0..<30 {
            store.append(
                DictationHistoryEntry(
                    providerSummary: "百炼 实时流式",
                    audioSeconds: 4.0,
                    asrMs: 150,
                    cleanupMs: 0,
                    totalMs: 150,
                    rawTranscript: "测试",
                    finalText: "测试",
                    cost: CostEstimate(cny: 0.001)
                )
            )
        }
        store.append(
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 2.0,
                asrMs: 0,
                cleanupMs: 0,
                totalMs: 200,
                rawTranscript: "",
                finalText: "",
                errorMessage: "404"
            )
        )

        XCTAssertEqual(store.loadEntries().count, 25)
        let totals = store.loadTotals()
        XCTAssertEqual(totals.recordCount, 31)
        XCTAssertEqual(totals.successCount, 30)
        XCTAssertEqual(totals.totalAudioSeconds, 120.0, accuracy: 0.01)
        XCTAssertEqual(totals.totalCostCNY, 0.030, accuracy: 1e-6)
        XCTAssertEqual(totals.totalCost.formatted(), "¥0.030")

        store.clear()
        XCTAssertEqual(store.loadTotals(), .zero)
    }

    func testFailedDictationVaultPersistenceExpiryAndCleanup() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = FailedDictationVault(directoryURL: tempDir, maxAgeSeconds: 900)
        XCTAssertNil(vault.peekValidMeta())

        // Silent audio is ignored so noise taps never pollute retry state
        let silentPCM = Data(count: 16_000 * 2)
        XCTAssertNil(vault.save(pcmData: silentPCM, selectedTextForEdit: nil, errorSummary: "timeout"))

        // Audible 1.5s speech + Speak-to-Edit selection is persisted across simulated keyboard reloads
        var speechPCM = Data(count: 24_000 * 2)
        speechPCM.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(2600).littleEndian
            }
        }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let savedMeta = try XCTUnwrap(
            vault.save(
                pcmData: speechPCM,
                selectedTextForEdit: "  把明天十点改到下午三点  ",
                errorSummary: "请求超时",
                now: t0
            )
        )
        XCTAssertEqual(savedMeta.audioSeconds, 1.5, accuracy: 0.01)
        XCTAssertEqual(savedMeta.selectedTextForEdit, "把明天十点改到下午三点")

        // New instance pointing to same App Group directory recovers full PCM + edit context
        let reloadedVault = FailedDictationVault(directoryURL: tempDir, maxAgeSeconds: 900)
        let snapshot = try XCTUnwrap(reloadedVault.loadSnapshot(now: t0.addingTimeInterval(120)))
        XCTAssertEqual(snapshot.pcmData, speechPCM)
        XCTAssertEqual(snapshot.meta.selectedTextForEdit, "把明天十点改到下午三点")

        // After 15 minutes TTL, peekValidMeta returns nil and purges files from disk
        XCTAssertNil(reloadedVault.peekValidMeta(now: t0.addingTimeInterval(901)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("last_failed.pcm").path))
    }

    func testLatencyBenchmarkPercentilesAndPhysicalFootprintSampler() throws {
        let currentMB = try XCTUnwrap(ProcessMemorySampler.currentPhysicalFootprintMB())
        XCTAssertGreaterThan(currentMB, 1.0)
        XCTAssertLessThan(currentMB, 2048.0)

        // 10 successful samples: postStopMs = [110, 130, 150, 170, 190, 210, 230, 250, 280, 420]
        // Nearest-rank P50 (idx 4) = 190 ms, P90 (idx 8) = 280 ms
        let samples = [250, 110, 420, 190, 130, 280, 150, 210, 170, 230]
        var entries: [DictationHistoryEntry] = samples.enumerated().map { idx, ms in
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 3.0,
                asrMs: ms,
                cleanupMs: 0,
                totalMs: ms + 20,
                rawTranscript: "ok",
                finalText: "ok",
                telemetry: DictationTelemetry(
                    micStartupMs: 160 + idx * 10,
                    firstPartialMs: 380,
                    postStopMs: ms,
                    residentMemoryMB: 16.0 + Double(idx)
                )
            )
        }
        // Failed entry with huge latency/memory MUST be excluded from P50/P90 & peak memory
        entries.append(
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 2.0,
                asrMs: 9000,
                cleanupMs: 0,
                totalMs: 9000,
                rawTranscript: "",
                finalText: "",
                errorMessage: "timeout",
                telemetry: DictationTelemetry(micStartupMs: 900, postStopMs: 9000, residentMemoryMB: 99.0)
            )
        )

        let summary = try XCTUnwrap(LatencyBenchmarkSummary.summarize(entries: entries))
        XCTAssertEqual(summary.sampleCount, 10)
        XCTAssertEqual(summary.p50PostStopMs, 190)
        XCTAssertEqual(summary.p90PostStopMs, 280)
        XCTAssertEqual(summary.p50MicStartupMs, 200)
        XCTAssertEqual(try XCTUnwrap(summary.peakMemoryMB), 25.0, accuracy: 0.001)
    }

    func testMemoryWatchdogAndRecordingDurationWarningPolicies() {
        XCTAssertEqual(MemoryWatchdogPolicy.idleReleaseThresholdMB, 28.0)
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: nil, isCapturing: false, phase: .idle))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 27.9, isCapturing: false, phase: .idle))
        XCTAssertTrue(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 28.0, isCapturing: false, phase: .idle))
        XCTAssertTrue(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 34.5, isCapturing: false, phase: .loading))
        // Never tear down WebView while actively capturing or finalizing an in-flight request
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: true, phase: .idle))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .recording))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .startingMic))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .processing))

        XCTAssertEqual(RecordingDurationWarningPolicy.warningThresholdSeconds, 90.0)
        XCTAssertFalse(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 0))
        XCTAssertFalse(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 89.9))
        XCTAssertTrue(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 90.0))
        XCTAssertTrue(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 118.5))
    }
}
