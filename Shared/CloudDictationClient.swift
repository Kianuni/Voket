import Foundation

public enum CloudDictationError: LocalizedError, Equatable, Sendable {
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case emptyAudio
    case httpError(statusCode: Int, message: String)
    case emptyResponse
    case networkFailure(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            "未配置 \(provider) API Key，请先在 Voket App 中填写。"
        case .invalidEndpoint(let raw):
            "接口地址无效：\(raw)"
        case .emptyAudio:
            "未检测到有效人声，请靠近麦克风重试。"
        case .httpError(let code, let message):
            Self.friendlyHTTPError(statusCode: code, detail: message)
        case .emptyResponse:
            "云端返回为空，请重试或检查模型名。"
        case .networkFailure(let detail):
            "网络请求失败：\(detail)"
        }
    }

    private static func friendlyHTTPError(statusCode: Int, detail: String) -> String {
        let concise = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = concise.isEmpty ? "" : "（\(String(concise.prefix(100)))）"
        switch statusCode {
        case 401, 403:
            return "API Key 无效或无权限 (\(statusCode))\(suffix)"
        case 404:
            return "模型名或接口路径不存在 (404)\(suffix)"
        case 429:
            return "请求频率或额度受限 (429)\(suffix)"
        case 500...599:
            return "云端服务暂时异常 (\(statusCode))\(suffix)"
        default:
            return "请求失败 (\(statusCode))\(suffix)"
        }
    }
}

public struct TokenUsage: Codable, Equatable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let thoughtTokens: Int
    public let totalTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0, thoughtTokens: Int = 0, totalTokens: Int = 0) {
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.thoughtTokens = max(0, thoughtTokens)
        let computed = self.inputTokens + self.outputTokens + self.thoughtTokens
        self.totalTokens = totalTokens > 0 ? totalTokens : computed
    }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            thoughtTokens: lhs.thoughtTokens + rhs.thoughtTokens,
            totalTokens: lhs.totalTokens + rhs.totalTokens
        )
    }

    public static func combine(_ lhs: TokenUsage?, _ rhs: TokenUsage?) -> TokenUsage? {
        switch (lhs, rhs) {
        case (nil, nil): return nil
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (let a?, let b?): return a + b
        }
    }
}

public struct CloudTextResponse: Equatable, Sendable {
    public let text: String
    public let usage: TokenUsage?

    public init(text: String, usage: TokenUsage? = nil) {
        self.text = text
        self.usage = usage
    }
}

/// Ephemeral, no-cache, no-cookie, no-redirect URLSession factory to keep API keys and audio strictly isolated.
public enum VoketURLSessionFactory {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let delegate = NoRedirectDelegate()

    public static let sharedEphemeral: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()
}

/// Pure URLSession HTTP client supporting Alibaba DashScope, Google Gemini Interactions API, and OpenAI-compatible/Groq endpoints.
public struct CloudDictationClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = VoketURLSessionFactory.sharedEphemeral) {
        self.session = session
    }

    // MARK: - Public High-Level Calls

    /// Warms up TCP + TLS + HTTP/2 connection pool while the user is speaking so post-stop upload pays 0 ms handshake cost.
    public func prewarmConnection(baseURL: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else { return }
        comps.path = "/"
        comps.query = nil
        guard let rootURL = comps.url else { return }
        var req = URLRequest(url: rootURL, timeoutInterval: 5)
        req.httpMethod = "HEAD"
        let s = session
        Task.detached(priority: .utility) {
            _ = try? await s.data(for: req)
        }
    }

    /// Single-pass multimodal call: sends compact M4A/WAV audio + cleanup instruction directly and returns final polished text.
    public func directAudioToText(
        audio: EncodedAudioPayload,
        wavFallback: Data,
        provider: CloudProviderKind,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        vocabulary: [String],
        languageHint: String,
        smartMode: Bool = true,
        sourceText: String? = nil,
        timeoutSeconds: Double
    ) async throws -> CloudTextResponse {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudDictationError.missingAPIKey(provider.shortName(forBaseURL: baseURL)) }
        let effectiveModel = Self.migratedModel(for: provider, baseURL: baseURL, model: model)
        let useStreamingSSE = (provider == .dashscope && Self.requiresStreamingChatAudio(effectiveModel))
        let request: URLRequest
        switch provider {
        case .gemini:
            if Self.isGeminiDedicatedTranscribeModel(effectiveModel) {
                request = try Self.makeGeminiTranscribeRequest(
                    audioData: audio.data,
                    mimeType: audio.mimeType,
                    baseURL: baseURL,
                    model: effectiveModel,
                    apiKey: key,
                    smartMode: smartMode,
                    vocabulary: vocabulary,
                    languageHint: languageHint,
                    sourceText: sourceText,
                    timeoutSeconds: timeoutSeconds
                )
            } else {
                request = try Self.makeGeminiDirectAudioRequest(
                    audioData: audio.data,
                    mimeType: audio.mimeType,
                    baseURL: baseURL,
                    model: effectiveModel,
                    apiKey: key,
                    systemPrompt: systemPrompt,
                    timeoutSeconds: timeoutSeconds
                )
            }

        case .dashscope:
            if Self.isDashScopeDedicatedASRModel(effectiveModel) {
                request = try Self.makeDashScopeASRRequest(
                    audioData: wavFallback,
                    mimeType: "audio/wav",
                    baseURL: baseURL,
                    model: effectiveModel,
                    apiKey: key,
                    vocabulary: vocabulary,
                    languageHint: languageHint,
                    timeoutSeconds: timeoutSeconds
                )
            } else {
                request = try Self.makeOpenAIChatAudioRequest(
                    wavData: wavFallback,
                    baseURL: Self.dashScopeCompatibleBaseURL(baseURL),
                    model: effectiveModel,
                    apiKey: key,
                    systemPrompt: systemPrompt,
                    useDataURI: true,
                    streamSSE: useStreamingSSE,
                    timeoutSeconds: timeoutSeconds
                )
            }

        case .openAICompatible:
            request = try Self.makeOpenAIChatAudioRequest(
                wavData: wavFallback,
                baseURL: baseURL,
                model: effectiveModel,
                apiKey: key,
                systemPrompt: systemPrompt,
                useDataURI: false,
                streamSSE: false,
                timeoutSeconds: timeoutSeconds
            )
        }

        let responseData = try await perform(request, modelLabel: effectiveModel)
        if useStreamingSSE {
            let parsed = try Self.parseOpenAIChatSSEResponse(responseData)
            return CloudTextResponse(text: Self.cleanSenseVoiceTags(parsed.text), usage: parsed.usage)
        }
        let text = Self.cleanSenseVoiceTags(
            try Self.parseText(from: responseData, provider: provider, isDashScopeNativeASR: provider == .dashscope && Self.isDashScopeDedicatedASRModel(effectiveModel))
        )
        return CloudTextResponse(text: text, usage: Self.parseTokenUsage(from: responseData))
    }

    /// Dedicated ASR call (Stage 1 of two-stage pipeline, supporting SenseVoiceSmall / Whisper V3 Turbo / Voxtral / Qwen-Audio-4 / Gemini Transcribe 1).
    public func transcribeAudio(
        audio: EncodedAudioPayload,
        wavFallback: Data? = nil,
        provider: CloudProviderKind,
        baseURL: String,
        model: String,
        apiKey: String,
        vocabulary: [String],
        languageHint: String,
        timeoutSeconds: Double
    ) async throws -> CloudTextResponse {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudDictationError.missingAPIKey(provider.shortName(forBaseURL: baseURL)) }
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)

        let request: URLRequest
        switch provider {
        case .dashscope:
            request = try Self.makeDashScopeASRRequest(
                audioData: wavFallback ?? audio.data,
                mimeType: wavFallback != nil ? "audio/wav" : audio.mimeType,
                baseURL: baseURL,
                model: modelName,
                apiKey: key,
                vocabulary: vocabulary,
                languageHint: languageHint,
                timeoutSeconds: timeoutSeconds
            )

        case .gemini:
            if Self.isGeminiDedicatedTranscribeModel(modelName) {
                request = try Self.makeGeminiTranscribeRequest(
                    audioData: audio.data,
                    mimeType: audio.mimeType,
                    baseURL: baseURL,
                    model: modelName,
                    apiKey: key,
                    smartMode: false,
                    vocabulary: vocabulary,
                    languageHint: languageHint,
                    timeoutSeconds: timeoutSeconds
                )
            } else {
                let vocabLine = vocabulary.isEmpty ? "" : "\n优先参考词表：\(vocabulary.prefix(200).joined(separator: "、"))"
                let rawASRPrompt = "请逐字准确转写以下语音内容，保留原意和标点，不要解释、不要回答问题，只输出转写文本。若只有静音或噪音则输出空字符串。\(vocabLine)"
                request = try Self.makeGeminiDirectAudioRequest(
                    audioData: audio.data,
                    mimeType: audio.mimeType,
                    baseURL: baseURL,
                    model: modelName,
                    apiKey: key,
                    systemPrompt: rawASRPrompt,
                    timeoutSeconds: timeoutSeconds
                )
            }

        case .openAICompatible:
            request = try Self.makeOpenAITranscriptionMultipartRequest(
                audioData: audio.data,
                fileExtension: audio.fileExtension,
                mimeType: audio.mimeType,
                baseURL: baseURL,
                model: modelName,
                apiKey: key,
                vocabulary: vocabulary,
                languageHint: languageHint,
                timeoutSeconds: timeoutSeconds
            )
        }

        let responseData = try await perform(request, modelLabel: modelName)
        let usage = Self.parseTokenUsage(from: responseData)
        if provider == .openAICompatible {
            let text = Self.cleanSenseVoiceTags(try Self.parseOpenAITranscriptionResponse(responseData))
            return CloudTextResponse(text: text, usage: usage)
        }
        let text = Self.cleanSenseVoiceTags(
            try Self.parseText(from: responseData, provider: provider, isDashScopeNativeASR: provider == .dashscope)
        )
        return CloudTextResponse(text: text, usage: usage)
    }

    /// Stage 2 LLM text cleanup call.
    public func polishTranscript(
        transcript: String,
        provider: CloudProviderKind,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        timeoutSeconds: Double
    ) async throws -> CloudTextResponse {
        let trimmedInput = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return CloudTextResponse(text: "", usage: nil) }

        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudDictationError.missingAPIKey(provider.displayName) }
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)

        let effectiveModel = Self.migratedModel(for: provider, baseURL: baseURL, model: modelName)
        let useStreamingSSE = (provider == .dashscope && Self.requiresStreamingChatAudio(effectiveModel))

        let request: URLRequest
        switch provider {
        case .gemini:
            request = try Self.makeGeminiTextCleanupRequest(
                transcript: trimmedInput,
                baseURL: baseURL,
                model: effectiveModel,
                apiKey: key,
                systemPrompt: systemPrompt,
                timeoutSeconds: timeoutSeconds
            )

        case .dashscope:
            request = try Self.makeOpenAIChatTextRequest(
                transcript: trimmedInput,
                baseURL: Self.dashScopeCompatibleBaseURL(baseURL),
                model: effectiveModel,
                apiKey: key,
                systemPrompt: systemPrompt,
                disableThinking: Self.isDashScopeThinkingCapableModel(effectiveModel),
                streamSSE: useStreamingSSE,
                timeoutSeconds: timeoutSeconds
            )

        case .openAICompatible:
            request = try Self.makeOpenAIChatTextRequest(
                transcript: trimmedInput,
                baseURL: baseURL,
                model: effectiveModel,
                apiKey: key,
                systemPrompt: systemPrompt,
                timeoutSeconds: timeoutSeconds
            )
        }

        let responseData = try await perform(request, modelLabel: effectiveModel)
        if useStreamingSSE {
            return try Self.parseOpenAIChatSSEResponse(responseData)
        }
        let text = try Self.parseText(from: responseData, provider: provider, isDashScopeNativeASR: false)
        return CloudTextResponse(text: text, usage: Self.parseTokenUsage(from: responseData))
    }

    /// Lightweight connectivity check invoked from the Host App settings screen.
    public func testConnectivity(settings: VoketSettings, keys: ResolvedAPIKeys) async throws -> String {
        if settings.pipelineMode == .realtimeStreaming {
            switch settings.asrProvider {
            case .gemini:
                let model = settings.asrModel.isEmpty ? "gemini-transcribe-live-1" : settings.asrModel
                return try await GeminiLiveTranscribeSession.testHandshake(
                    baseURL: settings.asrBaseURL,
                    model: model,
                    apiKey: keys.asrKey,
                    timeoutSeconds: min(settings.timeoutSeconds, 12)
                )
            case .dashscope:
                let model = settings.asrModel.isEmpty ? "qwen3-asr-flash-realtime" : settings.asrModel
                return try await DashScopeLiveTranscribeSession.testHandshake(
                    baseURL: settings.asrBaseURL,
                    model: model,
                    apiKey: keys.asrKey,
                    timeoutSeconds: min(settings.timeoutSeconds, 12)
                )
            case .openAICompatible:
                throw CloudDictationError.invalidEndpoint("实时流式 WebSocket 当前支持 Google Gemini 与阿里云百炼；硅基流动/Groq 请选择两段式或单次直出。")
            }
        }

        let targetProvider: CloudProviderKind
        let targetBaseURL: String
        let targetModel: String
        let targetKey: String

        if settings.pipelineMode == .directMultimodal && !Self.isDedicatedASRModel(settings.asrModel, provider: settings.asrProvider) {
            targetProvider = settings.asrProvider
            targetBaseURL = settings.asrBaseURL
            targetModel = settings.asrModel
            targetKey = keys.asrKey
        } else if settings.enableCleanupInTwoStage && !settings.cleanupModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            targetProvider = settings.effectiveCleanupProvider
            targetBaseURL = settings.effectiveCleanupBaseURL
            targetModel = settings.cleanupModel
            targetKey = keys.cleanupKey
        } else {
            let silentPCM = Data(count: WAVEncoder.sampleRate) // 0.5s Int16 silence
            let payload = WAVEncoder.encodeCompactUploadPayload(pcmData: silentPCM)
            let wavData = payload.fileExtension == "wav" ? payload.data : WAVEncoder.encodeWAV(pcmData: silentPCM)
            _ = try await transcribeAudio(
                audio: payload,
                wavFallback: wavData,
                provider: settings.asrProvider,
                baseURL: settings.asrBaseURL,
                model: settings.asrModel,
                apiKey: keys.asrKey,
                vocabulary: [],
                languageHint: settings.languageHint,
                timeoutSeconds: min(settings.timeoutSeconds, 20)
            )
            return "ASR 接口连接正常 (\(settings.asrModel))"
        }

        let reply = try await polishTranscript(
            transcript: "连通性测试，请直接回复OK",
            provider: targetProvider,
            baseURL: targetBaseURL,
            model: targetModel,
            apiKey: targetKey,
            systemPrompt: "只回复 OK，不要添加任何其他内容。",
            timeoutSeconds: min(settings.timeoutSeconds, 20)
        )
        let tokSuffix = reply.usage.map { " · \($0.totalTokens) tok" } ?? ""
        return "连接成功 (\(targetModel))：\(reply.text.prefix(24))\(tokSuffix)"
    }

    // MARK: - Request Builders (Internal Static for Unit Testing)

    static func isGeminiDedicatedTranscribeModel(_ model: String) -> Bool {
        model.lowercased().contains("transcribe")
    }

    /// Maps retired/restricted legacy aliases across providers to active production replacements.
    static func migratedModel(for provider: CloudProviderKind, baseURL: String, model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch provider {
        case .dashscope:
            return migratedDashScopeModel(trimmed)
        case .gemini:
            if lower == "gemini-3.5-transcribe-live" {
                return "gemini-transcribe-live-1"
            }
            return trimmed
        case .openAICompatible:
            let host = baseURL.lowercased()
            if host.contains("groq.com")
                && (lower == "llama-3.3-70b-versatile" || lower == "llama-3.1-8b-instant") {
                return "openai/gpt-oss-20b"
            }
            if lower == "gpt-4o-mini-audio-preview" || lower == "gpt-4o-audio-preview" {
                return "gpt-audio-1.5"
            }
            return trimmed
        }
    }

    /// Maps retired DashScope legacy aliases (`qwen-turbo`, `qwen-omni-turbo`) to active fast replacements.
    static func migratedDashScopeModel(_ model: String) -> String {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "qwen-turbo", "qwen-turbo-latest":
            return "qwen-flash"
        case "qwen-omni-turbo", "qwen-omni-turbo-latest":
            return "qwen3-omni-flash"
        default:
            return model.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// DashScope Qwen-Omni family (`qwen3-omni-flash`, `qwen3.5-omni-flash`, etc.) requires `stream: true` on OpenAI-compatible chat completions.
    static func requiresStreamingChatAudio(_ model: String) -> Bool {
        model.lowercased().contains("omni")
    }

    static func isDashScopeThinkingCapableModel(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.contains("qwen-flash")
            || lower.contains("qwen-plus")
            || lower.contains("qwen3")
            || lower.contains("qwen4")
    }

    static func isDashScopeDedicatedASRModel(_ model: String) -> Bool {
        model.lowercased().contains("-asr")
    }

    static func isDedicatedASRModel(_ model: String, provider: CloudProviderKind) -> Bool {
        switch provider {
        case .gemini: return isGeminiDedicatedTranscribeModel(model)
        case .dashscope: return isDashScopeDedicatedASRModel(model)
        case .openAICompatible:
            let lower = model.lowercased()
            return lower.contains("whisper")
                || lower.contains("transcribe")
                || lower.contains("sensevoice")
                || lower.contains("telespeech")
                || lower.contains("funasr")
                || lower.contains("paraformer")
                || lower.contains("voxtral")
        }
    }

    static func normalizedBaseURL(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? fallback : trimmed
        return effective.hasSuffix("/") ? String(effective.dropLast()) : effective
    }

    /// Supports standard DashScope domains (`dashscope.aliyuncs.com` / `dashscope-intl.aliyuncs.com`),
    /// regional workspace MaaS domains (`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`), or bare workspace IDs.
    static func normalizedDashScopeBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return CloudProviderKind.dashscope.defaultBaseURL
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        let lower = trimmed.lowercased()
        if !lower.contains("://") {
            if !lower.contains(".") && lower.range(of: #"^[a-z0-9][a-z0-9-]{1,62}$"#, options: .regularExpression) != nil {
                return "https://\(lower).cn-beijing.maas.aliyuncs.com"
            }
            return "https://\(trimmed)"
        }
        return trimmed
    }

    static func dashScopeCompatibleBaseURL(_ raw: String) -> String {
        let base = normalizedDashScopeBaseURL(raw)
        if base.hasSuffix("/compatible-mode/v1") {
            return base
        }
        return "\(base)/compatible-mode/v1"
    }

    static func geminiInteractionsURL(baseURL: String, apiVersion: String) throws -> URL {
        let base = normalizedBaseURL(baseURL, fallback: CloudProviderKind.gemini.defaultBaseURL)
        let urlString: String
        if base.hasSuffix("/interactions") {
            urlString = base
        } else if base.hasSuffix("/v1") || base.hasSuffix("/v1beta") {
            urlString = "\(base)/interactions"
        } else {
            urlString = "\(base)/\(apiVersion)/interactions"
        }
        guard let url = URL(string: urlString) else {
            throw CloudDictationError.invalidEndpoint(urlString)
        }
        return url
    }

    /// Chooses the lowest supported thinking level for fast, low-cost speech cleanup.
    /// `gemini-helium` and `gemini-3.5-flash-lite` support `"minimal"`; `gemini-4-*` and `gemini-3.8-flash` bottom out at `"low"`.
    static func preferredGeminiThinkingLevel(for model: String) -> String? {
        let lower = model.lowercased()
        if isGeminiDedicatedTranscribeModel(lower) {
            return nil
        }
        if lower.contains("gemini-4-") || lower.contains("gemini-3.8-flash") {
            return "low"
        }
        return "minimal"
    }

    static func makeGeminiDirectAudioRequest(
        audioData: Data,
        mimeType: String = "audio/wav",
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        let url = try geminiInteractionsURL(baseURL: baseURL, apiVersion: "v1")
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        var payload: [String: Any] = [
            "model": model,
            "system_instruction": systemPrompt,
            "store": false,
            "input": [
                [
                    "type": "text",
                    "text": "请听这段语音并严格按系统指令直接输出整理后的纯文本。如果只有静音或无意义噪音，输出空字符串。",
                ],
                [
                    "type": "audio",
                    "data": audioData.base64EncodedString(),
                    "mime_type": mimeType,
                ],
            ],
        ]
        if let thinkingLevel = preferredGeminiThinkingLevel(for: model) {
            payload["generation_config"] = [
                "thinking_level": thinkingLevel,
            ]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    static func makeGeminiTranscribeRequest(
        audioData: Data,
        mimeType: String = "audio/wav",
        baseURL: String,
        model: String,
        apiKey: String,
        smartMode: Bool,
        vocabulary: [String],
        languageHint: String,
        sourceText: String? = nil,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        // Dedicated Gemini speech-to-text models (gemini-transcribe-1) require v1beta Interactions API.
        let url = try geminiInteractionsURL(baseURL: baseURL, apiVersion: "v1beta")
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let trimmedSource = sourceText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modeValue: Any
        if !trimmedSource.isEmpty {
            modeValue = [
                "type": "smart",
                "source_text": trimmedSource,
            ]
        } else if smartMode {
            modeValue = "smart"
        } else {
            modeValue = ["type": "verbatim"]
        }

        var transcriptionConfig: [String: Any] = [
            "mode": modeValue,
        ]
        if !vocabulary.isEmpty {
            transcriptionConfig["custom_vocabulary"] = Array(vocabulary.prefix(1000))
        }
        let bcp47 = mapLanguageToBCP47(languageHint)
        if !bcp47.isEmpty {
            transcriptionConfig["language_codes"] = [bcp47]
        }

        // `gemini-transcribe-1` explicitly lists `audio/m4a` rather than `audio/mp4`
        let normalizedMime = (mimeType.lowercased() == "audio/mp4") ? "audio/m4a" : mimeType

        let payload: [String: Any] = [
            "model": model,
            "store": false,
            "input": [
                [
                    "type": "audio",
                    "data": audioData.base64EncodedString(),
                    "mime_type": normalizedMime,
                ],
            ],
            "generation_config": [
                "transcription_config": transcriptionConfig,
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    static func makeGeminiTextCleanupRequest(
        transcript: String,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        let url = try geminiInteractionsURL(baseURL: baseURL, apiVersion: "v1")
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        var payload: [String: Any] = [
            "model": model,
            "system_instruction": systemPrompt,
            "store": false,
            "input": transcript,
        ]
        if let thinkingLevel = preferredGeminiThinkingLevel(for: model) {
            payload["generation_config"] = [
                "thinking_level": thinkingLevel,
            ]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    static func makeDashScopeASRRequest(
        audioData: Data,
        mimeType: String = "audio/wav",
        baseURL: String,
        model: String,
        apiKey: String,
        vocabulary: [String],
        languageHint: String,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        var base = normalizedDashScopeBaseURL(baseURL)
        if base.hasSuffix("/compatible-mode/v1") {
            base = String(base.dropLast("/compatible-mode/v1".count))
        }
        let urlString = base.hasSuffix("/multimodal-generation/generation")
            ? base
            : "\(base)/api/v1/services/aigc/multimodal-generation/generation"
        guard let url = URL(string: urlString) else {
            throw CloudDictationError.invalidEndpoint(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("disable", forHTTPHeaderField: "X-DashScope-SSE")

        var messages: [[String: Any]] = []
        if !vocabulary.isEmpty {
            messages.append([
                "role": "system",
                "content": [
                    ["text": vocabulary.prefix(200).joined(separator: " ")],
                ],
            ])
        }
        messages.append([
            "role": "user",
            "content": [
                ["audio": "data:\(mimeType);base64,\(audioData.base64EncodedString())"],
            ],
        ])

        var asrOptions: [String: Any] = [
            "enable_itn": true,
        ]
        let lang = languageHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lang.isEmpty, lang != "auto" {
            asrOptions["language"] = lang.components(separatedBy: "-").first ?? lang
        }

        let payload: [String: Any] = [
            "model": model,
            "input": [
                "messages": messages,
            ],
            "parameters": [
                "result_format": "message",
                "asr_options": asrOptions,
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    static func makeOpenAITranscriptionMultipartRequest(
        audioData: Data,
        fileExtension: String = "wav",
        mimeType: String = "audio/wav",
        baseURL: String,
        model: String,
        apiKey: String,
        vocabulary: [String],
        languageHint: String,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        let base = normalizedBaseURL(baseURL, fallback: CloudProviderKind.openAICompatible.defaultBaseURL)
        let urlString = base.hasSuffix("/audio/transcriptions") ? base : "\(base)/audio/transcriptions"
        guard let url = URL(string: urlString) else {
            throw CloudDictationError.invalidEndpoint(urlString)
        }

        let boundary = "VoketBoundary-\(UUID().uuidString)"
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, value: String) {
            body.append("--\(boundary)\r\n".utf8Data)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8Data)
            body.append("\(value)\r\n".utf8Data)
        }

        appendField("model", value: model)

        // SiliconFlow SenseVoiceSmall only expects `file` and `model` (extra unknown fields can 400 on strict gateways)
        let isSenseVoice = model.lowercased().contains("sensevoice") || model.lowercased().contains("telespeech")
        if !isSenseVoice {
            appendField("response_format", value: "json")
            let lang = languageHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lang.isEmpty, lang != "auto" {
                appendField("language", value: lang.components(separatedBy: "-").first ?? lang)
            }
            if !vocabulary.isEmpty {
                appendField("prompt", value: vocabulary.prefix(100).joined(separator: ", "))
            }
        }

        body.append("--\(boundary)\r\n".utf8Data)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"dictation.\(fileExtension)\"\r\n".utf8Data)
        body.append("Content-Type: \(mimeType)\r\n\r\n".utf8Data)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".utf8Data)

        request.httpBody = body
        return request
    }

    static func makeOpenAIChatAudioRequest(
        wavData: Data,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        useDataURI: Bool,
        streamSSE: Bool = false,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        let base = normalizedBaseURL(baseURL, fallback: CloudProviderKind.openAICompatible.defaultBaseURL)
        let urlString = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: urlString) else {
            throw CloudDictationError.invalidEndpoint(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if streamSSE {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }

        let b64 = wavData.base64EncodedString()
        let audioPayload: [String: Any] = [
            "data": useDataURI ? "data:audio/wav;base64,\(b64)" : b64,
            "format": "wav",
        ]

        var payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": [
                [
                    "role": "system",
                    "content": systemPrompt,
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "text",
                            "text": "请听这段语音并直接输出整理后的纯文本。",
                        ],
                        [
                            "type": "input_audio",
                            "input_audio": audioPayload,
                        ],
                    ],
                ],
            ],
        ]
        if streamSSE {
            payload["stream"] = true
            payload["stream_options"] = ["include_usage": true]
            payload["modalities"] = ["text"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    static func makeOpenAIChatTextRequest(
        transcript: String,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        disableThinking: Bool = false,
        streamSSE: Bool = false,
        timeoutSeconds: Double
    ) throws -> URLRequest {
        let base = normalizedBaseURL(baseURL, fallback: CloudProviderKind.openAICompatible.defaultBaseURL)
        let urlString = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: urlString) else {
            throw CloudDictationError.invalidEndpoint(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if streamSSE {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }

        var payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": transcript],
            ],
        ]
        if disableThinking {
            payload["enable_thinking"] = false
        }
        if streamSSE {
            payload["stream"] = true
            payload["stream_options"] = ["include_usage": true]
            payload["modalities"] = ["text"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return request
    }

    // MARK: - Response Parsers (Internal Static for Unit Testing)

    static func parseText(from data: Data, provider: CloudProviderKind, isDashScopeNativeASR: Bool) throws -> String {
        switch provider {
        case .gemini:
            return try parseGeminiInteractionsResponse(data)
        case .dashscope:
            if isDashScopeNativeASR {
                return try parseDashScopeMultimodalResponse(data)
            }
            return try parseOpenAIChatResponse(data)
        case .openAICompatible:
            return try parseOpenAIChatResponse(data)
        }
    }

    static func parseGeminiInteractionsResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudDictationError.emptyResponse
        }

        // 1. Current Interactions API steps schema: trailing `model_output` steps -> `content` text items
        if let steps = json["steps"] as? [[String: Any]] {
            var chunks: [String] = []
            for step in steps where (step["type"] as? String) == "model_output" {
                if let content = step["content"] as? [[String: Any]] {
                    for part in content {
                        if let text = part["text"] as? String, !text.isEmpty {
                            chunks.append(text)
                        }
                    }
                }
            }
            if !chunks.isEmpty {
                return chunks.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 2. Legacy Interactions API flat `outputs` schema
        if let outputs = json["outputs"] as? [[String: Any]] {
            let texts = outputs.compactMap { item -> String? in
                guard (item["type"] as? String) == "text" || item["type"] == nil else { return nil }
                return item["text"] as? String
            }
            if !texts.isEmpty {
                return texts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 3. Fallback for `generateContent`-style proxies (`candidates[0].content.parts`)
        if let candidates = json["candidates"] as? [[String: Any]],
           let content = candidates.first?["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]] {
            let texts = parts.compactMap { part -> String? in
                if let t = part["text"] as? String { return t }
                if let at = part["audio_transcription"] as? [String: Any], let t = at["text"] as? String { return t }
                return nil
            }
            if !texts.isEmpty {
                return texts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return ""
    }

    static func parseDashScopeMultimodalResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = json["output"] as? [String: Any]
        else {
            throw CloudDictationError.emptyResponse
        }

        if let choices = output["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any] {
            if let contentArray = message["content"] as? [[String: Any]] {
                let texts = contentArray.compactMap { $0["text"] as? String }
                if !texts.isEmpty {
                    return texts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if let contentString = message["content"] as? String {
                return contentString.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if let text = output["text"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    static func parseOpenAITranscriptionResponse(_ data: Data) throws -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = json["text"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let raw = String(data: data, encoding: .utf8) {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw CloudDictationError.emptyResponse
    }

    static func parseOpenAIChatResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else {
            throw CloudDictationError.emptyResponse
        }

        if let text = message["content"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let parts = message["content"] as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }
            return texts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    /// Parses Server-Sent Events (`text/event-stream`) returned by OpenAI-compatible streaming models such as DashScope `qwen3-omni-flash`.
    static func parseOpenAIChatSSEResponse(_ data: Data) throws -> CloudTextResponse {
        guard let raw = String(data: data, encoding: .utf8) else {
            throw CloudDictationError.emptyResponse
        }
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRaw.hasPrefix("{") {
            let text = try parseOpenAIChatResponse(data)
            return CloudTextResponse(text: text, usage: parseTokenUsage(from: data))
        }

        var parts: [String] = []
        var usage: TokenUsage?
        var sawAnyChunk = false

        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let payloadStr = trimmed.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            guard !payloadStr.isEmpty, payloadStr != "[DONE]" else { continue }
            guard let chunkData = payloadStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any]
            else { continue }

            sawAnyChunk = true
            if let chunkUsage = parseTokenUsage(from: chunkData) {
                usage = chunkUsage
            }
            if let choices = json["choices"] as? [[String: Any]],
               let first = choices.first {
                if let delta = first["delta"] as? [String: Any] {
                    if let content = delta["content"] as? String {
                        parts.append(content)
                    } else if let contentArr = delta["content"] as? [[String: Any]] {
                        for item in contentArr {
                            if let t = item["text"] as? String { parts.append(t) }
                        }
                    }
                } else if let message = first["message"] as? [String: Any],
                          let content = message["content"] as? String {
                    parts.append(content)
                }
            }
        }

        guard sawAnyChunk else {
            throw CloudDictationError.emptyResponse
        }
        return CloudTextResponse(
            text: parts.joined().trimmingCharacters(in: .whitespacesAndNewlines),
            usage: usage
        )
    }

    static func parseTokenUsage(from data: Data) -> TokenUsage? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // 1. Gemini Interactions (`usage`), DashScope (`usage`), and OpenAI/Groq (`usage`)
        if let usage = json["usage"] as? [String: Any] {
            let input = intValue(usage["total_input_tokens"])
                ?? intValue(usage["input_tokens"])
                ?? intValue(usage["prompt_tokens"])
                ?? 0
            let output = intValue(usage["total_output_tokens"])
                ?? intValue(usage["output_tokens"])
                ?? intValue(usage["completion_tokens"])
                ?? 0
            let thought = intValue(usage["total_thought_tokens"])
                ?? intValue((usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"])
                ?? 0
            let total = intValue(usage["total_tokens"]) ?? 0
            if input > 0 || output > 0 || thought > 0 || total > 0 {
                return TokenUsage(inputTokens: input, outputTokens: output, thoughtTokens: thought, totalTokens: total)
            }
        }

        // 2. Gemini generateContent proxy fallback (`usageMetadata`)
        if let meta = json["usageMetadata"] as? [String: Any] {
            let input = intValue(meta["promptTokenCount"]) ?? 0
            let output = intValue(meta["candidatesTokenCount"]) ?? 0
            let thought = intValue(meta["thoughtsTokenCount"]) ?? 0
            let total = intValue(meta["totalTokenCount"]) ?? 0
            if input > 0 || output > 0 || thought > 0 || total > 0 {
                return TokenUsage(inputTokens: input, outputTokens: output, thoughtTokens: thought, totalTokens: total)
            }
        }

        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        return nil
    }

    static func extractErrorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any], let msg = errorObj["message"] as? String {
                return msg
            }
            if let msg = json["message"] as? String {
                return msg
            }
            if let code = json["code"] as? String {
                return code
            }
        }
        return String(data: data.prefix(200), encoding: .utf8) ?? ""
    }

    /// Strips open-source SenseVoice rich event/emotion tags such as `<|zh|><|NEUTRAL|><|Speech|><|withitn|>`.
    static func cleanSenseVoiceTags(_ text: String) -> String {
        guard text.contains("<|") else { return text }
        let cleaned = text.replacingOccurrences(
            of: #"<\|[^|>]+?\|>"#,
            with: "",
            options: .regularExpression
        )
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func mapLanguageToBCP47(_ hint: String) -> String {
        let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return "" }
        if trimmed.contains("-") { return trimmed }
        switch trimmed.lowercased() {
        case "zh": return "zh-CN"
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        default: return trimmed
        }
    }

    // MARK: - Transport

    private func perform(_ request: URLRequest, modelLabel: String? = nil) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .timedOut {
                throw CloudDictationError.networkFailure("请求超时")
            }
            if error.code == .notConnectedToInternet {
                throw CloudDictationError.networkFailure("当前无网络连接")
            }
            throw CloudDictationError.networkFailure(error.localizedDescription)
        } catch {
            throw CloudDictationError.networkFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw CloudDictationError.networkFailure("无效的服务器响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let rawMsg = Self.extractErrorMessage(from: data)
            let taggedMsg: String
            if let modelLabel, !modelLabel.isEmpty, http.statusCode == 404 {
                taggedMsg = "[\(modelLabel)] \(rawMsg)"
            } else {
                taggedMsg = rawMsg
            }
            throw CloudDictationError.httpError(
                statusCode: http.statusCode,
                message: taggedMsg
            )
        }
        return data
    }
}

private extension String {
    var utf8Data: Data { Data(utf8) }
}
