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
            case .realtimeStreaming: return ["gemini-transcribe-live-1"]
            case .directMultimodal: return ["gemini-3.5-flash-lite", "gemini-helium", "gemini-transcribe-1"]
            case .twoStage: return ["gemini-transcribe-1", "gemini-3.5-flash-lite"]
            }
        case .dashscope:
            switch mode {
            case .realtimeStreaming: return ["qwen-audio-4-asr-streaming", "qwen3-asr-flash-realtime"]
            case .directMultimodal: return ["qwen3-omni-flash", "qwen-audio-4-asr", "qwen3-asr-flash"]
            case .twoStage: return ["qwen-audio-4-asr", "qwen3-asr-flash"]
            }
        case .openAICompatible:
            if mode == .directMultimodal {
                return ["gpt-audio-1.5"]
            }
            let lower = baseURL.lowercased()
            if lower.contains("siliconflow") {
                return ["FunAudioLLM/SenseVoiceSmall", "TeleAI/TeleSpeechASR"]
            }
            if lower.contains("groq.com") {
                return ["whisper-large-v3-turbo", "whisper-large-v3"]
            }
            if lower.contains("mistral.ai") {
                return ["voxtral-mini-latest"]
            }
            if lower.contains("openai.com") {
                return ["gpt-4o-mini-transcribe", "gpt-4o-transcribe"]
            }
            return ["whisper-large-v3-turbo", "FunAudioLLM/SenseVoiceSmall", "voxtral-mini-latest", "gpt-4o-mini-transcribe"]
        }
    }

    public static func suggestedCleanupModels(for provider: CloudProviderKind, baseURL: String) -> [String] {
        switch provider {
        case .gemini:
            return ["gemini-3.5-flash-lite", "gemini-helium"]
        case .dashscope:
            return ["qwen-flash", "qwen-plus", "qwen3.8-flash"]
        case .openAICompatible:
            let lower = baseURL.lowercased()
            if lower.contains("siliconflow") {
                return ["Qwen/Qwen2.5-7B-Instruct", "Qwen/Qwen2.5-32B-Instruct"]
            }
            if lower.contains("groq.com") {
                return ["openai/gpt-oss-20b", "qwen/qwen3.8-27b", "openai/gpt-oss-120b"]
            }
            if lower.contains("mistral.ai") {
                return ["ministral-8b-latest", "mistral-small-latest"]
            }
            if lower.contains("openai.com") {
                return ["gpt-4o-mini"]
            }
            return ["Qwen/Qwen2.5-7B-Instruct", "openai/gpt-oss-20b", "gpt-4o-mini"]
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
            settings.pipelineMode = .twoStage
            settings.asrProvider = .openAICompatible
            settings.asrBaseURL = "https://api.mistral.ai/v1"
            settings.asrModel = "voxtral-mini-latest"
            settings.shareProviderForCleanup = true
            settings.cleanupProvider = .openAICompatible
            settings.cleanupBaseURL = "https://api.mistral.ai/v1"
            settings.cleanupModel = "ministral-8b-latest"
        case .openAI:
            settings.applyPreset(.openAI)
        case .custom:
            settings.pipelineMode = .twoStage
            settings.asrProvider = .openAICompatible
            if settings.asrBaseURL.contains("groq.com")
                || settings.asrBaseURL.contains("mistral.ai")
                || settings.asrBaseURL.contains("openai.com")
                || settings.asrBaseURL.contains("siliconflow") {
                settings.asrBaseURL = ""
            }
        }
    }

    public static func applyPipelineMode(_ newMode: PipelineMode, within tab: VendorTab, to settings: inout VoketSettings) {
        settings.pipelineMode = newMode
        switch tab {
        case .gemini:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = "gemini-transcribe-live-1"
            case .directMultimodal:
                settings.asrModel = "gemini-3.5-flash-lite"
            case .twoStage:
                settings.asrModel = "gemini-transcribe-1"
                settings.enableCleanupInTwoStage = true
                if settings.cleanupModel.isEmpty { settings.cleanupModel = "gemini-3.5-flash-lite" }
            }
        case .dashscope:
            switch newMode {
            case .realtimeStreaming:
                settings.asrModel = "qwen-audio-4-asr-streaming"
            case .directMultimodal:
                settings.asrModel = "qwen3-omni-flash"
            case .twoStage:
                settings.asrModel = "qwen-audio-4-asr"
                settings.enableCleanupInTwoStage = true
                if settings.cleanupModel.isEmpty || settings.cleanupModel.lowercased() == "qwen-turbo" {
                    settings.cleanupModel = "qwen-flash"
                }
            }
        case .siliconFlow:
            settings.pipelineMode = .twoStage
            settings.asrModel = "FunAudioLLM/SenseVoiceSmall"
            settings.cleanupModel = "Qwen/Qwen2.5-7B-Instruct"
        case .otherCompatible:
            if newMode == .directMultimodal {
                settings.asrModel = "gpt-audio-1.5"
            } else if settings.asrModel.contains("audio-preview") || settings.asrModel.hasPrefix("gpt-audio") {
                settings.asrModel = "gpt-4o-mini-transcribe"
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

    /// Adjusts model IDs safely when the user switches mode from the keyboard extension.
    public static func applyKeyboardModeSwitch(_ newMode: PipelineMode, to settings: inout VoketSettings) {
        settings.pipelineMode = newMode
        let lowerModel = settings.asrModel.lowercased()
        switch newMode {
        case .realtimeStreaming:
            if settings.asrProvider == .openAICompatible {
                settings.asrProvider = .gemini
                settings.asrBaseURL = CloudProviderKind.gemini.defaultBaseURL
                settings.asrModel = "gemini-transcribe-live-1"
            } else if settings.asrProvider == .gemini && !lowerModel.contains("live") {
                settings.asrModel = "gemini-transcribe-live-1"
            } else if settings.asrProvider == .dashscope && !lowerModel.contains("streaming") && !lowerModel.contains("realtime") {
                settings.asrModel = "qwen-audio-4-asr-streaming"
            }
        case .directMultimodal:
            if settings.asrProvider == .gemini && lowerModel.contains("live") {
                settings.asrModel = "gemini-3.5-flash-lite"
            } else if settings.asrProvider == .dashscope && (lowerModel.contains("streaming") || lowerModel.contains("realtime")) {
                settings.asrModel = "qwen3-omni-flash"
            } else if settings.asrProvider == .openAICompatible && settings.asrBaseURL.lowercased().contains("openai.com") {
                settings.asrModel = "gpt-audio-1.5"
            }
        case .twoStage:
            if settings.asrProvider == .gemini && lowerModel.contains("live") {
                settings.asrModel = "gemini-transcribe-1"
            } else if settings.asrProvider == .dashscope && (lowerModel.contains("streaming") || lowerModel.contains("realtime")) {
                settings.asrModel = "qwen-audio-4-asr"
            } else if settings.asrProvider == .openAICompatible && (lowerModel.contains("audio-preview") || lowerModel.hasPrefix("gpt-audio")) {
                settings.asrModel = "gpt-4o-mini-transcribe"
            }
        }
    }
}
