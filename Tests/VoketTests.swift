import AudioToolbox
import Foundation
import os
import WebKit
import XCTest

final class VoketTests: XCTestCase {

    // MARK: - WAV & Hardware M4A AAC Encoder

    func testWAVHeaderAndPayloadIntegrity() {
        var pcm = Data(count: 640) // 320 Int16 samples = 20 ms at 16 kHz
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(1200).littleEndian
            }
        }

        let wav = WAVEncoder.encodeWAV(pcmData: pcm)
        XCTAssertEqual(wav.count, 44 + pcm.count)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")

        let sampleRate = wav.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let dataSize = wav.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(sampleRate, 16_000)
        XCTAssertEqual(dataSize, UInt32(pcm.count))
        XCTAssertEqual(WAVEncoder.durationSeconds(pcmByteCount: pcm.count), 0.02, accuracy: 0.0001)
    }

    func testHardwareM4ACompressionShrinksUploadPayload() throws {
        // 2 seconds of 440 Hz tone at 16 kHz = 64,000 bytes raw PCM
        let sampleCount = 32_000
        var pcm = Data(count: sampleCount * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let val = sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 12_000.0
                samples[i] = Int16(val).littleEndian
            }
        }

        let wav = WAVEncoder.encodeWAV(pcmData: pcm)
        let compact = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        XCTAssertEqual(compact.fileExtension, "m4a")
        XCTAssertEqual(compact.mimeType, "audio/mp4")
        // Verify ISO BMFF `ftyp` container signature at bytes 4..<8 and >10x size reduction (64 KB -> ~5 KB)
        XCTAssertEqual(String(data: compact.data.subdata(in: 4..<8), encoding: .ascii), "ftyp")
        XCTAssertLessThan(compact.data.count, wav.count / 8)

        // Verify the compacted M4A container decodes cleanly back to the full 32,000 audio frames via AudioToolbox
        let verifyURL = FileManager.default.temporaryDirectory.appendingPathComponent("verify-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: verifyURL) }
        try compact.data.write(to: verifyURL)
        var readRef: ExtAudioFileRef?
        XCTAssertEqual(ExtAudioFileOpenURL(verifyURL as CFURL, &readRef), noErr)
        let reader = try XCTUnwrap(readRef)
        defer { ExtAudioFileDispose(reader) }
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        XCTAssertEqual(
            ExtAudioFileSetProperty(
                reader,
                kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &clientFormat
            ),
            noErr
        )
        var decodedBuf = Data(count: sampleCount * 4)
        var decodedFrames = UInt32(sampleCount * 2)
        let readStatus: OSStatus = decodedBuf.withUnsafeMutableBytes { raw in
            let ab = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: ab)
            return ExtAudioFileRead(reader, &decodedFrames, &abl)
        }
        XCTAssertEqual(readStatus, noErr)
        XCTAssertEqual(Int(decodedFrames), sampleCount)
    }

    func testSilenceDetectionAndTrimming() {
        let totalSamples = 40_000
        var pcm = Data(count: totalSamples * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 16_000..<24_000 {
                samples[i] = Int16(3500).littleEndian
            }
        }

        XCTAssertTrue(WAVEncoder.hasAudibleSpeech(pcm))
        XCTAssertFalse(WAVEncoder.hasAudibleSpeech(Data(count: 16_000 * 2)))
        XCTAssertFalse(WAVEncoder.hasAudibleSpeech(Data(count: 400)))

        let trimmed = WAVEncoder.trimmedPCM(pcm, keepPaddingMs: 100)
        XCTAssertEqual(trimmed.count, 11_200 * 2)
    }

    // MARK: - Presets, Open-Source Models & Keychain Slot Isolation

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

    // MARK: - Request Builders & Response Parsers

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

    func testPipelineEndToEndAndSpeakToEditWithMockURLProtocol() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: config)

        let suiteName = "dev.voket.Voket.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pipeline = CloudDictationPipeline(
            client: CloudDictationClient(session: session),
            historyStore: DictationHistoryStore(defaults: defaults)
        )

        MockCloudURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/audio/transcriptions") {
                let data = #"{"text":"<|zh|><|NEUTRAL|>把明天改成下周三下午两点"}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            if url.contains("/chat/completions") {
                let data = #"{"choices":[{"message":{"content":"我们下周三下午两点开会。"}}],"usage":{"prompt_tokens":190,"completion_tokens":16,"total_tokens":206}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            throw URLError(.badURL)
        }

        var pcm = Data(count: 8_000 * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(2400).littleEndian
            }
        }

        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.siliconFlowSenseVoice)

        let outcome = try await pipeline.process(
            pcmData: pcm,
            settings: settings,
            keys: ResolvedAPIKeys(asrKey: "sk_mock", cleanupKey: "sk_mock"),
            selectedTextForEdit: "我们明天开会。"
        )
        XCTAssertEqual(outcome.rawTranscript, "把明天改成下周三下午两点")
        XCTAssertEqual(outcome.finalText, "我们下周三下午两点开会。")
        XCTAssertEqual(outcome.usage?.totalTokens, 206)
    }

    func testDashScopeRealtimeSpeakToEditFallbackUsesWAVAndLLM() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: config)

        let suiteName = "dev.voket.Voket.tests.dashscope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pipeline = CloudDictationPipeline(
            client: CloudDictationClient(session: session),
            historyStore: DictationHistoryStore(defaults: defaults)
        )

        let sawDashScopeWAV = OSAllocatedUnfairLock(initialState: false)
        let sawDashScopeEditLLM = OSAllocatedUnfairLock(initialState: false)

        MockCloudURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            let bodyData: Data = {
                if let direct = request.httpBody { return direct }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    collected.append(buffer, count: count)
                }
                return collected
            }()
            let bodyStr = String(decoding: bodyData, as: UTF8.self)
            if url.contains("/multimodal-generation/generation") {
                if bodyStr.contains("data:audio/wav;base64,") && bodyStr.contains("qwen-audio-4-asr") {
                    sawDashScopeWAV.withLock { $0 = true }
                }
                let data = #"{"output":{"choices":[{"message":{"content":[{"text":"改成13"}]}}]},"usage":{"input_tokens":80,"output_tokens":4,"total_tokens":84}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            if url.contains("/compatible-mode/v1/chat/completions") {
                if bodyStr.contains("\"qwen-flash\"")
                    && bodyStr.contains("\"enable_thinking\":false")
                    && bodyStr.contains("<selected_text>\\n12\\n</selected_text>") {
                    sawDashScopeEditLLM.withLock { $0 = true }
                }
                let data = #"{"choices":[{"message":{"content":"13"}}],"usage":{"prompt_tokens":120,"completion_tokens":2,"total_tokens":122}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            throw URLError(.badURL)
        }

        var pcm = Data(count: 8_000 * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(2400).littleEndian
            }
        }

        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        // Also verify legacy retired `qwen-turbo` auto-migrates to `qwen-flash`
        settings.cleanupModel = "qwen-turbo"

        let outcome = try await pipeline.process(
            pcmData: pcm,
            settings: settings,
            keys: ResolvedAPIKeys(asrKey: "sk-dash-mock", cleanupKey: "sk-dash-mock"),
            selectedTextForEdit: "12"
        )
        XCTAssertTrue(sawDashScopeWAV.withLock { $0 })
        XCTAssertTrue(sawDashScopeEditLLM.withLock { $0 })
        XCTAssertEqual(outcome.rawTranscript, "改成13")
        XCTAssertEqual(outcome.finalText, "13")
        XCTAssertEqual(outcome.usage?.totalTokens, 206)

        // Verify persisted legacy JSON with `qwen-turbo` decodes straight to `qwen-flash`
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(VoketSettings.self, from: encoded)
        XCTAssertEqual(decoded.cleanupModel, "qwen-flash")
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
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = CloudDictationClient(session: session)

        let sawOmniStream = OSAllocatedUnfairLock(initialState: false)
        MockCloudURLProtocol.handler = { request in
            let bodyData: Data = {
                if let direct = request.httpBody { return direct }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    collected.append(buffer, count: count)
                }
                return collected
            }()
            let bodyStr = String(decoding: bodyData, as: UTF8.self)
            if bodyStr.contains("\"stream\":true") && bodyStr.contains("\"qwen3-omni-flash\"") {
                sawOmniStream.withLock { $0 = true }
            }
            let sse = """
            data: {"choices":[{"delta":{"reasoning_content":"忽略思考"},"index":0}]}

            data: {"choices":[{"delta":{"content":"后天下午"},"index":0}]}

            data: {"choices":[{"delta":{"content":"两点见。"},"index":0}]}

            data: {"choices":[],"usage":{"prompt_tokens":95,"completion_tokens":8,"total_tokens":103}}

            data: [DONE]

            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, sse)
        }

        let wav = WAVEncoder.encodeWAV(pcmData: Data(count: 640))
        let res = try await client.directAudioToText(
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

    func testProvisioningProfileEntitlementResolutionForResignedIPAs() throws {
        // Simulate CMS-wrapped embedded.mobileprovision rewritten by a sideload signer with wildcard keychain group
        let xml = """
        CMS_BINARY_HEADER<?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>ApplicationIdentifierPrefix</key>
            <array><string>ABCDE12345</string></array>
            <key>Entitlements</key>
            <dict>
                <key>application-identifier</key>
                <string>ABCDE12345.dev.voket.Voket.XYZ99</string>
                <key>com.apple.security.application-groups</key>
                <array><string>group.dev.voket.Voket.XYZ99</string></array>
                <key>keychain-access-groups</key>
                <array><string>ABCDE12345.*</string></array>
            </dict>
        </dict>
        </plist>CMS_TRAILING_SIGNATURE
        """.data(using: .utf8)!

        let hostResolved = try XCTUnwrap(
            BundleEntitlements.parseProvisioningProfile(xml, bundleIdentifier: "dev.voket.Voket.XYZ99")
        )
        let extResolved = try XCTUnwrap(
            BundleEntitlements.parseProvisioningProfile(xml, bundleIdentifier: "dev.voket.Voket.XYZ99.Keyboard")
        )
        XCTAssertEqual(hostResolved.appGroupID, "group.dev.voket.Voket.XYZ99")
        XCTAssertEqual(hostResolved.keychainAccessGroup, "ABCDE12345.dev.voket.Voket.XYZ99.shared")
        // Host app and Keyboard extension MUST converge on identical App Group & Keychain Access Group
        XCTAssertEqual(hostResolved, extResolved)
        // Entry-level lossless round-trip for row-based vocabulary list UI
        let rows = VoketSettings.parseVocabularyEntries("SwiftPM\n压某 -> YAML\nVoket, SwiftPM")
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0], VocabularyEntry(wrong: "", right: "SwiftPM"))
        XCTAssertEqual(rows[1], VocabularyEntry(wrong: "压某", right: "YAML"))
        XCTAssertTrue(rows[1].isMapping)
        XCTAssertEqual(rows[2], VocabularyEntry(wrong: "", right: "Voket"))
        let roundTrip = VoketSettings.serializeVocabularyEntries(rows)
        XCTAssertEqual(roundTrip, "SwiftPM\n压某 -> YAML\nVoket")
        XCTAssertEqual(VoketSettings.parseVocabulary(roundTrip).asrTerms, ["SwiftPM", "YAML", "Voket"])
        XCTAssertEqual(VoketSettings.parseVocabulary(roundTrip).mappings, [VocabularyMapping(wrong: "压某", right: "YAML")])
    }

    func testOfficialPricingEstimatorAndCumulativeUsageTotals() {
        // 1. DashScope streaming (2.1s -> rounded 2s * ¥0.00025 = ¥0.0005) + qwen-flash (139 in, 2 out)
        let dashCost = ModelPricingEstimator.estimate(
            asrProvider: .dashscope,
            asrBaseURL: "https://dashscope.aliyuncs.com",
            asrModel: "qwen-audio-4-asr-streaming",
            audioSeconds: 2.1,
            asrUsage: nil,
            outputCharCount: 2,
            cleanupProvider: .dashscope,
            cleanupBaseURL: "https://dashscope.aliyuncs.com",
            cleanupModel: "qwen-flash",
            cleanupUsage: TokenUsage(inputTokens: 139, outputTokens: 2, totalTokens: 141)
        )
        XCTAssertEqual(dashCost.cny, 0.0005 + (139.0 * 0.15 + 2.0 * 1.50) / 1_000_000.0, accuracy: 1e-9)
        XCTAssertEqual(dashCost.usd, 0)
        XCTAssertEqual(dashCost.formatted(), "¥0.0005")

        // 2. Gemini Transcribe Live 1 (4s -> fallback 100 audio tok @ $2.50/1M + 20 output tok @ $15/1M)
        let geminiCost = ModelPricingEstimator.estimateStage(
            provider: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-transcribe-live-1",
            audioSeconds: 4.0,
            usage: TokenUsage(inputTokens: 100, outputTokens: 20, totalTokens: 120),
            outputCharCount: 10
        )
        XCTAssertEqual(geminiCost.usd, (100.0 * 2.50 + 20.0 * 15.00) / 1_000_000.0, accuracy: 1e-9)
        XCTAssertEqual(geminiCost.formatted(), "$0.0006")

        // 3. Combined native-currency formatting (CNY + USD)
        let combined = dashCost + geminiCost
        XCTAssertEqual(combined.formatted(), "¥0.0005 + $0.0006")

        // 4. SiliconFlow SenseVoiceSmall + Qwen2.5-7B-Instruct are free-tier (¥0)
        let sfCost = ModelPricingEstimator.estimate(
            asrProvider: .openAICompatible,
            asrBaseURL: "https://api.siliconflow.cn/v1",
            asrModel: "FunAudioLLM/SenseVoiceSmall",
            audioSeconds: 5.0,
            asrUsage: nil,
            outputCharCount: 12,
            cleanupProvider: .openAICompatible,
            cleanupBaseURL: "https://api.siliconflow.cn/v1",
            cleanupModel: "Qwen/Qwen2.5-7B-Instruct",
            cleanupUsage: TokenUsage(inputTokens: 200, outputTokens: 20, totalTokens: 220)
        )
        XCTAssertTrue(sfCost.isZero)
        XCTAssertEqual(sfCost.formatted(zeroLabel: "免费"), "免费")

        // 5. Cumulative totals persist beyond 25 rolling history items and ignore failed entries
        let suiteName = "dev.voket.Voket.tests.totals.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = DictationHistoryStore(defaults: defaults)

        for _ in 0..<30 {
            store.append(
                DictationHistoryEntry(
                    providerSummary: "百炼 实时流式",
                    audioSeconds: 4.0,
                    asrMs: 150,
                    cleanupMs: 0,
                    totalMs: 150,
                    rawTranscript: "测试",
                    finalText: "测试",
                    cost: CostEstimate(cny: 0.001)
                )
            )
        }
        store.append(
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 2.0,
                asrMs: 0,
                cleanupMs: 0,
                totalMs: 200,
                rawTranscript: "",
                finalText: "",
                errorMessage: "404"
            )
        )

        XCTAssertEqual(store.loadEntries().count, 25)
        let totals = store.loadTotals()
        XCTAssertEqual(totals.recordCount, 31)
        XCTAssertEqual(totals.successCount, 30)
        XCTAssertEqual(totals.totalAudioSeconds, 120.0, accuracy: 0.01)
        XCTAssertEqual(totals.totalCostCNY, 0.030, accuracy: 1e-6)
        XCTAssertEqual(totals.totalCost.formatted(), "¥0.030")

        store.clear()
        XCTAssertEqual(store.loadTotals(), .zero)
    }

    func testDashScopeSentenceJoiningWorkspaceDomainsAndEphemeralSession() throws {
        // 1. ASCII word boundaries gain a single space while Chinese sentences stay seamless
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["Hello", "world"]), "Hello world")
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["OK.", "Next"]), "OK. Next")
        XCTAssertEqual(DashScopeLiveTranscribeSession.joinSegments(["明天下午两点", "我们去吃饭。"]), "明天下午两点我们去吃饭。")

        // 2. Workspace ID and regional MaaS domains normalize cleanly for both HTTP and WebSocket
        XCTAssertEqual(
            CloudDictationClient.normalizedDashScopeBaseURL("ws-abc123"),
            "https://ws-abc123.cn-beijing.maas.aliyuncs.com"
        )
        let wsWorkspaceURL = try DashScopeLiveTranscribeSession.webSocketURL(
            baseURL: "ws-abc123.ap-southeast-1.maas.aliyuncs.com",
            model: "qwen-audio-4-asr-streaming"
        )
        XCTAssertEqual(wsWorkspaceURL.absoluteString, "wss://ws-abc123.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/inference")

        // International MaaS domain uses Singapore rate (¥0.000365/s vs Beijing ¥0.00025/s)
        let sgCost = ModelPricingEstimator.estimateStage(
            provider: .dashscope,
            baseURL: "https://ws-abc123.ap-southeast-1.maas.aliyuncs.com",
            model: "qwen-audio-4-asr-streaming",
            audioSeconds: 4.0,
            usage: nil,
            outputCharCount: 0
        )
        XCTAssertEqual(sgCost.cny, 4.0 * 0.000365, accuracy: 1e-9)

        // 3. Default session is ephemeral with zero disk cache or cookie persistence
        let cfg = VoketURLSessionFactory.sharedEphemeral.configuration
        XCTAssertNil(cfg.urlCache)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertFalse(cfg.httpShouldSetCookies)
    }

    // MARK: - Gemini Live Transcribe 1 WebSocket Wire Protocol & Speak-to-Edit `sourceText`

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

    func testBackwardCompatibleSettingsDecodingWithoutLiveSmartKey() throws {
        let legacyJSON = """
        {"pipelineMode":"directMultimodal","asrProvider":"gemini","asrBaseURL":"https://generativelanguage.googleapis.com","asrModel":"gemini-3.5-flash-lite","languageHint":"","enableCleanupInTwoStage":true,"shareProviderForCleanup":true,"cleanupProvider":"gemini","cleanupBaseURL":"https://generativelanguage.googleapis.com","cleanupModel":"gemini-3.5-flash-lite","cleanupPrompt":"test","customVocabularyText":"Voket","timeoutSeconds":30,"appendTrailingSpaceForLatin":false}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(VoketSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.asrModel, "gemini-3.5-flash-lite")
        XCTAssertTrue(decoded.enableLiveSmartMode)
    }

    func testFailedDictationVaultPersistenceExpiryAndCleanup() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = FailedDictationVault(directoryURL: tempDir, maxAgeSeconds: 900)
        XCTAssertNil(vault.peekValidMeta())

        // Silent audio is ignored so noise taps never pollute retry state
        let silentPCM = Data(count: 16_000 * 2)
        XCTAssertNil(vault.save(pcmData: silentPCM, selectedTextForEdit: nil, errorSummary: "timeout"))

        // Audible 1.5s speech + Speak-to-Edit selection is persisted across simulated keyboard reloads
        var speechPCM = Data(count: 24_000 * 2)
        speechPCM.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(2600).littleEndian
            }
        }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let savedMeta = try XCTUnwrap(
            vault.save(
                pcmData: speechPCM,
                selectedTextForEdit: "  把明天十点改到下午三点  ",
                errorSummary: "请求超时",
                now: t0
            )
        )
        XCTAssertEqual(savedMeta.audioSeconds, 1.5, accuracy: 0.01)
        XCTAssertEqual(savedMeta.selectedTextForEdit, "把明天十点改到下午三点")

        // New instance pointing to same App Group directory recovers full PCM + edit context
        let reloadedVault = FailedDictationVault(directoryURL: tempDir, maxAgeSeconds: 900)
        let snapshot = try XCTUnwrap(reloadedVault.loadSnapshot(now: t0.addingTimeInterval(120)))
        XCTAssertEqual(snapshot.pcmData, speechPCM)
        XCTAssertEqual(snapshot.meta.selectedTextForEdit, "把明天十点改到下午三点")

        // After 15 minutes TTL, peekValidMeta returns nil and purges files from disk
        XCTAssertNil(reloadedVault.peekValidMeta(now: t0.addingTimeInterval(901)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("last_failed.pcm").path))
    }

    // MARK: - Keyboard State Logic, DashScope Event Deduplication & Latency Budget

    func testKeyboardSessionLogicUndoReconstructionGuardAndPrewarm() {
        // 1. Undo action decrementing & cleared-text reconstruction in reading order
        let inserted = KeyboardUndoAction.deleteInserted(count: 3)
        XCTAssertEqual(inserted.decrementingAfterSingleBackspace(), .deleteInserted(count: 2))
        XCTAssertNil(KeyboardUndoAction.deleteInserted(count: 1).decrementingAfterSingleBackspace())
        XCTAssertNil(KeyboardUndoAction.restoreCleared(text: "abc").decrementingAfterSingleBackspace())

        // User had "明天下午两点见", held backspace (deleted "见", then "点"), then 1.0s clear-all deleted "下午两" then "明天"
        let reconstructed = KeyboardUndoAction.reconstructClearedText(
            remainingChunks: ["下午两", "明天"],
            deletedPieces: ["见", "点"]
        )
        XCTAssertEqual(reconstructed, "明天下午两点见")

        // 2. Anti-misinsertion target safety policy
        let token = UUID()
        let otherToken = UUID()
        XCTAssertTrue(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: false,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: otherToken,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: true,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 7 // e.g. switched from default text to email/URL field
            )
        )

        // 3. Standby WebSocket prewarm fingerprinting & provider-specific reuse rules
        var geminiSettings = VoketSettings.defaultSettings()
        geminiSettings.applyPreset(.geminiLiveStream)
        geminiSettings.customVocabularyText = "Voket, SwiftPM"
        let fp1 = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        let fp2 = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        XCTAssertEqual(fp1, fp2)

        geminiSettings.customVocabularyText = "Voket, XcodeGen"
        let fpChanged = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        XCTAssertNotEqual(fp1, fpChanged)

        // Gemini rejects standby reuse when Speak-to-Edit has selected text (setup binds `sourceText`)
        XCTAssertFalse(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .gemini,
                selectedSourceText: "明天十点",
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 10,
                maxAgeSeconds: 75
            )
        )
        // DashScope reuses warm standby socket even during Speak-to-Edit
        XCTAssertTrue(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .dashscope,
                selectedSourceText: "明天十点",
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 10,
                maxAgeSeconds: 75
            )
        )
        // Expired standby sockets are rejected
        XCTAssertFalse(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .dashscope,
                selectedSourceText: nil,
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 75.1,
                maxAgeSeconds: 75
            )
        )
    }

    func testDashScopeSentenceIDEventReplayDeduplication() {
        let live = DashScopeLiveTranscribeSession()
        let recorder = ThreadSafeTranscriptRecorder()
        live.onDisplayTextChanged = { text, isFinal in
            recorder.record(text: text, isFinal: isFinal)
        }

        func feed(_ json: String) {
            live.handleIncomingData(Data(json.utf8))
        }

        // Heartbeat is ignored cleanly
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"heartbeat":true}}}}"#)
        XCTAssertTrue(recorder.snapshot().isEmpty)

        // Sentence 1 interim -> committed final
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello","stash":{"text":" wor"},"sentence_end":false}}}}"#)
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello","sentence_end":true}}}}"#)

        // Late out-of-order non-final packet for already-committed sentence_id 1 MUST be dropped
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hel","sentence_end":false}}}}"#)

        // Sentence 2 committed with ASCII word-boundary spacing
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"world","sentence_end":true}}}}"#)

        // Duplicate sentence_end for sentence_id 2 updates in place without duplicating text
        feed(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"world!","sentence_end":true}}}}"#)

        let events = recorder.snapshot()
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].text, "Hello wor")
        XCTAssertFalse(events[0].isFinal)
        XCTAssertEqual(events[1].text, "Hello")
        XCTAssertTrue(events[1].isFinal)
        XCTAssertEqual(events[2].text, "Hello world")
        XCTAssertEqual(events[3].text, "Hello world!")
        XCTAssertEqual(live.currentTranscriptForTesting, "Hello world!")
    }

    func testPipelineLazySingleFormatSelectionAndM4ALatencyBudget() {
        var s = VoketSettings.defaultSettings()

        s.applyPreset(.dashscopeBeijing)
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.dashscopeLiveStream)
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.openAI)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))
        s.pipelineMode = .directMultimodal
        XCTAssertTrue(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.geminiDirect)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.groqFast)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        s.applyPreset(.siliconFlowSenseVoice)
        XCTAssertFalse(CloudDictationPipeline.prefersWAVOnly(for: s))

        // Verify hardware AAC M4A encoding latency budget for 2s 16kHz mono PCM stays fast (< 100 ms even on CI runners)
        let sampleCount = 32_000
        var pcm = Data(count: sampleCount * 2)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                samples[i] = Int16(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 10_000.0).littleEndian
            }
        }
        // Warm up AudioToolbox encoder path once, then measure steady-state dictation latency
        _ = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        let start = ContinuousClock.now
        let encoded = WAVEncoder.encodeCompactUploadPayload(pcmData: pcm, allowAAC: true)
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        XCTAssertEqual(encoded.fileExtension, "m4a")
        XCTAssertLessThan(ms, 100.0, "Hardware M4A encode took \(ms) ms, exceeding 100 ms latency budget")
    }

    // MARK: - ProviderCatalog, P50/P90 Telemetry, Concurrent Race Safety & Coordinator End-to-End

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

    func testLatencyBenchmarkPercentilesAndPhysicalFootprintSampler() throws {
        let currentMB = try XCTUnwrap(ProcessMemorySampler.currentPhysicalFootprintMB())
        XCTAssertGreaterThan(currentMB, 1.0)
        XCTAssertLessThan(currentMB, 2048.0)

        // 10 successful samples: postStopMs = [110, 130, 150, 170, 190, 210, 230, 250, 280, 420]
        // Nearest-rank P50 (idx 4) = 190 ms, P90 (idx 8) = 280 ms
        let samples = [250, 110, 420, 190, 130, 280, 150, 210, 170, 230]
        var entries: [DictationHistoryEntry] = samples.enumerated().map { idx, ms in
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 3.0,
                asrMs: ms,
                cleanupMs: 0,
                totalMs: ms + 20,
                rawTranscript: "ok",
                finalText: "ok",
                telemetry: DictationTelemetry(
                    micStartupMs: 160 + idx * 10,
                    firstPartialMs: 380,
                    postStopMs: ms,
                    residentMemoryMB: 16.0 + Double(idx)
                )
            )
        }
        // Failed entry with huge latency/memory MUST be excluded from P50/P90 & peak memory
        entries.append(
            DictationHistoryEntry(
                providerSummary: "百炼 实时流式",
                audioSeconds: 2.0,
                asrMs: 9000,
                cleanupMs: 0,
                totalMs: 9000,
                rawTranscript: "",
                finalText: "",
                errorMessage: "timeout",
                telemetry: DictationTelemetry(micStartupMs: 900, postStopMs: 9000, residentMemoryMB: 99.0)
            )
        )

        let summary = try XCTUnwrap(LatencyBenchmarkSummary.summarize(entries: entries))
        XCTAssertEqual(summary.sampleCount, 10)
        XCTAssertEqual(summary.p50PostStopMs, 190)
        XCTAssertEqual(summary.p90PostStopMs, 280)
        XCTAssertEqual(summary.p50MicStartupMs, 200)
        XCTAssertEqual(try XCTUnwrap(summary.peakMemoryMB), 25.0, accuracy: 0.001)
    }

    func testStreamingSessionConcurrentRaceSafety() async {
        // Hammer both Gemini and DashScope sessions concurrently across 32 tasks (appendPCM + incoming frames + finish/cancel)
        for round in 0..<8 {
            let gemini = GeminiLiveTranscribeSession()
            let dash = DashScopeLiveTranscribeSession()
            let chunk = Data(repeating: 0x12, count: 1024)
            let geminiFrame = Data(#"{"serverContent":{"interimInputTranscription":{"text":"并发测试"}}}"#.utf8)
            let dashFrame = Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"并发测试","sentence_end":false}}}}"#.utf8)

            await withTaskGroup(of: Void.self) { group in
                for i in 0..<16 {
                    group.addTask {
                        gemini.appendPCM(chunk)
                        gemini.handleIncomingData(geminiFrame)
                        _ = gemini.isUsableForPrewarm
                        if i == round % 16 {
                            gemini.cancel()
                        }
                    }
                    group.addTask {
                        dash.appendPCM(chunk)
                        dash.handleIncomingData(dashFrame)
                        _ = dash.isUsableForPrewarm
                        if i == (round + 3) % 16 {
                            dash.cancel()
                        }
                    }
                }
                group.addTask {
                    _ = try? await gemini.finishAudioAndAwaitFinal(timeoutSeconds: 0.03)
                }
                group.addTask {
                    _ = try? await dash.finishAudioAndAwaitFinal(timeoutSeconds: 0.03)
                }
            }
            XCTAssertFalse(gemini.isUsableForPrewarm)
            XCTAssertFalse(dash.isUsableForPrewarm)
        }
    }

    @MainActor
    func testKeyboardDictationCoordinatorEndToEndPrewarmFallbackGuardAndRetry() async throws {
        let suiteName = "dev.voket.Voket.tests.coord.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vaultDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coord-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let keychainService = "dev.voket.Voket.tests.keychain.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: keychainService, accessGroup: nil)
        defer {
            _ = keychain.delete(account: CloudProviderKind.dashscope.keychainAccount)
            _ = keychain.delete(account: "api_key_siliconflow")
        }

        let configStore = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        configStore.saveSettings(settings)
        configStore.setAPIKey("sk-dash-coord-test", for: .dashscope, baseURL: settings.asrBaseURL)

        let historyStore = DictationHistoryStore(defaults: defaults)
        let failedVault = FailedDictationVault(directoryURL: vaultDir, maxAgeSeconds: 900)

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [MockCloudURLProtocol.self]
        let mockHTTP = URLSession(configuration: urlConfig)
        let pipeline = CloudDictationPipeline(client: CloudDictationClient(session: mockHTTP), historyStore: historyStore)

        var createdMockSessions: [MockRealtimeSession] = []
        let coordinator = KeyboardDictationCoordinator(
            configStore: configStore,
            historyStore: historyStore,
            failedVault: failedVault,
            pipeline: pipeline,
            realtimeSessionFactory: { _, _, _ in
                let mock = MockRealtimeSession()
                createdMockSessions.append(mock)
                return mock
            }
        )

        let allowWindow = true
        var isSecureField = false
        let currentKeyboardType = 0
        coordinator.insertionContextProvider = {
            (hasWindow: allowWindow, isSecureTextEntry: isSecureField, currentKeyboardTypeRawValue: currentKeyboardType)
        }

        var effects: [CoordinatorCompletionEffect] = []
        var effectWaiter: CheckedContinuation<CoordinatorCompletionEffect, Never>?
        coordinator.onCompletion = { effect in
            effects.append(effect)
            effectWaiter?.resume(returning: effect)
            effectWaiter = nil
        }

        func nextCompletion() async -> CoordinatorCompletionEffect {
            if let last = effects.last {
                effects.removeAll()
                return last
            }
            return await withCheckedContinuation { cont in
                effectWaiter = cont
            }
        }

        var audiblePCM = Data(count: 16_000 * 2) // 1.0s @ 16 kHz
        audiblePCM.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Int16(2800).littleEndian
            }
        }

        XCTAssertFalse(coordinator.markCaptureReady())
        XCTAssertEqual(coordinator.phase, .idle)

        // 1. Prewarm standby socket -> reuse on DashScope Speak-to-Edit + record segmented telemetry
        MockCloudURLProtocol.handler = { request in
            let data = #"{"choices":[{"message":{"content":"后天下午三点"}}],"usage":{"prompt_tokens":110,"completion_tokens":6,"total_tokens":116}}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }

        coordinator.prewarmStandbyIfAllowed(hasFullAccess: true, hasMicPermission: true)
        XCTAssertEqual(createdMockSessions.count, 1)
        let warmSocket = try XCTUnwrap(createdMockSessions.first)
        warmSocket.resultToReturn = LiveTranscribeResult(finalText: "改到后天下午三点", usage: nil, postStopMs: 85)

        try coordinator.prepareToStartRecording(selectedText: "明天十点", targetKeyboardTypeRawValue: 0)
        // Must have reused the pre-warmed standby socket (count stays 1!)
        XCTAssertEqual(createdMockSessions.count, 1)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        warmSocket.emitPartial("改到后天")
        try? await Task.sleep(for: .milliseconds(10))
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let effect1 = await nextCompletion()
        if case .insertedText(let text, let autoSubmit, _, _) = effect1 {
            XCTAssertEqual(text, "后天下午三点")
            XCTAssertFalse(autoSubmit)
        } else {
            XCTFail("Expected .insertedText, got \(effect1)")
        }
        XCTAssertEqual(coordinator.lastUndoAction, .deleteInserted(count: 6))

        let savedEntries1 = historyStore.loadEntries()
        XCTAssertEqual(savedEntries1.count, 1)
        XCTAssertEqual(savedEntries1.first?.finalText, "后天下午三点")
        XCTAssertNotNil(savedEntries1.first?.micStartupMs)
        XCTAssertNotNil(savedEntries1.first?.firstPartialMs)
        XCTAssertNotNil(savedEntries1.first?.postStopMs)
        XCTAssertNotNil(savedEntries1.first?.residentMemoryMB)

        // 2. Anti-misinsertion guard blocks insertion when host field becomes a password box mid-flight
        effects.removeAll()
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        let session2 = try XCTUnwrap(createdMockSessions.last)
        session2.resultToReturn = LiveTranscribeResult(finalText: "敏感文本不该进密码框", usage: nil, postStopMs: 40)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.10)
        isSecureField = true
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let effect2 = await nextCompletion()
        XCTAssertEqual(effect2, .blockedByTargetSwitch(showNoticeIfVisible: true))
        isSecureField = false

        // 3. Live WebSocket transport failure -> offline HTTP failure stashes into FailedDictationVault -> 1-tap retry succeeds
        effects.removeAll()
        MockCloudURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        let failingSocket = try XCTUnwrap(createdMockSessions.last)
        failingSocket.errorToThrow = CloudDictationError.networkFailure("socket reset")
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.15)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let effect3 = await nextCompletion()
        if case .statusNotice(let msg, let isErr, _) = effect3 {
            XCTAssertTrue(isErr)
            XCTAssertTrue(msg.contains("↻"))
            XCTAssertTrue(msg.contains("1s"))
        } else {
            XCTFail("Expected stashed retry notice, got \(effect3)")
        }
        XCTAssertNotNil(failedVault.peekValidMeta())

        // Network recovers -> 1-tap retry delivers saved audio and clears vault
        effects.removeAll()
        MockCloudURLProtocol.handler = { request in
            let data = #"{"output":{"choices":[{"message":{"content":[{"text":"断网恢复后成功上屏。"}]}}]}}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        XCTAssertTrue(coordinator.retrySavedRecording(fallbackSelectedText: nil, targetKeyboardTypeRawValue: 0))
        let effect4 = await nextCompletion()
        if case .insertedText(let text, let autoSubmit, _, _) = effect4 {
            XCTAssertEqual(text, "断网恢复后成功上屏。")
            XCTAssertFalse(autoSubmit)
        } else {
            XCTFail("Expected retry .insertedText, got \(effect4)")
        }
        XCTAssertNil(failedVault.peekValidMeta())
    }

    // MARK: - Keyboard Micro-Interactions (Three-Way Drag, Hold-Undo Revise, Spacebar Trackpad, Context Formatter)

    func testKeyboardInteractionPoliciesTrackpadAndContextFormatting() {
        // 1. Invisible search/URL period stripping & ASCII continuity spacing
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "明天天气。",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "",
                keyboardTypeRawValue: TextContextFormatter.keyboardTypeWebSearchRawValue,
                returnKeyTypeRawValue: TextContextFormatter.returnKeySearchRawValue
            ),
            "明天天气"
        )
        // Preserve question marks, exclamation marks, ellipsis, and version strings in search bars
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("明天会下雨吗？"), "明天会下雨吗？")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("wait..."), "wait...")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("Voket v1.1.2"), "Voket v1.1.2")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("swift async await."), "swift async await")

        // Normal chat box keeps sentence-final period untouched
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "明天下午见。",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "明天下午见。"
        )

        // Continuing English word after ASCII alphanumeric inserts exactly one leading space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "release",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "Voket",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            " release"
        )
        // Existing trailing space does not double-space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "release",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "Voket ",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "release"
        )
        // Chinese before English does not inject unwanted space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "Voket",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "试试",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "Voket"
        )

        // 2. Three-way hero drag evaluation with hysteresis + Hold-Undo cancel drag
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -55, dy: 8, canAutoSend: true, currentZone: .none), .cancel)
        // Stays latched inside hysteresis band (-38) until dragging back past -34
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -38, dy: 0, canAutoSend: true, currentZone: .cancel), .cancel)
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -20, dy: 0, canAutoSend: true, currentZone: .cancel), .none)
        // Slide up locks hands-free mode
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 5, dy: -46, canAutoSend: true, currentZone: .none), .lock)
        // Slide right only activates auto-send when return key is eligible
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 60, dy: 4, canAutoSend: true, currentZone: .none), .autoSend)
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 60, dy: 4, canAutoSend: false, currentZone: .none), .none)
        XCTAssertTrue(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySendRawValue, hasSelection: false))
        XCTAssertTrue(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySearchRawValue, hasSelection: false))
        XCTAssertFalse(AutoSendPolicy.isEligible(returnKeyTypeRawValue: 0, hasSelection: false))
        XCTAssertFalse(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySendRawValue, hasSelection: true))

        // Hold-Undo slides right onto adjacent `×` cancel slot
        XCTAssertTrue(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 42, dy: 4, isCurrentlyCancelling: false))
        XCTAssertTrue(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 28, dy: 0, isCurrentlyCancelling: true))
        XCTAssertFalse(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 16, dy: 0, isCurrentlyCancelling: true))

        // Wide-area background pan activates trackpad only on intentional horizontal drag
        XCTAssertTrue(TrackpadPanTrigger.shouldActivate(dx: -16, dy: 5))
        XCTAssertTrue(TrackpadPanTrigger.shouldActivate(dx: 12, dy: 6))
        XCTAssertFalse(TrackpadPanTrigger.shouldActivate(dx: 6, dy: 2))
        XCTAssertFalse(TrackpadPanTrigger.shouldActivate(dx: 8, dy: 16))

        // Rubber-band hero drag physics & continuous proximity approach feedback
        let midLeft = RecordDragEvaluator.computeDragFeedback(dx: -29, dy: 0, canAutoSend: true, currentZone: .none)
        XCTAssertEqual(midLeft.zone, .none)
        XCTAssertLessThan(midLeft.heroOffsetX, 0)
        XCTAssertGreaterThan(midLeft.heroOffsetX, -10)
        XCTAssertEqual(midLeft.cancelProximity, 0.5, accuracy: 0.02)

        let midUp = RecordDragEvaluator.computeDragFeedback(dx: 0, dy: -26, canAutoSend: true, currentZone: .none)
        XCTAssertEqual(midUp.zone, .none)
        XCTAssertLessThan(midUp.heroOffsetY, 0)
        XCTAssertEqual(midUp.lockProximity, 0.5, accuracy: 0.02)

        let noAutoRight = RecordDragEvaluator.computeDragFeedback(dx: 80, dy: 0, canAutoSend: false, currentZone: .none)
        XCTAssertEqual(noAutoRight.zone, .none)
        XCTAssertLessThanOrEqual(noAutoRight.heroOffsetX, 3.5)
        XCTAssertEqual(noAutoRight.autoSendProximity, 0.0)

        // Concise completion status formatting & provider-aware mode cycling
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.20,
                totalTokens: nil,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: false,
                includeHoldUndoOnboardingHint: false
            ),
            "0.20s"
        )
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.20,
                totalTokens: 141,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: false,
                includeHoldUndoOnboardingHint: true
            ),
            VoketL10n.tr("keyboard.complete.hold_undo_hint", "0.20s")
        )
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.19,
                totalTokens: nil,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: true,
                includeHoldUndoOnboardingHint: false
            ),
            VoketL10n.tr("keyboard.complete.submitted", "0.19s", "")
        )
        var dashSettings = VoketSettings.defaultSettings()
        dashSettings.applyPreset(.dashscopeLiveStream)
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .twoStage)
        dashSettings.pipelineMode = .twoStage
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .directMultimodal)
        dashSettings.pipelineMode = .directMultimodal
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .realtimeStreaming)

        var sfSettings = VoketSettings.defaultSettings()
        sfSettings.applyPreset(.siliconFlowSenseVoice)
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: sfSettings), .twoStage)

        // 3. Selection-free last-utterance verification & leading-space preservation
        XCTAssertEqual(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午两点见。",
                hasSelection: false
            ),
            "明天下午两点见。"
        )
        // Rejects if user moved cursor away or manually selected text
        XCTAssertNil(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午",
                hasSelection: false
            )
        )
        XCTAssertNil(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午两点见。",
                hasSelection: true
            )
        )
        XCTAssertEqual(
            LastUtteranceRevisionPolicy.formatReplacement(expectedSuffix: " release", rewritten: "launch"),
            " launch"
        )

        // 4. Grapheme-aware UTF-16 trackpad stepping across Chinese, ASCII, surrogate pairs & ZWJ emoji
        let familyEmoji = "👨‍👩‍👧‍👦"
        XCTAssertEqual(familyEmoji.utf16.count, 11)
        var trackpad = CursorTrackpadState(before: "你好\(familyEmoji)A", after: "B\n测试")
        // Step left across 'A' (1 UTF-16), family emoji (11 UTF-16), '好' (1 UTF-16)
        XCTAssertEqual(trackpad.step(right: false), -1)
        XCTAssertEqual(trackpad.step(right: false), -11)
        XCTAssertEqual(trackpad.beforeText, "你好")
        XCTAssertEqual(trackpad.afterText, "\(familyEmoji)AB\n测试")
        // Step right back over family emoji (11 UTF-16)
        XCTAssertEqual(trackpad.step(right: true), 11)
        let preview = trackpad.preview(maxSideChars: 6)
        XCTAssertEqual(preview.prefix, "你好\(familyEmoji)")
        XCTAssertEqual(preview.suffix, "AB↵测试")
        XCTAssertFalse(preview.hasMoreBefore)
        XCTAssertFalse(preview.hasMoreAfter)
    }

    @MainActor
    func testCoordinatorHoldUndoLastUtteranceRevisionAndAutoSend() async throws {
        let suiteName = "dev.voket.Voket.tests.interact.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vaultDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("interact-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let keychainService = "dev.voket.Voket.tests.keychain.interact.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: keychainService, accessGroup: nil)
        defer { _ = keychain.delete(account: CloudProviderKind.dashscope.keychainAccount) }

        let configStore = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        configStore.saveSettings(settings)
        configStore.setAPIKey("sk-dash-interact-test", for: .dashscope, baseURL: settings.asrBaseURL)

        let historyStore = DictationHistoryStore(defaults: defaults)
        let failedVault = FailedDictationVault(directoryURL: vaultDir, maxAgeSeconds: 900)

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [MockCloudURLProtocol.self]
        let pipeline = CloudDictationPipeline(client: CloudDictationClient(session: URLSession(configuration: urlConfig)), historyStore: historyStore)

        var mockSessions: [MockRealtimeSession] = []
        let coordinator = KeyboardDictationCoordinator(
            configStore: configStore,
            historyStore: historyStore,
            failedVault: failedVault,
            pipeline: pipeline,
            realtimeSessionFactory: { _, _, _ in
                let mock = MockRealtimeSession()
                mockSessions.append(mock)
                return mock
            }
        )

        var mockContextBefore = "Hi "
        var mockReturnKeyType = 0
        var mockKeyboardType = 0
        coordinator.insertionContextProvider = {
            (hasWindow: true, isSecureTextEntry: false, currentKeyboardTypeRawValue: mockKeyboardType)
        }
        coordinator.textContextProvider = {
            (documentContextBeforeInput: mockContextBefore, returnKeyTypeRawValue: mockReturnKeyType)
        }

        var effects: [CoordinatorCompletionEffect] = []
        var waiter: CheckedContinuation<CoordinatorCompletionEffect, Never>?
        coordinator.onCompletion = { effect in
            if let activeWaiter = waiter {
                waiter = nil
                activeWaiter.resume(returning: effect)
            } else {
                effects.append(effect)
            }
        }
        func nextEffect() async -> CoordinatorCompletionEffect {
            if !effects.isEmpty {
                return effects.removeFirst()
            }
            return await withCheckedContinuation { waiter = $0 }
        }

        var audiblePCM = Data(count: 16_000 * 2)
        audiblePCM.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<dst.count { dst[i] = Int16(2400).littleEndian }
        }

        _ = coordinator.markCaptureReady()

        // Step 1: Normal live dictation inserts utterance and stores `lastInsertedUtterance`
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        mockSessions.last?.resultToReturn = LiveTranscribeResult(finalText: "明天下午两点见。", usage: nil, postStopMs: 70)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let e1 = await nextEffect()
        guard case .insertedText(let inserted1, let autoSubmit1, let status1, _) = e1 else {
            return XCTFail("Expected .insertedText, got \(e1)")
        }
        XCTAssertEqual(inserted1, "明天下午两点见。")
        XCTAssertFalse(autoSubmit1)
        // First completion shows progressive Hold-Undo onboarding hint (max 2 times)
        let expectedHintSuffix = VoketL10n.tr("keyboard.complete.hold_undo_hint", "")
        XCTAssertTrue(status1.hasSuffix(expectedHintSuffix))
        XCTAssertTrue(configStore.consumeHoldUndoHintIfEligible())
        XCTAssertFalse(configStore.consumeHoldUndoHintIfEligible())
        mockContextBefore += inserted1

        // Step 2: Hold-Undo voice revision replaces trailing utterance cleanly without any text selection
        let target = try XCTUnwrap(
            coordinator.resolvableLastUtteranceForRevision(documentContextBeforeInput: mockContextBefore, hasSelection: false)
        )
        XCTAssertEqual(target, "明天下午两点见。")

        MockCloudURLProtocol.handler = { request in
            let data = #"{"choices":[{"message":{"content":"See you tomorrow at 2 PM."}}],"usage":{"prompt_tokens":95,"completion_tokens":8,"total_tokens":103}}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0, trailingReplaceTarget: target)
        mockSessions.last?.resultToReturn = LiveTranscribeResult(finalText: "翻成英文", usage: nil, postStopMs: 65)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let e2 = await nextEffect()
        guard case .replaceTrailingText(let suffix, let replacement, _, _) = e2 else {
            return XCTFail("Expected .replaceTrailingText, got \(e2)")
        }
        XCTAssertEqual(suffix, "明天下午两点见。")
        XCTAssertEqual(replacement, "See you tomorrow at 2 PM.")
        coordinator.recordTrailingReplacementApplied(newText: replacement, replacedSuffix: suffix)
        // Chained revision & undo remain armed on the newly rewritten sentence!
        XCTAssertEqual(coordinator.lastInsertedUtterance, "See you tomorrow at 2 PM.")
        XCTAssertEqual(coordinator.lastUndoAction, .deleteInserted(count: replacement.count))

        // Step 3: Slide-right auto-send in a Search box strips trailing period AND emits autoSubmitReturn = true
        mockKeyboardType = TextContextFormatter.keyboardTypeWebSearchRawValue
        mockReturnKeyType = TextContextFormatter.returnKeySearchRawValue
        mockContextBefore = ""
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: mockKeyboardType)
        coordinator.autoSubmitReturnOnCompletion = true
        mockSessions.last?.resultToReturn = LiveTranscribeResult(finalText: "明天北京天气。", usage: nil, postStopMs: 60)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let e3 = await nextEffect()
        guard case .insertedText(let searchQuery, let autoSubmit3, _, _) = e3 else {
            return XCTFail("Expected search .insertedText, got \(e3)")
        }
        XCTAssertEqual(searchQuery, "明天北京天气")
        XCTAssertTrue(autoSubmit3)
        XCTAssertNil(coordinator.lastInsertedUtterance)
        XCTAssertNil(coordinator.lastUndoAction)
    }

    // MARK: - 90-Second Disk-Spooled `mmap` Memory Guard & Real `WKWebView` AudioWorklet Engine Verification

    func testPCMSpoolBuffer90SecondLongRecordingMmapAndZeroCopyEncode() throws {
        let spoolDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcm-spool-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: spoolDir) }

        let spool = PCMSpoolBuffer(directoryURL: spoolDir)

        // Stream 90 seconds (1,440,000 samples = 2,880,000 bytes = 2.88 MB) in 1,024-byte AudioWorklet packets:
        // [0..<10s silence] + [10s..<80s 440 Hz tone] + [80s..<90s silence]
        let totalSamples = 90 * 16_000
        let packetSamples = 512 // 1,024 bytes per 32 ms AudioWorklet packet
        var sampleCursor = 0

        while sampleCursor < totalSamples {
            let count = min(packetSamples, totalSamples - sampleCursor)
            var packet = Data(count: count * 2)
            let base = sampleCursor
            packet.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let globalIdx = base + i
                    if globalIdx >= 10 * 16_000 && globalIdx < 80 * 16_000 {
                        let v = sin(2.0 * .pi * 440.0 * Double(globalIdx) / 16_000.0) * 9_000.0
                        dst[i] = Int16(v).littleEndian
                    } else {
                        dst[i] = 0
                    }
                }
            }
            spool.append(packet)
            // Heap staging buffer MUST flush at 16 KB and never accumulate multi-megabyte PCM in dirty RAM
            XCTAssertLessThan(spool.currentStagingBytesForTesting, PCMSpoolBuffer.flushThresholdBytes)
            sampleCursor += count
        }

        XCTAssertEqual(spool.totalByteCount, 2_880_000)

        let snapshot = spool.finalizeMappedSnapshot()
        XCTAssertEqual(snapshot.data.count, 2_880_000)
        XCTAssertEqual(spool.currentStagingBytesForTesting, 0)

        // Zero-copy slice trim: sin(0)=0 at idx 160,000 so firstVoiceSample=160,001..1,279,999 (1,119,999) + 2*1,600 padding = 1,123,199 samples = 2,246,398 bytes
        let trimmed = WAVEncoder.trimmedPCM(snapshot.data, keepPaddingMs: 100)
        XCTAssertEqual(trimmed.count, 2_246_398)
        // Non-zero startIndex proves `trimmedPCM` returned a zero-copy slice over the mmap buffer rather than malloc-copying!
        XCTAssertGreaterThan(trimmed.startIndex, 0)

        // Chunked 32 KB streaming hardware M4A encode over the 70.2s zero-copy mmap slice
        let m4a = try XCTUnwrap(WAVEncoder.encodeM4A(pcmData: trimmed))
        XCTAssertLessThan(m4a.count, 320_000) // >7x compression (~250 KB vs 2.25 MB raw)
        XCTAssertEqual(String(data: m4a.subdata(in: 4..<8), encoding: .ascii), "ftyp")

        snapshot.cleanup()
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    @MainActor
    func testRealWKWebViewAudioWorkletDSPAntiAliasingAndFlush() async throws {
        final class ReadyProbe: NSObject, WKScriptMessageHandler {
            var onReady: (() -> Void)?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                if let body = message.body as? [String: Any], (body["type"] as? String) == "ready" {
                    onReady?()
                    onReady = nil
                }
            }
        }

        let probe = ReadyProbe()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(probe, name: "capture")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 8, height: 8), configuration: config)
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "capture")
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            probe.onReady = { cont.resume() }
            webView.loadHTMLString(
                WebAudioCapturePage.makeHTML(sampleRate: 16_000),
                baseURL: URL(string: "https://keyboard-dictation.invalid/")
            )
        }

        // Execute the ACTUAL `VoketPCMWorklet` inside WebKit's real AudioWorklet engine via OfflineAudioContext
        // across both 48 kHz (iPhone built-in mic) and 24 kHz (Bluetooth headset), including mid-chunk `flush` tail recovery!
        let jsHarness = """
        async function runHarness(inputRate, totalFrames) {
          const offline = new OfflineAudioContext(1, totalFrames + 256, inputRate);
          const blob = new Blob([window.__voketWorkletSource], { type: 'application/javascript' });
          const url = URL.createObjectURL(blob);
          await offline.audioWorklet.addModule(url);
          URL.revokeObjectURL(url);

          const audioBuf = offline.createBuffer(1, totalFrames, inputRate);
          const ch = audioBuf.getChannelData(0);
          for (let i = 0; i < totalFrames; i++) {
            ch[i] = 0.5 * Math.sin(2.0 * Math.PI * 440.0 * i / inputRate);
          }

          const src = offline.createBufferSource();
          src.buffer = audioBuf;
          const worklet = new AudioWorkletNode(offline, 'voket-pcm');

          let totalSamples = 0;
          let maxAbs = 0;
          let rmsSum = 0;
          let rmsPackets = 0;
          let sawFlushed = false;
          let flushResolve = null;
          const flushedPromise = new Promise(r => { flushResolve = r; });

          worklet.port.onmessage = ev => {
            const msg = ev.data;
            if (msg.type === 'pcm') {
              const arr = new Int16Array(msg.buffer);
              totalSamples += arr.length;
              for (let i = 0; i < arr.length; i++) {
                const a = Math.abs(arr[i]);
                if (a > maxAbs) maxAbs = a;
              }
              if (arr.length >= 256) {
                rmsSum += msg.rms;
                rmsPackets += 1;
              }
            } else if (msg.type === 'flushed') {
              sawFlushed = true;
              flushResolve();
            }
          };

          src.connect(worklet);
          worklet.connect(offline.destination);
          src.start(0);

          const suspendTime = totalFrames / inputRate;
          offline.suspend(suspendTime).then(async () => {
            worklet.port.postMessage('flush');
            await Promise.race([flushedPromise, new Promise(r => setTimeout(r, 400))]);
            offline.resume();
          });

          await offline.startRendering();
          return {
            totalSamples,
            maxAbs,
            meanRms: rmsPackets > 0 ? (rmsSum / rmsPackets) : 0,
            sawFlushed,
          };
        }

        // 15,000 frames @ 48 kHz -> 5,000 samples @ 16 kHz = 9 * 512 + 392 tail samples (proves flushRemaining() recovers sub-512 tail!)
        const r48 = await runHarness(48000, 15000);
        // 12,000 frames @ 24 kHz -> 8,000 samples @ 16 kHz = 15 * 512 + 320 tail samples (proves Bluetooth non-integer 1.5x ratio!)
        const r24 = await runHarness(24000, 12000);

        return {
          samples48: r48.totalSamples,
          maxAbs48: r48.maxAbs,
          meanRms48: r48.meanRms,
          flushed48: r48.sawFlushed,
          samples24: r24.totalSamples,
          flushed24: r24.sawFlushed,
          quietPostRoll: window.__voketComputeAdaptivePostRollMs([0.002, 0.005, 0.001]),
          speechPostRoll: window.__voketComputeAdaptivePostRollMs([0.004, 0.038, 0.009]),
        };
        """

        let rawResult = try await webView.callAsyncJavaScript(
            jsHarness,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let dict = try XCTUnwrap(rawResult as? [String: Any])

        let samples48 = try XCTUnwrap((dict["samples48"] as? NSNumber)?.intValue)
        let maxAbs48 = try XCTUnwrap((dict["maxAbs48"] as? NSNumber)?.intValue)
        let meanRms48 = try XCTUnwrap((dict["meanRms48"] as? NSNumber)?.doubleValue)
        let flushed48 = try XCTUnwrap((dict["flushed48"] as? NSNumber)?.boolValue)
        let samples24 = try XCTUnwrap((dict["samples24"] as? NSNumber)?.intValue)
        let flushed24 = try XCTUnwrap((dict["flushed24"] as? NSNumber)?.boolValue)
        let quietPostRoll = try XCTUnwrap((dict["quietPostRoll"] as? NSNumber)?.intValue)
        let speechPostRoll = try XCTUnwrap((dict["speechPostRoll"] as? NSNumber)?.intValue)

        XCTAssertTrue(flushed48)
        XCTAssertTrue(flushed24)
        // OfflineAudioContext.suspend() aligns to 128-frame render quanta:
        // - ceil(15,000 / 128) * 128 = 15,104 frames @ 48 kHz -> 15,104 / 3 = 5,034.67 -> 5,035 samples (vs 4,608 without flushRemaining!)
        // - ceil(12,000 / 128) * 128 = 12,032 frames @ 24 kHz -> 12,032 / 1.5 = 8,021.33 -> 8,021 samples (vs 7,680 without flushRemaining!)
        XCTAssertEqual(samples48, 5_035, accuracy: 2)
        XCTAssertEqual(samples24, 8_021, accuracy: 2)
        XCTAssertTrue((13_500...16_600).contains(maxAbs48), "Unexpected 440Hz sine peak \(maxAbs48)")
        XCTAssertEqual(meanRms48, 0.3535, accuracy: 0.04)
        XCTAssertEqual(quietPostRoll, 0)
        XCTAssertEqual(speechPostRoll, 120)
    }

    @MainActor
    func testCoordinatorAndStreamingSessionsDeallocateWithoutRetainCycles() async throws {
        let suiteName = "dev.voket.Voket.tests.dealloc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vaultDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dealloc-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vaultDir) }

        let keychainService = "dev.voket.Voket.tests.keychain.dealloc.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: keychainService, accessGroup: nil)
        defer { _ = keychain.delete(account: CloudProviderKind.dashscope.keychainAccount) }

        let configStore = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        configStore.saveSettings(settings)
        configStore.setAPIKey("sk-dealloc-test", for: .dashscope, baseURL: settings.asrBaseURL)

        let historyStore = DictationHistoryStore(defaults: defaults)
        let failedVault = FailedDictationVault(directoryURL: vaultDir, maxAgeSeconds: 900)

        weak var weakCoordinator: KeyboardDictationCoordinator?
        weak var weakDashSession: DashScopeLiveTranscribeSession?
        weak var weakGeminiSession: GeminiLiveTranscribeSession?

        do {
            let dash = DashScopeLiveTranscribeSession()
            let gemini = GeminiLiveTranscribeSession()
            weakDashSession = dash
            weakGeminiSession = gemini

            dash.onDisplayTextChanged = { _, _ in }
            dash.onError = { _ in }
            dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"测试","sentence_end":true}}}}"#.utf8))
            dash.cancel()

            gemini.onDisplayTextChanged = { _, _ in }
            gemini.onError = { _ in }
            gemini.handleIncomingData(Data(#"{"serverContent":{"finalInputTranscription":{"text":"test"}}}"#.utf8))
            gemini.cancel()

            let coord = KeyboardDictationCoordinator(
                configStore: configStore,
                historyStore: historyStore,
                failedVault: failedVault,
                realtimeSessionFactory: { _, _, _ in MockRealtimeSession() }
            )
            weakCoordinator = coord
            _ = coord.markCaptureReady()
            coord.prewarmStandbyIfAllowed(hasFullAccess: true, hasMicPermission: true)
            coord.handleViewWillDisappear(isCapturing: false)
        }

        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakDashSession, "DashScopeLiveTranscribeSession leaked after cancel()")
        XCTAssertNil(weakGeminiSession, "GeminiLiveTranscribeSession leaked after cancel()")
        XCTAssertNil(weakCoordinator, "KeyboardDictationCoordinator leaked after handleViewWillDisappear()")
    }

    func testMemoryWatchdogAndRecordingDurationWarningPolicies() {
        XCTAssertEqual(MemoryWatchdogPolicy.idleReleaseThresholdMB, 28.0)
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: nil, isCapturing: false, phase: .idle))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 27.9, isCapturing: false, phase: .idle))
        XCTAssertTrue(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 28.0, isCapturing: false, phase: .idle))
        XCTAssertTrue(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 34.5, isCapturing: false, phase: .loading))
        // Never tear down WebView while actively capturing or finalizing an in-flight request
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: true, phase: .idle))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .recording))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .startingMic))
        XCTAssertFalse(MemoryWatchdogPolicy.shouldReleaseIdleEngine(footprintMB: 35.0, isCapturing: false, phase: .processing))

        XCTAssertEqual(RecordingDurationWarningPolicy.warningThresholdSeconds, 90.0)
        XCTAssertFalse(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 0))
        XCTAssertFalse(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 89.9))
        XCTAssertTrue(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 90.0))
        XCTAssertTrue(RecordingDurationWarningPolicy.isApproachingLimit(seconds: 118.5))
    }

    func testLocalizationTablesParityFormatSpecifiersAndIntegrity() throws {
        let enBundle = try XCTUnwrap(VoketL10n.bundle(forLanguageCode: "en"), "Missing en.lproj in bundle")
        let zhBundle = try XCTUnwrap(VoketL10n.bundle(forLanguageCode: "zh-Hans"), "Missing zh-Hans.lproj in bundle")

        let enURL = try XCTUnwrap(enBundle.url(forResource: "Localizable", withExtension: "strings"))
        let zhURL = try XCTUnwrap(zhBundle.url(forResource: "Localizable", withExtension: "strings"))

        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhURL) as? [String: String])

        XCTAssertGreaterThan(enDict.count, 100)
        XCTAssertEqual(Set(enDict.keys), Set(zhDict.keys), "en and zh-Hans Localizable.strings keys must match 1:1")

        let specifierRegex = try NSRegularExpression(pattern: "%(?:[0-9]+\\$)?(?:[0-9]*\\.[0-9]+)?[@df]")
        func extractSpecifiers(_ text: String) -> [String] {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return specifierRegex.matches(in: text, range: range).compactMap { match in
                Range(match.range, in: text).map { String(text[$0]) }
            }
        }

        for key in enDict.keys.sorted() {
            let enVal = try XCTUnwrap(enDict[key])
            let zhVal = try XCTUnwrap(zhDict[key])
            XCTAssertFalse(enVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en value for \(key)")
            XCTAssertFalse(zhVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans value for \(key)")
            XCTAssertEqual(
                extractSpecifiers(enVal),
                extractSpecifiers(zhVal),
                "Format specifiers mismatch for key \(key): en='\(enVal)' vs zh='\(zhVal)'"
            )
            XCTAssertFalse(enVal.contains("—") || enVal.contains("–"), "Avoid dashes in en copy for \(key)")
            XCTAssertFalse(zhVal.contains("—") || zhVal.contains("–"), "Avoid dashes in zh-Hans copy for \(key)")
            let hasCJK = enVal.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            XCTAssertFalse(hasCJK, "Unexpected CJK character in en translation for \(key): \(enVal)")
        }

        // Spot check both languages resolve properly through VoketL10n
        XCTAssertEqual(VoketL10n.tr("app.status.ready", languageCode: "en"), "Ready")
        XCTAssertEqual(VoketL10n.tr("app.status.ready", languageCode: "zh-Hans"), "已就绪")
        XCTAssertEqual(VoketL10n.tr("mode.short.twostage", languageCode: "en"), "2-Step")
        XCTAssertEqual(VoketL10n.tr("mode.short.twostage", languageCode: "zh-Hans"), "两段")

        // Verify legacy pricing estimator also recognizes localized English provider summaries
        let enBailianEntry = DictationHistoryEntry(
            providerSummary: "Bailian Live Stream",
            audioSeconds: 10.0,
            asrMs: 180,
            cleanupMs: 0,
            totalMs: 180,
            rawTranscript: "hello world",
            finalText: "hello world"
        )
        XCTAssertGreaterThan(ModelPricingEstimator.estimateForLegacyEntry(enBailianEntry).cny, 0.002)
        let enSiliconFlowEntry = DictationHistoryEntry(
            providerSummary: "SiliconFlow · FunAudioLLM/SenseVoiceSmall",
            audioSeconds: 5.0,
            asrMs: 120,
            cleanupMs: 0,
            totalMs: 120,
            rawTranscript: "test",
            finalText: "test"
        )
        XCTAssertEqual(ModelPricingEstimator.estimateForLegacyEntry(enSiliconFlowEntry), .zero)
    }

    // MARK: - Additional Stability & Race-Condition Regression Tests (Undo, Document Identity, Port Isolation, Late Mic)

    @MainActor
    func testVerifiedUndoBlocksCursorMoveDocumentSwitchSelectionAndRestoresRevisions() async throws {
        let docA = UUID()
        let docB = UUID()
        let suiteName = "dev.voket.undo-verify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let coordinator = KeyboardDictationCoordinator(
            configStore: VoketConfigStore(defaults: defaults, keychain: SharedKeychain(service: suiteName, accessGroup: nil)),
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir)
        )

        // 1. Normal insert verified on docA
        coordinator.deliverResolvedOutput(
            finalText: "你好世界",
            wasEdit: false,
            replacedSelectionText: nil,
            trailingTarget: nil,
            appliedDocumentIdentifier: docA,
            autoSubmitRequested: false,
            returnKeyTypeRawValue: 0,
            safety: (true, true),
            waitSec: 0.2,
            usage: nil
        )
        XCTAssertTrue(coordinator.canExecuteUndo(documentContextBeforeInput: "旧文本你好世界", selectedText: nil, currentDocumentIdentifier: docA))
        // Cursor moved to an earlier paragraph: must be rejected with zero deletion
        XCTAssertFalse(coordinator.canExecuteUndo(documentContextBeforeInput: "旧文本", selectedText: nil, currentDocumentIdentifier: docA))
        // Different document with coincidentally identical suffix: must be rejected
        XCTAssertFalse(coordinator.canExecuteUndo(documentContextBeforeInput: "你好世界", selectedText: nil, currentDocumentIdentifier: docB))
        // Active selection present: must be rejected
        XCTAssertFalse(coordinator.canExecuteUndo(documentContextBeforeInput: "旧文本你好世界", selectedText: "世界", currentDocumentIdentifier: docA))

        // Manual single backspace trims expected suffix cleanly and still allows verified undo
        coordinator.noteSingleBackspace()
        XCTAssertTrue(coordinator.canExecuteUndo(documentContextBeforeInput: "旧文本你好世", selectedText: nil, currentDocumentIdentifier: docA))
        let cmd1 = coordinator.consumeVerifiedUndo(documentContextBeforeInput: "旧文本你好世", selectedText: nil, currentDocumentIdentifier: docA)
        XCTAssertEqual(cmd1, .deleteText(expectedSuffix: "你好世"))

        // 2. Trailing revision undo restores the original sentence rather than deleting it outright
        coordinator.recordTrailingReplacementApplied(
            newText: "See you at 3 PM.",
            replacedSuffix: "下午三点见。",
            documentIdentifier: docA
        )
        let cmd2 = coordinator.consumeVerifiedUndo(
            documentContextBeforeInput: "备注：See you at 3 PM.",
            selectedText: nil,
            currentDocumentIdentifier: docA
        )
        XCTAssertEqual(cmd2, .replaceText(expectedSuffix: "See you at 3 PM.", restoreText: "下午三点见。"))

        // 3. Clear-all undo rejects if cursor is no longer at cleared start or document changed
        coordinator.recordClearAllUndo("清空前的草稿", documentIdentifier: docA)
        XCTAssertFalse(coordinator.canExecuteUndo(documentContextBeforeInput: "新打的字", selectedText: nil, currentDocumentIdentifier: docA))
        XCTAssertFalse(coordinator.canExecuteUndo(documentContextBeforeInput: "", selectedText: nil, currentDocumentIdentifier: docB))
        let cmd3 = coordinator.consumeVerifiedUndo(documentContextBeforeInput: "", selectedText: nil, currentDocumentIdentifier: docA)
        XCTAssertEqual(cmd3, .insertText("清空前的草稿"))
    }

    @MainActor
    func testInsertionSafetyBlocksDocumentSwitchAndSelectionDriftWithoutDismiss() async throws {
        let docA = UUID()
        let docB = UUID()
        let suiteName = "dev.voket.doc-guard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        let keychain = SharedKeychain(service: suiteName, accessGroup: nil)
        let store = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        store.saveSettings(settings)
        store.setAPIKey("sk-doc-guard", for: .dashscope, baseURL: settings.asrBaseURL)
        defer {
            keychain.delete(account: CloudProviderKind.dashscope.keychainAccount(forBaseURL: settings.asrBaseURL))
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let socket = MockRealtimeSession()
        let coordinator = KeyboardDictationCoordinator(
            configStore: store,
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir),
            realtimeSessionFactory: { _, _, _ in socket }
        )
        var activeDoc = docA
        var activeSelection: String? = nil
        coordinator.insertionContextProvider = { (true, false, 0) }
        coordinator.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        coordinator.targetIdentityProvider = { (activeDoc, activeSelection) }
        _ = coordinator.markCaptureReady()

        // Case 1: Same keyboardType, keyboard NEVER dismissed, but documentIdentifier changed docA -> docB
        var effect: CoordinatorCompletionEffect?
        coordinator.onCompletion = { effect = $0 }
        socket.resultToReturn = LiveTranscribeResult(finalText: "发给A的消息", usage: nil, postStopMs: 20)
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(Data(repeating: 10, count: 32_000), rms: 0.1)
        coordinator.autoSubmitReturnOnCompletion = true
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)
        activeDoc = docB
        await coordinator.processingTask?.value
        guard case .blockedByTargetSwitch(let showNotice) = effect else {
            return XCTFail("Expected .blockedByTargetSwitch across document change, got \(String(describing: effect))")
        }
        XCTAssertTrue(showNotice)

        // Case 2: Speak-to-Edit selection changes before result arrives -> must block instead of overwriting wrong text
        effect = nil
        activeDoc = docA
        activeSelection = "旧选区"
        let oldHandler = MockCloudURLProtocol.handler
        let mockCfg = URLSessionConfiguration.ephemeral
        mockCfg.protocolClasses = [MockCloudURLProtocol.self]
        let mockSession = URLSession(configuration: mockCfg)
        defer {
            mockSession.invalidateAndCancel()
            MockCloudURLProtocol.handler = oldHandler
        }
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let data = Data(#"{"choices":[{"message":{"content":"新文本"}}]}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let socket2 = MockRealtimeSession()
        socket2.resultToReturn = LiveTranscribeResult(finalText: "改一下", usage: nil, postStopMs: 20)
        let coord2 = KeyboardDictationCoordinator(
            configStore: store,
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir),
            pipeline: CloudDictationPipeline(client: CloudDictationClient(session: mockSession), historyStore: DictationHistoryStore(defaults: defaults)),
            realtimeSessionFactory: { _, _, _ in socket2 }
        )
        coord2.insertionContextProvider = { (true, false, 0) }
        coord2.textContextProvider = { ("", 0) }
        coord2.targetIdentityProvider = { (activeDoc, activeSelection) }
        _ = coord2.markCaptureReady()
        coord2.onCompletion = { effect = $0 }
        try coord2.prepareToStartRecording(selectedText: "旧选区", targetKeyboardTypeRawValue: 0)
        coord2.noteCaptureStarted()
        coord2.appendCapturedAudio(Data(repeating: 10, count: 32_000), rms: 0.1)
        coord2.noteStopInitiated()
        coord2.handleCaptureEnded(.stoppedByUser)
        activeSelection = "另一段选区"
        await coord2.processingTask?.value
        guard case .blockedByTargetSwitch = effect else {
            return XCTFail("Expected .blockedByTargetSwitch when selection drifted, got \(String(describing: effect))")
        }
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
    func testLateGetUserMediaAfterAudioContextFailureAndCleanLiveFinishControls() async throws {
        // 1. Late getUserMedia resolving AFTER AudioContext already rejected must still stop acquired tracks
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        let program = """
        let stops = 0, requests = 0;
        const signals = [];
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: msg => signals.push(msg.type)
        } } } };
        const navigator = { mediaDevices: {
          getUserMedia() {
            requests += 1;
            return new Promise(resolve => setTimeout(() => {
              resolve({ getTracks: () => [{ stop: () => { stops += 1; } }] });
            }, 30));
          }
        } };
        class AudioContext { constructor() { throw new Error('audio unavailable'); } }
        \(html[start..<end])
        await window.startCapture();
        await new Promise(resolve => setTimeout(resolve, 60));
        return [requests, signals.includes('failed') ? 1 : 0, stops];
        """
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        let rawCounters = try await webView.callAsyncJavaScript(program, arguments: [:], in: nil, contentWorld: .page)
        let counters = try XCTUnwrap(rawCounters as? [Int])
        XCTAssertEqual(counters, [1, 1, 1], "Late getUserMedia resolution must still stop its track after failure")

        // 2. Clean server finish positive controls on real Gemini & DashScope parsers
        let gemini = GeminiLiveTranscribeSession()
        gemini.handleIncomingData(Data(#"{"setupComplete":{}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"inputTranscription":{"text":"干净定稿"},"turnComplete":true}}"#.utf8))
        let geminiRes = try await gemini.finishAudioAndAwaitFinal(timeoutSeconds: 0.5)
        XCTAssertEqual(geminiRes.finalText, "干净定稿")

        let dash = DashScopeLiveTranscribeSession()
        dash.handleIncomingData(Data(#"{"header":{"event":"task-started"}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"百炼整句。","sentence_end":true}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        let dashRes = try await dash.finishAudioAndAwaitFinal(timeoutSeconds: 0.5)
        XCTAssertEqual(dashRes.finalText, "百炼整句。")
    }

    // MARK: - DashScope Mobile Tuning, Two-Tone Live Preview, Voice Snippets & Two-Stage Raw Restore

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

    func testLivePreviewTwoToneSegmentsForGeminiAndDashScope() {
        // 1. Pure LivePreviewSegments.split boundary handling
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "明天开会", tentative: "明天开会，下午两点"),
            LivePreviewSegments(stable: "明天开会", tentative: "，下午两点")
        )
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "Hello", tentative: "world"),
            LivePreviewSegments(stable: "Hello", tentative: " world")
        )
        XCTAssertEqual(
            LivePreviewSegments.split(stable: "今天不错", tentative: "不错"),
            LivePreviewSegments(stable: "今天不错", tentative: "")
        )

        // 2. Real DashScopeLiveTranscribeSession emits stable vs tentative segments across sentences
        let dash = DashScopeLiveTranscribeSession()
        let dashRecorded = OSAllocatedUnfairLock(initialState: [LivePreviewSegments]())
        dash.onPreviewSegmentsChanged = { seg in
            dashRecorded.withLock { $0.append(seg) }
        }
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"明天","sentence_end":false}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"明天开会。","sentence_end":true}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"下午两点","sentence_end":false}}}}"#.utf8))
        dash.handleIncomingData(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        let dashSegs = dashRecorded.withLock { $0 }
        XCTAssertEqual(dashSegs, [
            LivePreviewSegments(stable: "", tentative: "明天"),
            LivePreviewSegments(stable: "明天开会。", tentative: ""),
            LivePreviewSegments(stable: "明天开会。", tentative: "下午两点"),
            LivePreviewSegments(stable: "明天开会。下午两点", tentative: ""),
        ])

        // 3. Real GeminiLiveTranscribeSession emits tentative interim vs settled finalTranscript
        let gemini = GeminiLiveTranscribeSession()
        let geminiRecorded = OSAllocatedUnfairLock(initialState: [LivePreviewSegments]())
        gemini.onPreviewSegmentsChanged = { seg in
            geminiRecorded.withLock { $0.append(seg) }
        }
        gemini.handleIncomingData(Data(#"{"serverContent":{"interimInputTranscription":{"text":"hello"}}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"inputTranscription":{"text":"Hello world."}}}"#.utf8))
        gemini.handleIncomingData(Data(#"{"serverContent":{"interimInputTranscription":{"text":"next"}}}"#.utf8))
        let geminiSegs = geminiRecorded.withLock { $0 }
        XCTAssertEqual(geminiSegs, [
            LivePreviewSegments(stable: "", tentative: "hello"),
            LivePreviewSegments(stable: "Hello world.", tentative: ""),
            LivePreviewSegments(stable: "Hello world.", tentative: " next"),
        ])
    }

    func testVoiceSnippetMatcherVocabularyAndStandbyFingerprint() throws {
        let snippets = [
            VoiceSnippet(trigger: "我的邮箱", content: "hi@example.com"),
            VoiceSnippet(trigger: "My Address", content: "No. 1 Park Road"),
            VoiceSnippet(trigger: "空白内容", content: "   "),
        ]
        XCTAssertEqual(VoiceSnippetMatcher.match(utterance: "  我的邮箱。 ", in: snippets)?.content, "hi@example.com")
        XCTAssertEqual(VoiceSnippetMatcher.match(utterance: "my address!", in: snippets)?.content, "No. 1 Park Road")
        // Substrings MUST never match
        XCTAssertNil(VoiceSnippetMatcher.match(utterance: "请发到我的邮箱吧", in: snippets))
        XCTAssertNil(VoiceSnippetMatcher.match(utterance: "空白内容", in: snippets))

        var s1 = VoketSettings.defaultSettings()
        s1.customVocabularyText = "Voket\n我的邮箱"
        s1.voiceSnippets = snippets
        // Snippet triggers enter ASR hotwords (case-insensitive deduped), while snippet content NEVER leaks to ASR hotwords
        XCTAssertEqual(s1.effectiveASRVocabulary, ["Voket", "我的邮箱", "My Address"])
        XCTAssertFalse(s1.effectiveASRVocabulary.contains("hi@example.com"))

        // Standby WebSocket fingerprint invalidates when voice snippet triggers change
        let fp1 = StandbyPrewarmPolicy.fingerprint(for: s1, apiKey: "sk-test-123456")
        var s2 = s1
        s2.voiceSnippets.append(VoiceSnippet(trigger: "会议链接", content: "https://meet.example.com/1"))
        let fp2 = StandbyPrewarmPolicy.fingerprint(for: s2, apiKey: "sk-test-123456")
        XCTAssertNotEqual(fp1, fp2)

        // Legacy settings JSON without `voiceSnippets` decodes cleanly to []
        let legacyJSON = #"{"pipelineMode":"twoStage","asrProvider":"gemini","asrBaseURL":"https://generativelanguage.googleapis.com","asrModel":"gemini-transcribe-1","languageHint":"","enableCleanupInTwoStage":true,"shareProviderForCleanup":true,"cleanupProvider":"gemini","cleanupBaseURL":"https://generativelanguage.googleapis.com","cleanupModel":"gemini-3.5-flash-lite","cleanupPrompt":"test","customVocabularyText":"","timeoutSeconds":30,"appendTrailingSpaceForLatin":false}"#
        let decoded = try JSONDecoder().decode(VoketSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.voiceSnippets.isEmpty)
    }

    @MainActor
    func testVoiceSnippetTwoStageShortCircuitAndLiveExpansion() async throws {
        let suiteName = "dev.voket.Voket.tests.snippets.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        let keychain = SharedKeychain(service: suiteName, accessGroup: nil)
        let oldHandler = MockCloudURLProtocol.handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer {
            session.invalidateAndCancel()
            MockCloudURLProtocol.handler = oldHandler
            keychain.delete(account: "api_key_siliconflow")
            keychain.delete(account: "api_key_dashscope")
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. Two-Stage mode MUST bypass Stage 2 LLM completely when ASR matches a snippet trigger
        let llmCallCount = OSAllocatedUnfairLock(initialState: 0)
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.path.hasSuffix("/audio/transcriptions") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"text":"我的邮箱。"}"#.utf8))
            }
            if url.path.hasSuffix("/chat/completions") {
                llmCallCount.withLock { $0 += 1 }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"choices":[{"message":{"content":"改写后"}}]}"#.utf8))
            }
            throw URLError(.badURL)
        }

        var twoStageSettings = VoketSettings.defaultSettings()
        twoStageSettings.applyPreset(.siliconFlowSenseVoice)
        twoStageSettings.voiceSnippets = [VoiceSnippet(trigger: "我的邮箱", content: "secret@example.com")]
        let pipeline = CloudDictationPipeline(client: CloudDictationClient(session: session), historyStore: DictationHistoryStore(defaults: defaults))
        var pcm = Data(count: 16_000)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count { samples[i] = Int16(2400).littleEndian }
        }
        let outcome = try await pipeline.process(
            pcmData: pcm,
            settings: twoStageSettings,
            keys: ResolvedAPIKeys(asrKey: "sk-mock", cleanupKey: "sk-mock")
        )
        XCTAssertEqual(outcome.finalText, "secret@example.com")
        XCTAssertEqual(outcome.expandedSnippetTrigger, "我的邮箱")
        XCTAssertFalse(outcome.didRunCleanup)
        XCTAssertEqual(llmCallCount.withLock { $0 }, 0, "Stage 2 LLM must not be called when a local voice snippet expands")

        // 2. Live Streaming expands verbatim, never strips trailing '.', never auto-submits, and skips Speak-to-Edit
        let store = VoketConfigStore(defaults: defaults, keychain: keychain)
        var liveSettings = VoketSettings.defaultSettings()
        liveSettings.applyPreset(.dashscopeLiveStream)
        liveSettings.voiceSnippets = [VoiceSnippet(trigger: "会议链接", content: "https://meet.example.com/room.")]
        store.saveSettings(liveSettings)
        store.setAPIKey("sk-dash-mock", for: .dashscope, baseURL: liveSettings.asrBaseURL)

        let socket1 = MockRealtimeSession()
        socket1.resultToReturn = LiveTranscribeResult(finalText: "会议链接。", usage: nil, postStopMs: 15)
        let coord = KeyboardDictationCoordinator(
            configStore: store,
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir),
            pipeline: pipeline,
            realtimeSessionFactory: { _, _, _ in socket1 }
        )
        let docID = UUID()
        coord.insertionContextProvider = { (true, false, TextContextFormatter.keyboardTypeURLRawValue) }
        coord.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        coord.targetIdentityProvider = { (docID, nil) }
        _ = coord.markCaptureReady()

        var effect: CoordinatorCompletionEffect?
        coord.onCompletion = { effect = $0 }
        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: TextContextFormatter.keyboardTypeURLRawValue)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(pcm, rms: 0.1)
        coord.autoSubmitReturnOnCompletion = true
        coord.noteStopInitiated()
        coord.handleCaptureEnded(.stoppedByUser)
        await coord.processingTask?.value

        guard case .insertedText(let text, let autoSubmit, let statusMsg, _) = effect else {
            return XCTFail("Expected .insertedText for snippet, got \(String(describing: effect))")
        }
        XCTAssertEqual(text, "https://meet.example.com/room.", "Snippet must insert verbatim even in URL fields")
        XCTAssertFalse(autoSubmit, "Expanded voice snippets must never auto-submit return")
        XCTAssertTrue(statusMsg.contains(VoketL10n.tr("keyboard.complete.snippet", "").trimmingCharacters(in: .whitespaces).prefix(2)))
        XCTAssertNil(coord.pendingRawRestore)
        XCTAssertEqual(coord.lastUndoAction, .deleteInserted(count: text.count))

        // 3. Speak-to-Edit MUST NOT expand a snippet even if the spoken command matches a trigger
        let socket2 = MockRealtimeSession()
        socket2.resultToReturn = LiveTranscribeResult(finalText: "会议链接", usage: nil, postStopMs: 15)
        let coordEdit = KeyboardDictationCoordinator(
            configStore: store,
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir),
            pipeline: pipeline,
            realtimeSessionFactory: { _, _, _ in socket2 }
        )
        coordEdit.insertionContextProvider = { (true, false, 0) }
        coordEdit.textContextProvider = { ("", 0) }
        coordEdit.targetIdentityProvider = { (docID, "旧文本") }
        _ = coordEdit.markCaptureReady()
        var editEffect: CoordinatorCompletionEffect?
        coordEdit.onCompletion = { editEffect = $0 }
        try coordEdit.prepareToStartRecording(selectedText: "旧文本", targetKeyboardTypeRawValue: 0)
        coordEdit.noteCaptureStarted()
        coordEdit.appendCapturedAudio(pcm, rms: 0.1)
        coordEdit.noteStopInitiated()
        coordEdit.handleCaptureEnded(.stoppedByUser)
        await coordEdit.processingTask?.value
        guard case .insertedText(let editedText, _, _, _) = editEffect else {
            return XCTFail("Expected Speak-to-Edit rewrite, got \(String(describing: editEffect))")
        }
        XCTAssertEqual(editedText, "改写后")
    }

    @MainActor
    func testTwoStageTransientRawRestoreVerificationAndUndo() async throws {
        let suiteName = "dev.voket.Voket.tests.rawrestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        let keychain = SharedKeychain(service: suiteName, accessGroup: nil)
        let oldHandler = MockCloudURLProtocol.handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer {
            session.invalidateAndCancel()
            MockCloudURLProtocol.handler = oldHandler
            keychain.delete(account: "api_key_openai_official")
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.openAI)
        store.saveSettings(settings)
        store.setAPIKey("sk-openai-mock", for: .openAICompatible, baseURL: settings.asrBaseURL)

        let pipeline = CloudDictationPipeline(client: CloudDictationClient(session: session), historyStore: DictationHistoryStore(defaults: defaults))
        let coord = KeyboardDictationCoordinator(
            configStore: store,
            historyStore: DictationHistoryStore(defaults: defaults),
            failedVault: FailedDictationVault(directoryURL: tempDir),
            pipeline: pipeline,
            realtimeSessionFactory: { _, _, _ in nil }
        )
        let docA = UUID()
        let docB = UUID()
        coord.insertionContextProvider = { (true, false, 0) }
        coord.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        coord.targetIdentityProvider = { (docA, nil) }
        _ = coord.markCaptureReady()

        var pcm = Data(count: 16_000)
        pcm.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count { samples[i] = Int16(2400).littleEndian }
        }

        // 1. Two-Stage rewrite differs from raw -> arms pendingRawRestore + 4.0s caption
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let body = url.path.hasSuffix("/audio/transcriptions")
                ? #"{"text":"嗯那个明天开会"}"#
                : #"{"choices":[{"message":{"content":"明天开会。"}}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        var effect: CoordinatorCompletionEffect?
        coord.onCompletion = { effect = $0 }
        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(pcm, rms: 0.1)
        coord.noteStopInitiated()
        coord.handleCaptureEnded(.stoppedByUser)
        await coord.processingTask?.value

        guard case .insertedText(let inserted, false, _, let dismissDelay) = effect else {
            return XCTFail("Expected .insertedText, got \(String(describing: effect))")
        }
        XCTAssertEqual(inserted, "明天开会。")
        XCTAssertEqual(dismissDelay, 4.0, accuracy: 0.01)
        XCTAssertEqual(
            coord.pendingRawRestore,
            RawTranscriptRestoreState(insertedText: "明天开会。", rawText: "嗯那个明天开会", documentIdentifier: docA)
        )

        // Verification rejects wrong doc, active selection, or moved cursor
        XCTAssertFalse(coord.canExecuteRawRestore(documentContextBeforeInput: "明天开会。", selectedText: nil, currentDocumentIdentifier: docB))
        XCTAssertFalse(coord.canExecuteRawRestore(documentContextBeforeInput: "明天开会。", selectedText: "选中", currentDocumentIdentifier: docA))
        XCTAssertFalse(coord.canExecuteRawRestore(documentContextBeforeInput: "光标移走了", selectedText: nil, currentDocumentIdentifier: docA))
        XCTAssertTrue(coord.canExecuteRawRestore(documentContextBeforeInput: "前缀明天开会。", selectedText: nil, currentDocumentIdentifier: docA))

        let restored = try XCTUnwrap(coord.consumeVerifiedRawRestore(
            documentContextBeforeInput: "前缀明天开会。",
            selectedText: nil,
            currentDocumentIdentifier: docA
        ))
        XCTAssertEqual(restored.rawText, "嗯那个明天开会")
        XCTAssertNil(coord.pendingRawRestore)

        // Applying raw restore arms verified Undo back to polished text
        coord.recordRawRestoreApplied(rawText: restored.rawText, previousPolishedText: restored.insertedText, documentIdentifier: docA)
        let undoCmd = coord.consumeVerifiedUndo(
            documentContextBeforeInput: "前缀嗯那个明天开会",
            selectedText: nil,
            currentDocumentIdentifier: docA
        )
        XCTAssertEqual(undoCmd, .replaceText(expectedSuffix: "嗯那个明天开会", restoreText: "明天开会。"))

        // 2. Identical raw & polished text MUST NOT arm pendingRawRestore
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let body = url.path.hasSuffix("/audio/transcriptions")
                ? #"{"text":"明天开会。"}"#
                : #"{"choices":[{"message":{"content":"明天开会。"}}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(pcm, rms: 0.1)
        coord.noteStopInitiated()
        coord.handleCaptureEnded(.stoppedByUser)
        await coord.processingTask?.value
        XCTAssertNil(coord.pendingRawRestore)

        // 3. Auto-submitted Two-Stage dictation MUST NOT arm pendingRawRestore
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let body = url.path.hasSuffix("/audio/transcriptions")
                ? #"{"text":"嗯那个发出去"}"#
                : #"{"choices":[{"message":{"content":"发出去。"}}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(pcm, rms: 0.1)
        coord.autoSubmitReturnOnCompletion = true
        coord.noteStopInitiated()
        coord.handleCaptureEnded(.stoppedByUser)
        await coord.processingTask?.value
        XCTAssertNil(coord.pendingRawRestore)
    }
}

private final class MockRealtimeSession: RealtimeTranscribeSessionProtocol, Sendable {
    private struct State: Sendable {
        var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)?
        var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)?
        var onError: (@Sendable (Error) -> Void)?
        var isClosed = false
        var appendedBytes = 0
        var resultToReturn = LiveTranscribeResult(finalText: "mock", usage: nil, postStopMs: 20)
        var errorToThrow: Error?
    }

    let createdAt = ContinuousClock.now
    private let state = OSAllocatedUnfairLock(initialState: State())

    var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)? {
        get { state.withLock { $0.onDisplayTextChanged } }
        set { state.withLock { $0.onDisplayTextChanged = newValue } }
    }

    var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)? {
        get { state.withLock { $0.onPreviewSegmentsChanged } }
        set { state.withLock { $0.onPreviewSegmentsChanged = newValue } }
    }

    var onError: (@Sendable (Error) -> Void)? {
        get { state.withLock { $0.onError } }
        set { state.withLock { $0.onError = newValue } }
    }

    var isUsableForPrewarm: Bool {
        state.withLock { !$0.isClosed }
    }

    var resultToReturn: LiveTranscribeResult {
        get { state.withLock { $0.resultToReturn } }
        set { state.withLock { $0.resultToReturn = newValue } }
    }

    var errorToThrow: Error? {
        get { state.withLock { $0.errorToThrow } }
        set { state.withLock { $0.errorToThrow = newValue } }
    }

    func emitPartial(_ text: String) {
        let cb = state.withLock { $0.onDisplayTextChanged }
        cb?(text, false)
    }

    func appendPCM(_ data: Data) {
        state.withLock { $0.appendedBytes += data.count }
    }

    func finishAudioAndAwaitFinal(timeoutSeconds: Double) async throws -> LiveTranscribeResult {
        let (err, res) = state.withLock { s -> (Error?, LiveTranscribeResult) in
            s.isClosed = true
            return (s.errorToThrow, s.resultToReturn)
        }
        if let err { throw err }
        return res
    }

    func cancel() {
        state.withLock { $0.isClosed = true }
    }
}

private final class ThreadSafeTranscriptRecorder: Sendable {
    struct Entry: Equatable, Sendable {
        let text: String
        let isFinal: Bool
    }

    private let entries = OSAllocatedUnfairLock(initialState: [Entry]())

    func record(text: String, isFinal: Bool) {
        entries.withLock {
            $0.append(Entry(text: text, isFinal: isFinal))
        }
    }

    func snapshot() -> [Entry] {
        entries.withLock { $0 }
    }
}

private final class MockCloudURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    static var handler: Handler? {
        get { handlerLock.withLock { $0 } }
        set { handlerLock.withLock { $0 = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}


// MARK: - Voket 1.2.0 regression cases
// Append to Tests/VoketTests.swift to reuse its private test doubles.
// No network, microphone or production credentials are required.
final class VoketReviewTests: XCTestCase {
    @MainActor
    private func withFixture(
        preset: ProviderPreset, live: (any RealtimeTranscribeSessionProtocol)? = nil,
        run: (KeyboardDictationCoordinator, MockRealtimeSession, CloudDictationClient) async throws -> Void
    ) async throws {
        let id = "dev.voket.review." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let keychain = SharedKeychain(service: id, accessGroup: nil)
        let store = VoketConfigStore(defaults: defaults, keychain: keychain)
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(preset)
        settings.asrBaseURL = "https://a.invalid/v1"
        settings.cleanupBaseURL = settings.asrBaseURL
        store.saveSettings(settings)
        let slot = settings.asrProvider.keychainAccount(forBaseURL: settings.asrBaseURL)
        let oldHandler = MockCloudURLProtocol.handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockCloudURLProtocol.self]
        let session = URLSession(configuration: cfg)
        defer {
            session.invalidateAndCancel()
            MockCloudURLProtocol.handler = oldHandler
            keychain.delete(account: slot)
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        MockCloudURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        store.setAPIKey("fixture-only", for: settings.asrProvider, baseURL: settings.asrBaseURL)
        guard store.resolvedAPIKeys(for: settings).asrKey == "fixture-only" else {
            XCTFail("Isolated test keychain unavailable")
            return
        }

        let history = DictationHistoryStore(defaults: defaults)
        let client = CloudDictationClient(session: session)
        let socket = MockRealtimeSession()
        let coordinator = KeyboardDictationCoordinator(
            configStore: store, historyStore: history, failedVault: FailedDictationVault(directoryURL: directory),
            pipeline: CloudDictationPipeline(client: client, historyStore: history),
            realtimeSessionFactory: { settings, _, _ in settings.pipelineMode == .realtimeStreaming ? (live ?? socket) : nil }
        )
        coordinator.insertionContextProvider = { (true, false, 0) }
        coordinator.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        _ = coordinator.markCaptureReady()
        try await run(coordinator, socket, client)
    }

    @MainActor
    private func submit(
        _ coordinator: KeyboardDictationCoordinator, selection: String? = nil,
        send: Bool = false, disappearBeforeResult: Bool = false
    ) async throws -> CoordinatorCompletionEffect {
        var effect: CoordinatorCompletionEffect?
        coordinator.onCompletion = { effect = $0 }
        try coordinator.prepareToStartRecording(selectedText: selection, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(Data(repeating: 10, count: 32_000), rms: 0.1)
        coordinator.autoSubmitReturnOnCompletion = send
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)
        if disappearBeforeResult {
            // Invalidate while the live task is pending. Reopen before the HTTP response.
            coordinator.handleViewWillDisappear(isCapturing: false)
            XCTAssertNil(coordinator.activeDictationToken)
            _ = coordinator.reloadActiveSettings()
        }
        await coordinator.processingTask?.value
        // A failed live request can replace processingTask with a new HTTP task.
        await coordinator.processingTask?.value
        return try XCTUnwrap(effect)
    }

    private static func respond(asr: String, cleanup: String) {
        MockCloudURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let data = url.path.hasSuffix("/audio/transcriptions")
                ? Data(asr.utf8) : Data(cleanup.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
    }

    @MainActor
    func testSuccessfulEditControl() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, _ in
            Self.respond(asr: #"{"text":"翻译成英语"}"#, cleanup: #"{"choices":[{"message":{"content":"Tomorrow"}}]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .insertedText("Tomorrow", false, _, _) = effect else { return XCTFail("\(effect)") }
        }
    }

    @MainActor
    func testUnrecognizedEditPreservesSelection() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, _ in
            Self.respond(asr: #"{"text":""}"#, cleanup: #"{"choices":[]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .statusNotice = effect else { return XCTFail("Empty ASR must not edit text. Received \(effect)") }
        }
    }

    @MainActor
    func testEmptyRewriteDoesNotInsertSpokenCommand() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, _ in
            Self.respond(asr: #"{"text":"翻译成英语"}"#, cleanup: #"{"choices":[{"message":{"content":""}}]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .statusNotice = effect else { return XCTFail("Empty rewrite must preserve source. Received \(effect)") }
        }
    }

    @MainActor
    func testInvalidatedRecordingCannotAutoSendAfterFallback() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, _ in
            socket.errorToThrow = URLError(.timedOut)
            let fallback = #"{"output":{"choices":[{"message":{"content":[{"text":"来自旧输入框"}]}}]}}"#
            Self.respond(asr: fallback, cleanup: fallback)
            let effect = try await submit(coordinator, send: true, disappearBeforeResult: true)
            guard case .blockedByTargetSwitch = effect else { return XCTFail("Old recording produced \(effect)") }
        }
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
        try await withFixture(preset: .groqFast) { coordinator, _, client in
            MockCloudURLProtocol.handler = { request in
                let url = try XCTUnwrap(request.url)
                if url.path.hasSuffix("/audio/transcriptions") { throw URLError(.cannotConnectToHost) }
                let data = Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            let settings = coordinator.activeSettings
            let keys = coordinator.configStore.resolvedAPIKeys(for: settings)
            do {
                let message = try await client.testConnectivity(settings: settings, keys: keys)
                XCTFail("Unreachable ASR reported success. Received \(message)")
            } catch {
                // The ASR endpoint is intentionally offline.
            }
        }
    }

    @MainActor
    func testInvalidatedRecordingWithoutFallbackControl() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, _ in
            socket.resultToReturn = LiveTranscribeResult(finalText: "来自旧输入框", usage: nil, postStopMs: 10)
            let effect = try await submit(coordinator, send: true, disappearBeforeResult: true)
            guard case .blockedByTargetSwitch = effect else { return XCTFail("\(effect)") }
        }
    }

    @MainActor
    func testGeminiWithoutFinalFramePreservesSelection() async throws {
        // Drive the real parser and timeout locally. No socket is opened.
        let gemini = GeminiLiveTranscribeSession()
        gemini.handleIncomingData(Data(#"{"setupComplete":{}}"#.utf8))
        try await withFixture(preset: .geminiLiveStream, live: gemini) { coordinator, _, _ in
            let effect = try await submit(coordinator, selection: "明天")
            guard case .statusNotice = effect else { return XCTFail("No final frame. Received \(effect)") }
            XCTAssertNotNil(coordinator.failedVault.peekValidMeta(), "Offline fallback must preserve the recording")
        }
    }

    @MainActor
    func testDashScopeDraftAloneCannotAutoSend() async throws {
        let dash = DashScopeLiveTranscribeSession()
        dash.handleIncomingData(Data(#"{"header":{"event":"task-started"}}"#.utf8))
        let draft = #"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"其实我","sentence_end":false}}}}"#
        dash.handleIncomingData(Data(draft.utf8))
        try await withFixture(preset: .dashscopeLiveStream, live: dash) { coordinator, _, _ in
            let effect = try await submit(coordinator, send: true)
            guard case .statusNotice = effect else { return XCTFail("No final frame. Received \(effect)") }
            XCTAssertNotNil(coordinator.failedVault.peekValidMeta(), "Offline fallback must preserve the recording")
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

    @MainActor
    func testRetryKeepsExactTrailingEditTarget() async throws {
        try await withFixture(preset: .geminiLiveStream) { coordinator, _, _ in
            let suffix = "Hello "
            coordinator.textContextProvider = { (suffix, 0) }
            var effect: CoordinatorCompletionEffect?
            coordinator.onCompletion = { effect = $0 }
            _ = try XCTUnwrap(coordinator.failedVault.save(
                pcmData: Data(repeating: 10, count: 32_000), selectedTextForEdit: suffix, errorSummary: "offline"
            ))
            let result = #"{"outputs":[{"type":"text","text":"你好"}]}"#
            Self.respond(asr: result, cleanup: result)
            XCTAssertTrue(coordinator.retrySavedRecording(fallbackSelectedText: nil, targetKeyboardTypeRawValue: 0))
            await coordinator.processingTask?.value
            let value = try XCTUnwrap(effect)
            guard case .replaceTrailingText(suffix, _, _, _) = value else { return XCTFail("Retry produced \(value)") }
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

    @MainActor
    func testFailedAudioContextStopsAcquiredTrack() async throws {
        let html = WebAudioCapturePage.makeHTML()
        let start = try XCTUnwrap(html.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>")).lowerBound
        // Shadow both resources before loading the production script. No hardware is used.
        let program = """
        let stops = 0, requests = 0;
        const signals = [];
        const window = { webkit: { messageHandlers: { capture: {
          postMessage: msg => signals.push(msg.type)
        } } } };
        const navigator = { mediaDevices: {
          async getUserMedia() {
            requests += 1;
            return { getTracks: () => [{ stop: () => { stops += 1; } }] };
          }
        } };
        class AudioContext { constructor() { throw new Error('audio unavailable'); } }
        \(html[start..<end])
        await window.startCapture();
        await new Promise(resolve => setTimeout(resolve, 10));
        return [requests, signals.includes('failed') ? 1 : 0, stops];
        """
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: cfg)
        let result = try await webView.callAsyncJavaScript(program, arguments: [:], in: nil, contentWorld: .page)
        let counters = try XCTUnwrap(result as? [Int])
        XCTAssertEqual(counters[1], 1, "Expected a capture failure")
        XCTAssertEqual(counters[2], counters[0], "Stop every acquired stream on failure")
    }
}

extension VoketReviewTests {
    @MainActor
    func testV122PlainRetryDoesNotRepurposeNewSelection() async throws {
        try await withFixture(preset: .openAI) { c, _, _ in
            var settings = c.activeSettings
            settings.enableCleanupInTwoStage = false
            c.configStore.saveSettings(settings)
            let doc = UUID()
            let unrelated = "OTHER-PARAGRAPH-123"
            c.targetIdentityProvider = { (doc, unrelated) }
            _ = try XCTUnwrap(c.failedVault.save(
                pcmData: Data(repeating: 10, count: 32_000), selectedTextForEdit: nil, errorSummary: "offline"
            ))
            let forwarded = OSAllocatedUnfairLock(initialState: false)
            MockCloudURLProtocol.handler = { request in
                let url = try XCTUnwrap(request.url)
                if url.path.hasSuffix("/chat/completions") {
                    // URLProtocol can receive a stream instead of the original Data.
                    var bytes = request.httpBody ?? Data()
                    if bytes.isEmpty, let stream = request.httpBodyStream {
                        stream.open()
                        defer { stream.close() }
                        var buf = [UInt8](repeating: 0, count: 4096)
                        while stream.hasBytesAvailable {
                            let n = stream.read(&buf, maxLength: buf.count)
                            if n <= 0 { break }
                            bytes.append(contentsOf: buf.prefix(n))
                        }
                    }
                    XCTAssertFalse(bytes.isEmpty, "Could not inspect mock POST")
                    let found = String(decoding: bytes, as: UTF8.self).contains(unrelated)
                    forwarded.withLock { $0 = $0 || found }
                }
                let body = url.path.hasSuffix("/audio/transcriptions")
                    ? #"{"text":"明天开会"}"# : #"{"choices":[{"message":{"content":"改写完成"}}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            var effect: CoordinatorCompletionEffect?
            c.onCompletion = { effect = $0 }
            _ = c.retrySavedRecording(fallbackSelectedText: unrelated, targetKeyboardTypeRawValue: 0)
            await c.processingTask?.value
            XCTAssertFalse(forwarded.withLock { $0 }, "Unrelated text in a new editing request. Effect: \(String(describing: effect))")
        }
    }
}
