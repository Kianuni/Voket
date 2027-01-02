import Foundation

// MARK: - Google Gemini Interactions API (`v1` & `v1beta`)

extension CloudDictationClient {
    static func isGeminiDedicatedTranscribeModel(_ model: String) -> Bool {
        model.lowercased().contains("transcribe")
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

        request.httpBody = try autoreleasepool {
            let token = "__VOKET_B64_\(UUID().uuidString)__"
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
                        "data": token,
                        "mime_type": mimeType,
                    ],
                ],
            ]
            if let thinkingLevel = preferredGeminiThinkingLevel(for: model) {
                payload["generation_config"] = [
                    "thinking_level": thinkingLevel,
                ]
            }
            return try Self.serializeJSON(payload, injectingBase64: audioData, atToken: token)
        }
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

        request.httpBody = try autoreleasepool {
            let token = "__VOKET_B64_\(UUID().uuidString)__"
            let payload: [String: Any] = [
                "model": model,
                "store": false,
                "input": [
                    [
                        "type": "audio",
                        "data": token,
                        "mime_type": normalizedMime,
                    ],
                ],
                "generation_config": [
                    "transcription_config": transcriptionConfig,
                ],
            ]
            return try Self.serializeJSON(payload, injectingBase64: audioData, atToken: token)
        }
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
}
