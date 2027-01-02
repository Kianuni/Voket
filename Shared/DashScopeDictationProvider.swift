import Foundation

// MARK: - Alibaba Cloud Bailian (DashScope) Multimodal ASR & MaaS Workspace Routing

extension CloudDictationClient {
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

        request.httpBody = try autoreleasepool {
            let token = "__VOKET_B64_\(UUID().uuidString)__"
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
                    ["audio": "data:\(mimeType);base64,\(token)"],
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
            return try Self.serializeJSON(payload, injectingBase64: audioData, atToken: token)
        }
        return request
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
}
