import XCTest

final class ProviderPresetTests: XCTestCase {
    func testPresetRoutesAndRetainedPreferences() {
        typealias Route = (preset: ProviderPreset, provider: CloudProviderKind, mode: PipelineMode,
                           url: String, asr: String, cleanup: String)
        let gemini = "https://generativelanguage.googleapis.com"
        let beijing = "https://dashscope.aliyuncs.com"
        let cases: [Route] = [
            (.geminiLiveStream, .gemini, .realtimeStreaming, gemini, "gemini-transcribe-live-1", "gemini-3.5-flash-lite"),
            (.geminiDirect, .gemini, .directMultimodal, gemini, "gemini-3.5-flash-lite", "gemini-3.5-flash-lite"),
            (.geminiTwoStage, .gemini, .twoStage, gemini, "gemini-transcribe-1", "gemini-helium"),
            (.dashscopeLiveStream, .dashscope, .realtimeStreaming, beijing, "qwen-audio-4-asr-streaming", "qwen-flash"),
            (.dashscopeBeijing, .dashscope, .twoStage, beijing, "qwen-audio-4-asr", "qwen-flash"),
            (.dashscopeSingapore, .dashscope, .twoStage, "https://dashscope-intl.aliyuncs.com", "qwen-audio-4-asr", "qwen-flash"),
            (.siliconFlowSenseVoice, .openAICompatible, .twoStage, "https://api.siliconflow.cn/v1",
             "FunAudioLLM/SenseVoiceSmall", "Qwen/Qwen2.5-7B-Instruct"),
            (.groqFast, .openAICompatible, .twoStage, "https://api.groq.com/openai/v1", "whisper-large-v3-turbo", "openai/gpt-oss-20b"),
            (.openAI, .openAICompatible, .twoStage, "https://api.openai.com/v1", "gpt-4o-mini-transcribe", "gpt-4o-mini"),
            (.customOpenAI, .openAICompatible, .twoStage, "https://api.mistral.ai/v1", "voxtral-mini-latest", "ministral-8b-latest")
        ]
        XCTAssertEqual(Set(cases.map(\.preset)), Set(ProviderPreset.allCases))

        for route in cases {
            var settings = VoketSettings.defaultSettings()
            settings.enableLiveSmartMode = false
            settings.shareProviderForCleanup = false
            settings.enableCleanupInTwoStage = false
            settings.languageHint = "zh-CN"
            settings.customVocabularyText = "Voket"

            var expected = settings
            expected.pipelineMode = route.mode
            expected.asrProvider = route.provider
            expected.cleanupProvider = route.provider
            expected.asrBaseURL = route.url
            expected.cleanupBaseURL = route.url
            expected.asrModel = route.asr
            expected.cleanupModel = route.cleanup
            expected.shareProviderForCleanup = true
            expected.enableLiveSmartMode = route.mode == .realtimeStreaming
            expected.enableCleanupInTwoStage = true

            settings.applyPreset(route.preset)
            XCTAssertEqual(settings, expected, route.preset.rawValue)
        }
    }

    func testCustomPresetKeepsExistingEndpointsAndModels() {
        var settings = VoketSettings.defaultSettings()
        settings.asrBaseURL = "https://asr.invalid/v1"
        settings.cleanupBaseURL = "https://cleanup.invalid/v1"
        settings.asrModel = "local-asr"
        settings.cleanupModel = "local-cleanup"
        settings.shareProviderForCleanup = false

        settings.applyPreset(.customOpenAI)

        XCTAssertEqual(settings.asrProvider, .openAICompatible)
        XCTAssertEqual(settings.cleanupProvider, .openAICompatible)
        XCTAssertTrue(settings.shareProviderForCleanup)
        XCTAssertEqual(settings.asrBaseURL, "https://asr.invalid/v1")
        XCTAssertEqual(settings.cleanupBaseURL, "https://cleanup.invalid/v1")
        XCTAssertEqual(settings.asrModel, "local-asr")
        XCTAssertEqual(settings.cleanupModel, "local-cleanup")
    }

    func testSelectingMistralHostPreservesDisabledCleanup() {
        var settings = VoketSettings.defaultSettings()
        settings.enableCleanupInTwoStage = false
        ProviderCatalog.applyCompatibleHost(.mistral, to: &settings)
        XCTAssertFalse(settings.enableCleanupInTwoStage)
        XCTAssertEqual(settings.asrBaseURL, "https://api.mistral.ai/v1")
        XCTAssertEqual(settings.cleanupBaseURL, settings.asrBaseURL)
    }
}
