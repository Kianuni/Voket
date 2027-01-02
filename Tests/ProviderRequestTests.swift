import Foundation
import os
import XCTest

final class ProviderRequestTests: XCTestCase {
    func testGeminiDirectAndTranscribeRequestsAndParsing() throws {
        let m4aData = Data([0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70])

        let directReq = try CloudDictationClient.makeGeminiDirectAudioRequest(
            audioData: m4aData,
            mimeType: "audio/mp4",
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-helium",
            apiKey: "test-key",
            systemPrompt: "Clean speech",
            timeoutSeconds: 20
        )
        XCTAssertEqual(directReq.url?.absoluteString, "https://generativelanguage.googleapis.com/v1/interactions")
        XCTAssertEqual(directReq.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
        let directBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(directReq.httpBody)) as? [String: Any])
        XCTAssertEqual(directBody["model"] as? String, "gemini-helium")
        XCTAssertEqual(directBody["store"] as? Bool, false)
        let directGenCfg = try XCTUnwrap(directBody["generation_config"] as? [String: Any])
        XCTAssertEqual(directGenCfg["thinking_level"] as? String, "minimal")
        XCTAssertEqual(CloudDictationClient.preferredGeminiThinkingLevel(for: "gemini-3.5-flash-lite"), "minimal")
        XCTAssertEqual(CloudDictationClient.preferredGeminiThinkingLevel(for: "gemini-4-hydrogen"), "low")
        XCTAssertNil(CloudDictationClient.preferredGeminiThinkingLevel(for: "gemini-transcribe-1"))

        let transcribeReq = try CloudDictationClient.makeGeminiTranscribeRequest(
            audioData: m4aData,
            mimeType: "audio/mp4",
            baseURL: "https://generativelanguage.googleapis.com/",
            model: "gemini-transcribe-1",
            apiKey: "test-key",
            smartMode: false,
            vocabulary: ["Voket", "SwiftPM"],
            languageHint: "zh",
            timeoutSeconds: 20
        )
        XCTAssertEqual(transcribeReq.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/interactions")
        let trBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transcribeReq.httpBody)) as? [String: Any])
        let genCfg = try XCTUnwrap(trBody["generation_config"] as? [String: Any])
        let trCfg = try XCTUnwrap(genCfg["transcription_config"] as? [String: Any])
        XCTAssertEqual(trCfg["custom_vocabulary"] as? [String], ["Voket", "SwiftPM"])
        XCTAssertEqual(trCfg["language_codes"] as? [String], ["zh-CN"])

        let stepsJSON = """
        {"id":"int_1","status":"completed","steps":[{"type":"thought","summary":"..."},{"type":"model_output","content":[{"type":"text","text":"周六十二点半去三楼云南菜。"}]}],"usage":{"total_input_tokens":480,"total_output_tokens":28,"total_thought_tokens":12,"total_tokens":520}}
        """.data(using: .utf8)!
        XCTAssertEqual(try CloudDictationClient.parseGeminiInteractionsResponse(stepsJSON), "周六十二点半去三楼云南菜。")
        let parsedGeminiUsage = try XCTUnwrap(CloudDictationClient.parseTokenUsage(from: stepsJSON))
        XCTAssertEqual(parsedGeminiUsage, TokenUsage(inputTokens: 480, outputTokens: 28, thoughtTokens: 12, totalTokens: 520))
    }

    func testDashScopeASRAndRealtimeWebSocketBuilders() throws {
        let req = try CloudDictationClient.makeDashScopeASRRequest(
            audioData: Data([0x01, 0x02]),
            mimeType: "audio/mp4",
            baseURL: "https://dashscope.aliyuncs.com",
            model: "qwen-audio-4-asr",
            apiKey: "sk-dash-test",
            vocabulary: ["Voket", "百炼"],
            languageHint: "zh",
            timeoutSeconds: 20
        )
        XCTAssertEqual(
            req.url?.absoluteString,
            "https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation"
        )
        let bodyStr = String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self)
        XCTAssertTrue(bodyStr.contains("data:audio/mp4;base64,"))

        // 1. DashScope Inference Duplex binary protocol (`qwen-audio-4-asr-streaming`)
        XCTAssertEqual(
            DashScopeLiveTranscribeSession.selectWireProtocol(
                model: "qwen-audio-4-asr-streaming",
                baseURL: "https://dashscope.aliyuncs.com"
            ),
            .inferenceDuplex
        )
        let infURL = try DashScopeLiveTranscribeSession.webSocketURL(
            baseURL: "https://dashscope.aliyuncs.com",
            model: "qwen-audio-4-asr-streaming"
        )
        XCTAssertEqual(infURL.absoluteString, "wss://dashscope.aliyuncs.com/api-ws/v1/inference")
        let runTask = try DashScopeLiveTranscribeSession.makeInferenceRunTaskPayload(
            model: "qwen-audio-4-asr-streaming",
            taskID: "task123",
            vocabulary: ["Voket"],
            disfluencyRemoval: true
        )
        XCTAssertTrue(runTask.contains("\"action\":\"run-task\""))
        XCTAssertTrue(runTask.contains("\"model\":\"qwen-audio-4-asr-streaming\""))
        XCTAssertTrue(runTask.contains("\"vocabulary\":{\"Voket\":4}"))
        XCTAssertTrue(DashScopeLiveTranscribeSession.makeInferenceFinishTaskPayload(taskID: "task123").contains("\"action\":\"finish-task\""))

        // 2. DashScope Realtime protocol (`qwen3-asr-flash-realtime`)
        let rtURL = try DashScopeLiveTranscribeSession.webSocketURL(
            baseURL: "https://dashscope.aliyuncs.com",
            model: "qwen3-asr-flash-realtime"
        )
        XCTAssertEqual(
            rtURL.absoluteString,
            "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime"
        )
        let sessionUpdate = try DashScopeLiveTranscribeSession.makeSessionUpdatePayload(
            vocabulary: ["Voket"],
            languageHint: "zh"
        )
        XCTAssertTrue(sessionUpdate.contains("\"type\":\"session.update\""))
        XCTAssertTrue(sessionUpdate.contains("\"sample_rate\":16000"))
        XCTAssertTrue(sessionUpdate.contains("\"server_vad\""))
        XCTAssertTrue(DashScopeLiveTranscribeSession.makeSessionFinishPayload().contains("session.finish"))
    }

    func testOpenAIAndSenseVoiceMultipartRequests() throws {
        let groqReq = try CloudDictationClient.makeOpenAITranscriptionMultipartRequest(
            audioData: Data([0x01, 0x02]),
            fileExtension: "m4a",
            mimeType: "audio/mp4",
            baseURL: "https://api.groq.com/openai/v1",
            model: "whisper-large-v3-turbo",
            apiKey: "gsk_test",
            vocabulary: ["XcodeGen"],
            languageHint: "zh",
            timeoutSeconds: 20
        )
        let groqBody = String(decoding: try XCTUnwrap(groqReq.httpBody), as: UTF8.self)
        XCTAssertTrue(groqBody.contains("filename=\"dictation.m4a\""))
        XCTAssertTrue(groqBody.contains("name=\"prompt\"\r\n\r\nXcodeGen"))

        // SenseVoiceSmall on SiliconFlow omits unsupported extra fields (`prompt`/`response_format`)
        let sfReq = try CloudDictationClient.makeOpenAITranscriptionMultipartRequest(
            audioData: Data([0x01, 0x02]),
            fileExtension: "m4a",
            mimeType: "audio/mp4",
            baseURL: "https://api.siliconflow.cn/v1",
            model: "FunAudioLLM/SenseVoiceSmall",
            apiKey: "sk_sf_test",
            vocabulary: ["Voket"],
            languageHint: "zh",
            timeoutSeconds: 20
        )
        let sfBody = String(decoding: try XCTUnwrap(sfReq.httpBody), as: UTF8.self)
        XCTAssertTrue(sfBody.contains("FunAudioLLM/SenseVoiceSmall"))
        XCTAssertFalse(sfBody.contains("name=\"prompt\""))
    }

    func testMultiProviderMigrationsOmniSSEAndGeminiTranscribeSourceText() async throws {
        // 1. Gemini `gemini-transcribe-1` normalizes `audio/mp4` -> `audio/m4a` and embeds `mode.source_text`
        let transcribeEditReq = try CloudDictationClient.makeGeminiTranscribeRequest(
            audioData: Data([0x01, 0x02]),
            mimeType: "audio/mp4",
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-transcribe-1",
            apiKey: "test-key",
            smartMode: true,
            vocabulary: ["Voket"],
            languageHint: "zh",
            sourceText: "明天下午2点",
            timeoutSeconds: 20
        )
        let trBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transcribeEditReq.httpBody)) as? [String: Any])
        let trInputs = try XCTUnwrap(trBody["input"] as? [[String: Any]])
        XCTAssertEqual(trInputs.first?["mime_type"] as? String, "audio/m4a")
        let trGen = try XCTUnwrap(trBody["generation_config"] as? [String: Any])
        let trCfg = try XCTUnwrap(trGen["transcription_config"] as? [String: Any])
        let trMode = try XCTUnwrap(trCfg["mode"] as? [String: Any])
        XCTAssertEqual(trMode["type"] as? String, "smart")
        XCTAssertEqual(trMode["source_text"] as? String, "明天下午2点")

        // 2. Groq / OpenAI / Gemini legacy model migrations
        XCTAssertEqual(
            CloudDictationClient.migratedModel(for: .openAICompatible, baseURL: "https://api.groq.com/openai/v1", model: "llama-3.3-70b-versatile"),
            "openai/gpt-oss-20b"
        )
        XCTAssertEqual(
            CloudDictationClient.migratedModel(for: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini-audio-preview"),
            "gpt-audio-1.5"
        )
        XCTAssertEqual(
            CloudDictationClient.migratedModel(for: .gemini, baseURL: "https://generativelanguage.googleapis.com", model: "gemini-3.5-transcribe-live"),
            "gemini-transcribe-live-1"
        )

        // 3. DashScope `qwen3-omni-flash` sends `stream: true` and parses SSE chunks + usage
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }

        let sawOmniStream = OSAllocatedUnfairLock(initialState: false)
        fixture.stub { request in
            let bodyData = try request.readTestBody()
            let bodyStr = String(decoding: bodyData, as: UTF8.self)
            if bodyStr.contains("\"stream\":true") && bodyStr.contains("\"qwen3-omni-flash\"") {
                sawOmniStream.withLock { $0 = true }
            }
            let sse = Data("""
            data: {"choices":[{"delta":{"reasoning_content":"忽略思考"},"index":0}]}

            data: {"choices":[{"delta":{"content":"后天下午"},"index":0}]}

            data: {"choices":[{"delta":{"content":"两点见。"},"index":0}]}

            data: {"choices":[],"usage":{"prompt_tokens":95,"completion_tokens":8,"total_tokens":103}}

            data: [DONE]

            """.utf8)
            return try request.mockSuccess(sse, headers: ["Content-Type": "text/event-stream"])
        }

        let wav = WAVEncoder.encodeWAV(pcmData: Data(count: 640))
        let res = try await fixture.client.directAudioToText(
            audio: EncodedAudioPayload(data: wav, mimeType: "audio/wav", fileExtension: "wav", openAIInputAudioFormat: "wav"),
            wavFallback: wav,
            provider: .dashscope,
            baseURL: "https://dashscope.aliyuncs.com",
            model: "qwen3-omni-flash",
            apiKey: "sk-mock",
            systemPrompt: "整理口述",
            vocabulary: [],
            languageHint: "zh",
            timeoutSeconds: 20
        )
        XCTAssertTrue(sawOmniStream.withLock { $0 })
        XCTAssertEqual(res.text, "后天下午两点见。")
        XCTAssertEqual(res.usage?.totalTokens, 103)
    }

    func testGeminiLiveWebSocketWireFramesAndSourceText() throws {
        let wsURL = try GeminiLiveTranscribeSession.webSocketURL(baseURL: "https://generativelanguage.googleapis.com")
        XCTAssertEqual(
            wsURL.absoluteString,
            "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )

        let setupJSON = try GeminiLiveTranscribeSession.makeSetupPayload(
            model: "gemini-transcribe-live-1",
            smartMode: true,
            vocabulary: ["Voket", "WebSocket"],
            languageHint: "zh",
            sourceText: "明天十点开会。"
        )
        let setupObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(setupJSON.utf8)) as? [String: Any])
        let setup = try XCTUnwrap(setupObj["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-transcribe-live-1")
        let transCfg = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
        XCTAssertEqual(transCfg["mode"] as? String, "SMART")
        XCTAssertEqual(transCfg["sourceText"] as? String, "明天十点开会。")
        XCTAssertEqual(transCfg["customVocabulary"] as? [String], ["Voket", "WebSocket"])
        XCTAssertEqual(transCfg["languageCodes"] as? [String], ["zh-CN"])

        let audioJSON = try GeminiLiveTranscribeSession.makeAudioPayload(pcmData: Data([0x01, 0x02, 0x03, 0x04]))
        XCTAssertTrue(audioJSON.contains("audio/pcm;rate=16000"))
        XCTAssertEqual(GeminiLiveTranscribeSession.makeAudioStreamEndPayload(), #"{"realtimeInput":{"audioStreamEnd":true}}"#)
    }

    func testDashScopeMobileVADSmoothPromptAndLanguageHints() throws {
        // 1. qwen-audio-4 with SMART enabled + explicit language -> near_meeting_16k + smooth_prompt + language_hints (no smooth_level)
        let qwen4SmartJSON = try DashScopeLiveTranscribeSession.makeInferenceRunTaskPayload(
            model: "qwen-audio-4-asr-streaming",
            taskID: "t1",
            vocabulary: ["Voket"],
            disfluencyRemoval: true,
            languageHint: "zh"
        )
        let qwen4SmartObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(qwen4SmartJSON.utf8)) as? [String: Any])
        let qwen4SmartPayload = try XCTUnwrap(qwen4SmartObj["payload"] as? [String: Any])
        let qwen4SmartParams = try XCTUnwrap(qwen4SmartPayload["parameters"] as? [String: Any])
        XCTAssertEqual(qwen4SmartParams["vad_model"] as? String, "near_meeting_16k")
        XCTAssertEqual(qwen4SmartParams["disfluency_removal_enabled"] as? Bool, true)
        XCTAssertEqual(qwen4SmartParams["smooth_prompt"] as? String, DashScopeLiveTranscribeSession.defaultSmoothPrompt)
        XCTAssertNil(qwen4SmartParams["smooth_level"])
        XCTAssertEqual(qwen4SmartParams["language_hints"] as? [String], ["zh"])

        // 2. qwen-audio-4 with SMART disabled + auto language -> keeps near_meeting_16k, omits smooth_prompt & language_hints
        let qwen4RawJSON = try DashScopeLiveTranscribeSession.makeInferenceRunTaskPayload(
            model: "qwen-audio-4-asr-streaming",
            taskID: "t2",
            vocabulary: [],
            disfluencyRemoval: false,
            languageHint: ""
        )
        let qwen4RawParams = try XCTUnwrap((try XCTUnwrap(JSONSerialization.jsonObject(with: Data(qwen4RawJSON.utf8)) as? [String: Any])["payload"] as? [String: Any])?["parameters"] as? [String: Any])
        XCTAssertEqual(qwen4RawParams["vad_model"] as? String, "near_meeting_16k")
        XCTAssertEqual(qwen4RawParams["disfluency_removal_enabled"] as? Bool, false)
        XCTAssertNil(qwen4RawParams["smooth_prompt"])
        XCTAssertNil(qwen4RawParams["language_hints"])

        // 3. qwen-audio-3.1-asr-flash-streaming -> gets near_meeting_16k, omits smooth_prompt (4.0-only)
        let qwen31JSON = try DashScopeLiveTranscribeSession.makeInferenceRunTaskPayload(
            model: "qwen-audio-3.1-asr-flash-streaming",
            taskID: "t3",
            vocabulary: [],
            disfluencyRemoval: true,
            languageHint: "en"
        )
        let qwen31Params = try XCTUnwrap((try XCTUnwrap(JSONSerialization.jsonObject(with: Data(qwen31JSON.utf8)) as? [String: Any])["payload"] as? [String: Any])?["parameters"] as? [String: Any])
        XCTAssertEqual(qwen31Params["vad_model"] as? String, "near_meeting_16k")
        XCTAssertNil(qwen31Params["smooth_prompt"])
        XCTAssertEqual(qwen31Params["language_hints"] as? [String], ["en"])

        // 4. paraformer-realtime-v2 -> omits both vad_model and smooth_prompt
        let paraformerJSON = try DashScopeLiveTranscribeSession.makeInferenceRunTaskPayload(
            model: "paraformer-realtime-v2",
            taskID: "t4",
            vocabulary: [],
            disfluencyRemoval: true,
            languageHint: "auto"
        )
        let paraformerParams = try XCTUnwrap((try XCTUnwrap(JSONSerialization.jsonObject(with: Data(paraformerJSON.utf8)) as? [String: Any])["payload"] as? [String: Any])?["parameters"] as? [String: Any])
        XCTAssertNil(paraformerParams["vad_model"])
        XCTAssertNil(paraformerParams["smooth_prompt"])
        XCTAssertNil(paraformerParams["language_hints"])
    }

    func testDirectBase64JSONSplicingMatchesFoundationBitForBit() throws {
        for length in [0, 1, 2, 3, 4, 5, 6, 15, 16, 17, 63, 64, 65, 1_024, 2_048, 4_097] {
            var bytes = Data(count: length)
            for i in 0..<length {
                bytes[i] = UInt8((i &* 131 &+ 17) & 0xFF)
            }
            let expectedB64 = bytes.base64EncodedString()

            let wrapped = CloudDictationClient.makeASCIIWrappedBase64String(prefix: "{\"d\":\"", data: bytes, suffix: "\"}")
            XCTAssertEqual(wrapped, "{\"d\":\"\(expectedB64)\"}", "Mismatch at length \(length)")

            let token = "__TOK_\(length)__"
            let payload: [String: Any] = [
                "prompt": "Line1\n\"quoted\" \\ slash 中文",
                "audio": "data:audio/wav;base64,\(token)",
            ]
            let jsonBytes = try CloudDictationClient.serializeJSON(payload, injectingBase64: bytes, atToken: token)
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonBytes) as? [String: Any])
            XCTAssertEqual(parsed["prompt"] as? String, "Line1\n\"quoted\" \\ slash 中文")
            XCTAssertEqual(parsed["audio"] as? String, "data:audio/wav;base64,\(expectedB64)")
        }
    }
}
