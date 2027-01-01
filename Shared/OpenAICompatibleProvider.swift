import Foundation

// MARK: - OpenAI / Groq / SiliconFlow / Mistral Compatible Multipart ASR, Chat & SSE

extension CloudDictationClient {
    /// Strictly validates an OpenAI-compatible base URL and never silently falls back to another provider when blank.
    static func validatedOpenAICompatibleBaseURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CloudProviderKind.normalizedHostPort(from: trimmed) != nil else {
            throw CloudDictationError.invalidEndpoint(trimmed.isEmpty ? "URL" : trimmed)
        }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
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
        let base = try validatedOpenAICompatibleBaseURL(baseURL)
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
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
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

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"dictation.\(fileExtension)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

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
        let base = try validatedOpenAICompatibleBaseURL(baseURL)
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

        request.httpBody = try autoreleasepool {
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
            return try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        }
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
        let base = try validatedOpenAICompatibleBaseURL(baseURL)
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
}
