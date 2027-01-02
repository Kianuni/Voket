import Foundation

public enum VendorTab: String, CaseIterable, Identifiable, Sendable {
    case gemini
    case dashscope
    case siliconFlow
    case otherCompatible

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gemini: VoketL10n.tr("vendor.tab.gemini")
        case .dashscope: VoketL10n.tr("vendor.tab.dashscope")
        case .siliconFlow: VoketL10n.tr("vendor.tab.siliconflow")
        case .otherCompatible: VoketL10n.tr("vendor.tab.other")
        }
    }

    public var badge: String {
        switch self {
        case .gemini: VoketL10n.tr("vendor.badge.gemini")
        case .dashscope: VoketL10n.tr("vendor.badge.dashscope")
        case .siliconFlow: VoketL10n.tr("vendor.badge.siliconflow")
        case .otherCompatible: VoketL10n.tr("vendor.badge.other")
        }
    }
}

public enum CompatibleHostPreset: String, CaseIterable, Identifiable, Sendable {
    case groq
    case mistral
    case openAI
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .groq: "Groq"
        case .mistral: "Mistral Voxtral"
        case .openAI: "OpenAI"
        case .custom: VoketL10n.tr("host.custom")
        }
    }
}

/// Pure, zero-UIKit provider/model routing catalog shared across `SettingsViewModel`, `VoketKeyboardViewController`, and unit tests.
public enum ProviderCatalog {
    // Presets, mode transitions and request fallbacks use these IDs independently
    // of the order in which models are displayed in Settings.
    static let geminiLiveModel = "gemini-transcribe-live-1"
    static let geminiASRModel = "gemini-transcribe-1"
    static let geminiCleanupModel = "gemini-3.5-flash-lite"
    static let geminiTwoStageCleanupModel = "gemini-helium"
    static let dashScopeLiveModel = "qwen-audio-4-asr-streaming"
    static let dashScopeASRModel = "qwen-audio-4-asr"
    static let dashScopeDirectModel = "qwen3-omni-flash"
    static let dashScopeCleanupModel = "qwen-flash"
    static let siliconFlowASRModel = "FunAudioLLM/SenseVoiceSmall"
    static let siliconFlowCleanupModel = "Qwen/Qwen2.5-7B-Instruct"
    static let groqASRModel = "whisper-large-v3-turbo"
    static let groqCleanupModel = "openai/gpt-oss-20b"
    static let mistralASRModel = "voxtral-mini-latest"
    static let mistralCleanupModel = "ministral-8b-latest"
    static let openAIASRModel = "gpt-4o-mini-transcribe"
    static let openAIDirectModel = "gpt-audio-1.5"
    static let openAICleanupModel = "gpt-4o-mini"

    /// Fallback for editing when the user hasn't selected a cleanup model.
    /// Unrecognized compatible hosts use OpenAI's ID, not the first UI suggestion.
    static func defaultCleanupModel(for provider: CloudProviderKind, baseURL: String) -> String {
        switch provider {
        case .dashscope: return dashScopeCleanupModel
        case .gemini: return geminiCleanupModel
        case .openAICompatible:
            let host = baseURL.lowercased()
            if host.contains("groq.com") { return groqCleanupModel }
            if host.contains("siliconflow") { return siliconFlowCleanupModel }
            if host.contains("mistral.ai") { return mistralCleanupModel }
            return openAICleanupModel
        }
    }

    public static func activeVendorTab(for settings: VoketSettings) -> VendorTab {
        switch settings.asrProvider {
        case .gemini:
            return .gemini
        case .dashscope:
            return .dashscope
        case .openAICompatible:
            return settings.asrBaseURL.lowercased().contains("siliconflow") ? .siliconFlow : .otherCompatible
        }
    }

    public static func compatibleHost(for baseURL: String) -> CompatibleHostPreset {
        let lower = baseURL.lowercased()
        if lower.contains("groq.com") { return .groq }
        if lower.contains("mistral.ai") { return .mistral }
        if lower.contains("openai.com") { return .openAI }
        return .custom
    }

    public static func keyPlaceholder(for tab: VendorTab) -> String {
        switch tab {
        case .gemini: VoketL10n.tr("placeholder.key.gemini")
        case .dashscope: VoketL10n.tr("placeholder.key.dashscope")
        case .siliconFlow: VoketL10n.tr("placeholder.key.siliconflow")
        case .otherCompatible: VoketL10n.tr("placeholder.key.other")
        }
    }

    public static func keyPortalURL(for tab: VendorTab, compatibleHost: CompatibleHostPreset) -> URL? {
        switch tab {
        case .gemini:
            return URL(string: "https://aistudio.google.com/api-keys")
        case .dashscope:
            return URL(string: "https://bailian.console.aliyun.com/?tab=model#/api-key")
        case .siliconFlow:
            return URL(string: "https://cloud.siliconflow.cn/account/ak")
        case .otherCompatible:
            switch compatibleHost {
            case .groq: return URL(string: "https://console.groq.com/keys")
            case .mistral: return URL(string: "https://console.mistral.ai/api-keys")
            case .openAI: return URL(string: "https://platform.openai.com/api-keys")
            case .custom: return nil
            }
        }
    }

    public static func availableModes(for tab: VendorTab, compatibleHost: CompatibleHostPreset) -> [PipelineMode] {
        switch tab {
        case .gemini, .dashscope:
            return [.realtimeStreaming, .twoStage, .directMultimodal]
        case .siliconFlow:
            return [.twoStage]
        case .otherCompatible:
            return compatibleHost == .openAI ? [.twoStage, .directMultimodal] : [.twoStage]
        }
    }

    public static func modeLatencyHint(for mode: PipelineMode) -> String {
        switch mode {
        case .realtimeStreaming: VoketL10n.tr("mode.hint.realtime")
        case .twoStage: VoketL10n.tr("mode.hint.twostage")
        case .directMultimodal: VoketL10n.tr("mode.hint.direct")
        }
    }

    public static func suggestedASRModels(for provider: CloudProviderKind, baseURL: String, mode: PipelineMode) -> [String] {
        switch provider {
        case .gemini:
            switch mode {
            case .realtimeStreaming: return [geminiLiveModel]
            case .directMultimodal: return [geminiCleanupModel, geminiTwoStageCleanupModel, geminiASRModel]
            case .twoStage: return [geminiASRModel, geminiCleanupModel]
            }
        case .dashscope:
            switch mode {
            case .realtimeStreaming: return [dashScopeLiveModel, "qwen3-asr-flash-realtime"]
            case .directMultimodal: return [dashScopeDirectModel, dashScopeASRModel, "qwen3-asr-flash"]
            case .twoStage: return [dashScopeASRModel, "qwen3-asr-flash"]
            }
        case .openAICompatible:
            if mode == .directMultimodal {
                return [openAIDirectModel]
            }
            if baseURL.lowercased().contains("siliconflow") {
                return [siliconFlowASRModel, "TeleAI/TeleSpeechASR"]
            }
            switch compatibleHost(for: baseURL) {
            case .groq: return [groqASRModel, "whisper-large-v3"]
            case .mistral: return [mistralASRModel]
            case .openAI: return [openAIASRModel, "gpt-4o-transcribe"]
            case .custom: return [groqASRModel, siliconFlowASRModel, mistralASRModel, openAIASRModel]
            }
        }
    }

    public static func suggestedCleanupModels(for provider: CloudProviderKind, baseURL: String) -> [String] {
        switch provider {
        case .gemini:
            return [geminiCleanupModel, geminiTwoStageCleanupModel]
        case .dashscope:
            return [dashScopeCleanupModel, "qwen-plus", "qwen3.8-flash"]
        case .openAICompatible:
            if baseURL.lowercased().contains("siliconflow") {
                return [siliconFlowCleanupModel, "Qwen/Qwen2.5-32B-Instruct"]
            }
            switch compatibleHost(for: baseURL) {
            case .groq: return [groqCleanupModel, "qwen/qwen3.8-27b", "openai/gpt-oss-120b"]
            case .mistral: return [mistralCleanupModel, "mistral-small-latest"]
            case .openAI: return [openAICleanupModel]
            case .custom: return [siliconFlowCleanupModel, groqCleanupModel, openAICleanupModel]
            }
        }
    }

    public static func applyVendorTab(_ tab: VendorTab, to settings: inout VoketSettings) {
        switch tab {
        case .gemini:
            settings.applyPreset(.geminiLiveStream)
        case .dashscope:
            settings.applyPreset(.dashscopeLiveStream)
        case .siliconFlow:
            settings.applyPreset(.siliconFlowSenseVoice)
        case .otherCompatible:
            settings.applyPreset(.groqFast)
        }
    }

    public static func applyCompatibleHost(_ host: CompatibleHostPreset, to settings: inout VoketSettings) {
        switch host {
        case .groq:
            settings.applyPreset(.groqFast)
        case .mistral:
            // Choosing a host leaves the user's cleanup toggle alone.
            settings.applyMistralHost()
        case .openAI:
            settings.applyPreset(.openAI)
        case .custom:
            settings.pipelineMode = .twoStage
            settings.asrProvider = .openAICompatible
            if compatibleHost(for: settings.asrBaseURL) != .custom || activeVendorTab(for: settings) == .siliconFlow {
                settings.asrBaseURL = ""
                if settings.shareProviderForCleanup {
                    settings.cleanupBaseURL = ""
                }
            }
        }
    }

    public static func applyPipelineMode(_ newMode: PipelineMode, within tab: VendorTab, to settings: inout VoketSettings) {
        settings.pipelineMode = newMode
        switch tab {
        case .gemini:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = geminiLiveModel
            case .directMultimodal:
                settings.asrModel = geminiCleanupModel
            case .twoStage:
                settings.asrModel = geminiASRModel
                if settings.cleanupModel.isEmpty { settings.cleanupModel = geminiCleanupModel }
            }
        case .dashscope:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = dashScopeLiveModel
            case .directMultimodal:
                settings.asrModel = dashScopeDirectModel
            case .twoStage:
                settings.asrModel = dashScopeASRModel
                if settings.cleanupModel.isEmpty || settings.cleanupModel.lowercased() == "qwen-turbo" {
                    settings.cleanupModel = dashScopeCleanupModel
                }
            }
        case .siliconFlow:
            settings.pipelineMode = .twoStage
            settings.asrModel = siliconFlowASRModel
            if settings.cleanupModel.isEmpty { settings.cleanupModel = siliconFlowCleanupModel }
        case .otherCompatible:
            if newMode == .directMultimodal {
                settings.asrModel = openAIDirectModel
            } else if settings.asrModel.contains("audio-preview") || settings.asrModel.hasPrefix("gpt-audio") {
                settings.asrModel = openAIASRModel
            }
        }
    }

    /// Cycles cleanly through the pipeline modes supported by the active provider without hijacking vendors.
    public static func nextKeyboardMode(for settings: VoketSettings) -> PipelineMode {
        let tab = activeVendorTab(for: settings)
        let host = compatibleHost(for: settings.asrBaseURL)
        let modes = availableModes(for: tab, compatibleHost: host)
        guard !modes.isEmpty else { return settings.pipelineMode }
        guard let idx = modes.firstIndex(of: settings.pipelineMode) else {
            return modes[0]
        }
        return modes[(idx + 1) % modes.count]
    }

    /// Adjusts model IDs identically to the Host App when the user switches mode from the keyboard extension.
    public static func applyKeyboardModeSwitch(_ newMode: PipelineMode, to settings: inout VoketSettings) {
        if newMode == .realtimeStreaming && settings.asrProvider == .openAICompatible {
            settings.asrProvider = .gemini
            settings.asrBaseURL = CloudProviderKind.gemini.defaultBaseURL
        }
        let tab = activeVendorTab(for: settings)
        let host = compatibleHost(for: settings.asrBaseURL)
        let supported = availableModes(for: tab, compatibleHost: host)
        let effectiveMode = supported.contains(newMode) ? newMode : (supported.first ?? newMode)
        applyPipelineMode(effectiveMode, within: tab, to: &settings)
    }
}
