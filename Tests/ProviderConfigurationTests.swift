import Foundation
import XCTest

final class ProviderConfigurationTests: XCTestCase {
    func testPresetsOpenSourceModelsAndHostKeychainIsolation() {
        for preset in ProviderPreset.allCases {
            var s = VoketSettings.defaultSettings()
            s.applyPreset(preset)
            XCTAssertFalse(s.asrModel.contains("gemini-2.5"))
            XCTAssertFalse(s.asrModel.contains("gemini-2.0"))
            XCTAssertFalse(s.asrModel.contains("gemini-1.5"))
            XCTAssertFalse(s.cleanupModel.contains("gemini-2.5"))
            XCTAssertFalse(s.cleanupModel.contains("gemini-2.0"))
        }

        var sf = VoketSettings.defaultSettings()
        sf.applyPreset(.siliconFlowSenseVoice)
        XCTAssertEqual(sf.asrModel, "FunAudioLLM/SenseVoiceSmall")
        XCTAssertEqual(sf.asrShortVendorName, VoketL10n.tr("provider.short.siliconflow"))

        var dsLive = VoketSettings.defaultSettings()
        dsLive.applyPreset(.dashscopeLiveStream)
        XCTAssertEqual(dsLive.pipelineMode, .realtimeStreaming)
        XCTAssertEqual(dsLive.asrModel, "qwen-audio-4-asr-streaming")

        // Verify SiliconFlow, Groq, Mistral, and OpenAI get isolated Keychain accounts
        let p = CloudProviderKind.openAICompatible
        let slots = Set([
            p.keychainAccount(forBaseURL: "https://api.siliconflow.cn/v1"),
            p.keychainAccount(forBaseURL: "https://api.groq.com/openai/v1"),
            p.keychainAccount(forBaseURL: "https://api.mistral.ai/v1"),
            p.keychainAccount(forBaseURL: "https://api.openai.com/v1"),
        ])
        XCTAssertEqual(slots.count, 4)
    }

    func testSenseVoiceRichTagCleaning() {
        let raw = "<|zh|><|NEUTRAL|><|Speech|><|withitn|>今天下午三点在南门开会。"
        XCTAssertEqual(CloudDictationClient.cleanSenseVoiceTags(raw), "今天下午三点在南门开会。")
        XCTAssertEqual(CloudDictationClient.cleanSenseVoiceTags("普通文本不改动"), "普通文本不改动")
    }

    func testVocabularyParsingAndPromptComposition() {
        var settings = VoketSettings.defaultSettings()
        settings.customVocabularyText = """
        # 注释行不会进入词表，哪怕带逗号, FakeTerm
        Voket，AudioWorklet
        压某 -> YAML; Swfit => Swift
        voket, XcodeGen; DashScope、AirPods
        """
        // ASR hotwords receive ONLY clean target spellings (never "压某", "Swfit", or "FakeTerm")
        XCTAssertEqual(settings.parsedVocabulary, ["Voket", "AudioWorklet", "YAML", "Swift", "XcodeGen", "DashScope", "AirPods"])
        XCTAssertEqual(
            settings.parsedVocabularyDetail.mappings,
            [
                VocabularyMapping(wrong: "压某", right: "YAML"),
                VocabularyMapping(wrong: "Swfit", right: "Swift"),
            ]
        )
        let composed = settings.composedCleanupSystemPrompt
        XCTAssertTrue(composed.contains("常用专词与正确拼写"))
        XCTAssertTrue(composed.contains("常见语音误听对照"))
        XCTAssertTrue(composed.contains("- 压某 -> YAML"))
        XCTAssertTrue(composed.contains("DashScope"))
    }

    func testShortUtteranceTwoStageBypassAndTranscriptTagIsolation() {
        let mappings = [VocabularyMapping(wrong: "压某", right: "YAML")]
        XCTAssertTrue(CloudDictationPipeline.shouldBypassTwoStageCleanup(rawText: "好的。", mappings: mappings))
        XCTAssertTrue(CloudDictationPipeline.shouldBypassTwoStageCleanup(rawText: "收到！", mappings: mappings))
        XCTAssertTrue(CloudDictationPipeline.shouldBypassTwoStageCleanup(rawText: "OK", mappings: mappings))
        // Mapped misheard short word must NOT bypass cleanup
        XCTAssertFalse(CloudDictationPipeline.shouldBypassTwoStageCleanup(rawText: "压某", mappings: mappings))
        // >= 4 meaningful chars runs cleanup as normal
        XCTAssertFalse(CloudDictationPipeline.shouldBypassTwoStageCleanup(rawText: "明天见吧", mappings: mappings))

        let wrapped = CloudDictationPipeline.wrapTranscriptForPolish("帮我看看这段报错是什么原因")
        XCTAssertTrue(wrapped.contains("<transcript>\n帮我看看这段报错是什么原因\n</transcript>"))
    }

    func testBackwardCompatibleSettingsDecodingWithoutLiveSmartKey() throws {
        let legacyJSON = """
        {"pipelineMode":"directMultimodal","asrProvider":"gemini","asrBaseURL":"https://generativelanguage.googleapis.com","asrModel":"gemini-3.5-flash-lite","languageHint":"","enableCleanupInTwoStage":true,"shareProviderForCleanup":true,"cleanupProvider":"gemini","cleanupBaseURL":"https://generativelanguage.googleapis.com","cleanupModel":"gemini-3.5-flash-lite","cleanupPrompt":"test","customVocabularyText":"Voket","timeoutSeconds":30,"appendTrailingSpaceForLatin":false}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(VoketSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.asrModel, "gemini-3.5-flash-lite")
        XCTAssertTrue(decoded.enableLiveSmartMode)
    }

    func testProviderCatalogExhaustiveRoutingAndKeyboardModeSwitch() {
        var s = VoketSettings.defaultSettings()

        ProviderCatalog.applyVendorTab(.dashscope, to: &s)
        XCTAssertEqual(ProviderCatalog.activeVendorTab(for: s), .dashscope)
        XCTAssertEqual(s.pipelineMode, .realtimeStreaming)
        XCTAssertEqual(s.asrModel, "qwen-audio-4-asr-streaming")

        ProviderCatalog.applyPipelineMode(.directMultimodal, within: .dashscope, to: &s)
        XCTAssertEqual(s.asrModel, "qwen3-omni-flash")

        ProviderCatalog.applyKeyboardModeSwitch(.twoStage, to: &s)
        XCTAssertEqual(s.pipelineMode, .twoStage)

        ProviderCatalog.applyVendorTab(.siliconFlow, to: &s)
        XCTAssertEqual(ProviderCatalog.activeVendorTab(for: s), .siliconFlow)
        XCTAssertEqual(ProviderCatalog.availableModes(for: .siliconFlow, compatibleHost: .custom), [.twoStage])
        // Switching SiliconFlow to realtimeStreaming from keyboard pill safely routes to Gemini Live
        ProviderCatalog.applyKeyboardModeSwitch(.realtimeStreaming, to: &s)
        XCTAssertEqual(s.asrProvider, .gemini)
        XCTAssertEqual(s.asrModel, "gemini-transcribe-live-1")

        ProviderCatalog.applyCompatibleHost(.mistral, to: &s)
        XCTAssertEqual(ProviderCatalog.compatibleHost(for: s.asrBaseURL), .mistral)
        XCTAssertEqual(s.asrModel, "voxtral-mini-latest")
        XCTAssertEqual(s.cleanupModel, "ministral-8b-latest")

        ProviderCatalog.applyCompatibleHost(.openAI, to: &s)
        XCTAssertEqual(ProviderCatalog.availableModes(for: .otherCompatible, compatibleHost: .openAI), [.twoStage, .directMultimodal])
        ProviderCatalog.applyPipelineMode(.directMultimodal, within: .otherCompatible, to: &s)
        XCTAssertEqual(s.asrModel, "gpt-audio-1.5")
    }

    func testHostPortKeychainIsolationAndCleanupOverrideIsolation() {
        let p = CloudProviderKind.openAICompatible
        XCTAssertEqual(p.keychainAccount(forBaseURL: ""), "")
        XCTAssertEqual(p.keychainAccount(forBaseURL: "not-a-url"), "")
        XCTAssertNotEqual(
            p.keychainAccount(forBaseURL: "https://relay.invalid:8443/v1"),
            p.keychainAccount(forBaseURL: "https://relay.invalid:9443/v1")
        )
        XCTAssertEqual(
            p.keychainAccount(forBaseURL: "https://relay.invalid:443/v1"),
            p.keychainAccount(forBaseURL: "https://relay.invalid/v1")
        )
        XCTAssertNotEqual(
            p.cleanupOverrideKeychainAccount(forBaseURL: "https://a.invalid/v1"),
            p.cleanupOverrideKeychainAccount(forBaseURL: "https://b.invalid/v1")
        )
    }

    @MainActor
    func testCustomEndpointHasIndependentSettings() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, _ in
            var other = coordinator.activeSettings
            other.asrBaseURL = "https://b.invalid/v1"
            let customIsEmpty = coordinator.configStore.resolvedAPIKeys(for: other).asrKey.isEmpty
            other.applyPreset(.groqFast)
            let presetIsEmpty = coordinator.configStore.resolvedAPIKeys(for: other).asrKey.isEmpty
            XCTAssertEqual([customIsEmpty, presetIsEmpty], [true, true], "Expected empty values for B and Groq")
        }
    }

    @MainActor
    func testTwoStageConnectivityDetectsUnavailableASR() async throws {
        try await withFixture(preset: .groqFast) { coordinator, _, fixture in
            fixture.stub { request in
                let url = try XCTUnwrap(request.url)
                if url.path.hasSuffix("/audio/transcriptions") { throw URLError(.cannotConnectToHost) }
                let data = Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8)
                return try request.mockSuccess(data)
            }
            let settings = coordinator.activeSettings
            let keys = coordinator.configStore.resolvedAPIKeys(for: settings)
            do {
                let message = try await fixture.client.testConnectivity(settings: settings, keys: keys)
                XCTFail("Unreachable ASR reported success. Received \(message)")
            } catch {
                // The ASR endpoint is intentionally offline.
            }
        }
    }

    func testBlankCustomAddressMustNotChooseAnotherProvider() throws {
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.groqFast)
        ProviderCatalog.applyCompatibleHost(.custom, to: &settings)
        XCTAssertTrue(settings.asrBaseURL.isEmpty)
        do {
            let request = try CloudDictationClient.makeOpenAITranscriptionMultipartRequest(
                audioData: Data(count: 32), baseURL: settings.asrBaseURL, model: settings.asrModel,
                apiKey: "fixture-only", vocabulary: [], languageHint: "", timeoutSeconds: 1
            )
            XCTFail("Blank custom endpoint unexpectedly resolved to \(request.url?.host ?? "nil")")
        } catch CloudDictationError.invalidEndpoint {
            // Expected before creating a network task.
        }
    }

    func testDefaultModeSwitchMatchesHostApp() {
        var keyboard = VoketSettings.defaultSettings()
        var app = keyboard
        ProviderCatalog.applyKeyboardModeSwitch(ProviderCatalog.nextKeyboardMode(for: keyboard), to: &keyboard)
        ProviderCatalog.applyPipelineMode(.twoStage, within: .gemini, to: &app)
        let keyboardTwoStage = keyboard.enableCleanupInTwoStage
        let appTwoStage = app.enableCleanupInTwoStage
        ProviderCatalog.applyKeyboardModeSwitch(ProviderCatalog.nextKeyboardMode(for: keyboard), to: &keyboard)
        ProviderCatalog.applyPipelineMode(.directMultimodal, within: .gemini, to: &app)
        XCTAssertEqual(
            [String(keyboardTwoStage), keyboard.asrModel],
            [String(appTwoStage), app.asrModel],
            "Compare two-stage cleanup and then the direct model on fresh settings"
        )
    }
}
