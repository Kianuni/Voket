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
            VoketL10n.tr("error.missing_api_key", provider)
        case .invalidEndpoint(let raw):
            VoketL10n.tr("error.invalid_endpoint", raw)
        case .emptyAudio:
            VoketL10n.tr("error.empty_audio")
        case .httpError(let code, let message):
            Self.friendlyHTTPError(statusCode: code, detail: message)
        case .emptyResponse:
            VoketL10n.tr("error.empty_response")
        case .networkFailure(let detail):
            VoketL10n.tr("error.network_failure", detail)
        }
    }

    private static func friendlyHTTPError(statusCode: Int, detail: String) -> String {
        let concise = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = concise.isEmpty ? "" : VoketL10n.tr("error.detail_paren", String(concise.prefix(100)))
        switch statusCode {
        case 401, 403:
            return VoketL10n.tr("error.http_auth", statusCode, suffix)
        case 404:
            return VoketL10n.tr("error.http_not_found", suffix)
        case 429:
            return VoketL10n.tr("error.http_rate_limit", suffix)
        case 500...599:
            return VoketL10n.tr("error.http_server", statusCode, suffix)
        default:
            return VoketL10n.tr("error.http_generic", statusCode, suffix)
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
    /// Stateless ObjC `NSObject` delegate rejecting 3xx HTTP redirects so `Authorization` / `x-goog-api-key` never leak across hosts.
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

/// Pure URLSession HTTP facade dispatching requests to provider-specific modules (`GeminiDictationProvider`,
/// `DashScopeDictationProvider`, and `OpenAICompatibleProvider`).
public struct CloudDictationClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = VoketURLSessionFactory.sharedEphemeral) {
        self.session = session
    }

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

    /// Dedicated ASR call (Stage 1 of two-stage pipeline).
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
    /// In Two-Stage mode, verifies BOTH Stage 1 ASR and Stage 2 Cleanup (when enabled) so an unreachable ASR endpoint is never masked.
    public func testConnectivity(settings: VoketSettings, keys: ResolvedAPIKeys) async throws -> String {
        guard settings.hasValidASREndpoint else {
            throw CloudDictationError.invalidEndpoint(settings.asrBaseURL.isEmpty ? "URL" : settings.asrBaseURL)
        }

        if settings.pipelineMode == .realtimeStreaming {
            switch settings.asrProvider {
            case .gemini:
                let model = settings.asrModel.isEmpty ? ProviderCatalog.geminiLiveModel : settings.asrModel
                return try await GeminiLiveTranscribeSession.testHandshake(
                    baseURL: settings.asrBaseURL,
                    model: model,
                    apiKey: keys.asrKey,
                    timeoutSeconds: min(settings.timeoutSeconds, 12)
                )
            case .dashscope:
                let model = settings.asrModel.isEmpty ? ProviderCatalog.dashScopeLiveModel : settings.asrModel
                return try await DashScopeLiveTranscribeSession.testHandshake(
                    baseURL: settings.asrBaseURL,
                    model: model,
                    apiKey: keys.asrKey,
                    timeoutSeconds: min(settings.timeoutSeconds, 12)
                )
            case .openAICompatible:
                throw CloudDictationError.invalidEndpoint(VoketL10n.tr("error.realtime_unsupported_provider"))
            }
        }

        if settings.pipelineMode == .directMultimodal && !Self.isDedicatedASRModel(settings.asrModel, provider: settings.asrProvider) {
            let reply = try await polishTranscript(
                transcript: "Connectivity test, reply with OK only.",
                provider: settings.asrProvider,
                baseURL: settings.asrBaseURL,
                model: settings.asrModel,
                apiKey: keys.asrKey,
                systemPrompt: "Reply with OK only and nothing else.",
                timeoutSeconds: min(settings.timeoutSeconds, 20)
            )
            let tokSuffix = reply.usage.map { " · \($0.totalTokens) tok" } ?? ""
            return VoketL10n.tr("connectivity.llm_ok", settings.asrModel, String(reply.text.prefix(24)), tokSuffix)
        }

        let silentPCM = Data(count: WAVEncoder.sampleRate) // 0.5s Int16 silence
        let payload: EncodedAudioPayload
        let wavData: Data
        if CloudDictationPipeline.prefersWAVOnly(for: settings) {
            let wav = WAVEncoder.encodeWAV(pcmData: silentPCM)
            payload = EncodedAudioPayload(data: wav, mimeType: "audio/wav", fileExtension: "wav", openAIInputAudioFormat: "wav")
            wavData = wav
        } else {
            payload = WAVEncoder.encodeCompactUploadPayload(pcmData: silentPCM)
            wavData = payload.fileExtension == "wav" ? payload.data : WAVEncoder.encodeWAV(pcmData: silentPCM)
        }

        let cleanupModel = settings.cleanupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldTestCleanup = settings.pipelineMode == .twoStage
            && settings.enableCleanupInTwoStage
            && !cleanupModel.isEmpty

        if shouldTestCleanup {
            async let asrProbe = transcribeAudio(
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
            async let cleanupProbe = polishTranscript(
                transcript: "Connectivity test, reply with OK only.",
                provider: settings.effectiveCleanupProvider,
                baseURL: settings.effectiveCleanupBaseURL,
                model: cleanupModel,
                apiKey: keys.cleanupKey,
                systemPrompt: "Reply with OK only and nothing else.",
                timeoutSeconds: min(settings.timeoutSeconds, 20)
            )
            _ = try await asrProbe
            let cleanupReply = try await cleanupProbe
            let tokSuffix = cleanupReply.usage.map { " · \($0.totalTokens) tok" } ?? ""
            return VoketL10n.tr("connectivity.twostage_ok", settings.asrModel, cleanupModel, tokSuffix)
        }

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
        return VoketL10n.tr("connectivity.asr_ok", settings.asrModel)
    }

    // MARK: - Cross-Provider Routing & Shared Parsers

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

    static func parseTokenUsage(from data: Data) -> TokenUsage? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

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

    /// Serializes a small metadata JSON object via `JSONSerialization` and writes Base64-encoded audio bytes
    /// directly into one pre-sized output buffer in a single pass (zero intermediate Base64 String/Data copies
    /// and zero `JSONSerialization` character-escaping scans over multi-megabyte audio payloads).
    static func serializeJSON(
        _ payload: [String: Any],
        injectingBase64 audioData: Data,
        atToken token: String
    ) throws -> Data {
        let skeleton = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let tokenBytes = Data(token.utf8)
        guard let range = skeleton.range(of: tokenBytes) else {
            return skeleton
        }
        let b64Len = ((audioData.count + 2) / 3) * 4
        let prefixLen = range.lowerBound
        let suffixLen = skeleton.count - range.upperBound
        var output = Data(count: prefixLen + b64Len + suffixLen)
        output.withUnsafeMutableBytes { outRaw in
            guard let outBase = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            skeleton.withUnsafeBytes { skelRaw in
                guard let skelBase = skelRaw.baseAddress else { return }
                if prefixLen > 0 {
                    memcpy(outBase, skelBase, prefixLen)
                }
                if suffixLen > 0 {
                    memcpy(outBase.advanced(by: prefixLen + b64Len), skelBase.advanced(by: range.upperBound), suffixLen)
                }
            }
            if !audioData.isEmpty {
                audioData.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    encodeBase64Into(src: srcBase, count: audioData.count, dst: outBase.advanced(by: prefixLen))
                }
            }
        }
        return output
    }

    /// 4,096-entry (8 KB, L1-resident) 12-bit -> 2-ASCII-byte Base64 lookup table for half-lookup, single-UInt32-store encoding.
    private static let base64PairTable: ContiguousArray<UInt16> = {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var table = ContiguousArray<UInt16>(repeating: 0, count: 4_096)
        for i in 0..<64 {
            let hi = UInt16(chars[i])
            let base = i << 6
            for j in 0..<64 {
                #if _endian(little)
                table[base | j] = hi | (UInt16(chars[j]) << 8)
                #else
                table[base | j] = (hi << 8) | UInt16(chars[j])
                #endif
            }
        }
        return table
    }()

    static func encodeBase64Into(src: UnsafePointer<UInt8>, count: Int, dst: UnsafeMutablePointer<UInt8>) {
        base64PairTable.withUnsafeBufferPointer { tblBuf in
            guard let tbl = tblBuf.baseAddress else { return }
            var si = 0
            var di = 0
            let fullTriplesEnd = count - (count % 3)
            while si < fullTriplesEnd {
                let b0 = Int(src[si])
                let b1 = Int(src[si &+ 1])
                let b2 = Int(src[si &+ 2])
                let lo = UInt32(tbl[(b0 << 4) | (b1 >> 4)])
                let hi = UInt32(tbl[((b1 & 0x0F) << 8) | b2])
                #if _endian(little)
                var word = lo | (hi << 16)
                #else
                var word = (lo << 16) | hi
                #endif
                memcpy(dst.advanced(by: di), &word, 4)
                si &+= 3
                di &+= 4
            }
            let rem = count - fullTriplesEnd
            if rem == 1 {
                let b0 = Int(src[si])
                var pair = tbl[b0 << 4]
                memcpy(dst.advanced(by: di), &pair, 2)
                dst[di &+ 2] = 0x3D // '='
                dst[di &+ 3] = 0x3D
            } else if rem == 2 {
                let b0 = Int(src[si])
                let b1 = Int(src[si &+ 1])
                var pair0 = tbl[(b0 << 4) | (b1 >> 4)]
                memcpy(dst.advanced(by: di), &pair0, 2)
                let pair1 = tbl[(b1 & 0x0F) << 8]
                #if _endian(little)
                dst[di &+ 2] = UInt8(pair1 & 0xFF)
                #else
                dst[di &+ 2] = UInt8(pair1 >> 8)
                #endif
                dst[di &+ 3] = 0x3D
            }
        }
    }

    static func makeASCIIWrappedBase64String(prefix: StaticString, data: Data, suffix: StaticString) -> String {
        let pLen = prefix.utf8CodeUnitCount
        let sLen = suffix.utf8CodeUnitCount
        let b64Len = ((data.count + 2) / 3) * 4
        let total = pLen + b64Len + sLen
        return String(unsafeUninitializedCapacity: total) { buf in
            guard let dst = buf.baseAddress else { return 0 }
            memcpy(dst, prefix.utf8Start, pLen)
            if !data.isEmpty {
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                        encodeBase64Into(src: src, count: data.count, dst: dst.advanced(by: pLen))
                    }
                }
            }
            memcpy(dst.advanced(by: pLen + b64Len), suffix.utf8Start, sLen)
            return total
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
                throw CloudDictationError.networkFailure(VoketL10n.tr("error.timeout"))
            }
            if error.code == .notConnectedToInternet {
                throw CloudDictationError.networkFailure(VoketL10n.tr("error.offline"))
            }
            throw CloudDictationError.networkFailure(error.localizedDescription)
        } catch {
            throw CloudDictationError.networkFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw CloudDictationError.networkFailure(VoketL10n.tr("error.invalid_server_response"))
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
