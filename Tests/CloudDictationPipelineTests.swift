import Foundation
import os
import XCTest

final class CloudDictationPipelineTests: XCTestCase {
    func testPipelineEndToEndAndSpeakToEditWithMockURLProtocol() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }

        fixture.stub { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/audio/transcriptions") {
                let data = Data(#"{"text":"<|zh|><|NEUTRAL|>把明天改成下周三下午两点"}"#.utf8)
                return try request.mockSuccess(data)
            }
            if url.contains("/chat/completions") {
                let data = Data(#"{"choices":[{"message":{"content":"我们下周三下午两点开会。"}}],"usage":{"prompt_tokens":190,"completion_tokens":16,"total_tokens":206}}"#.utf8)
                return try request.mockSuccess(data)
            }
            throw URLError(.badURL)
        }

        let pcm = audiblePCMData()

        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.siliconFlowSenseVoice)

        let outcome = try await fixture.pipeline.process(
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
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }

        let sawDashScopeWAV = OSAllocatedUnfairLock(initialState: false)
        let sawDashScopeEditLLM = OSAllocatedUnfairLock(initialState: false)

        fixture.stub { request in
            let url = request.url?.absoluteString ?? ""
            let bodyData = try request.readTestBody()
            let bodyStr = String(decoding: bodyData, as: UTF8.self)
            if url.contains("/multimodal-generation/generation") {
                if bodyStr.contains("data:audio/wav;base64,") && bodyStr.contains("qwen-audio-4-asr") {
                    sawDashScopeWAV.withLock { $0 = true }
                }
                let data = Data(#"{"output":{"choices":[{"message":{"content":[{"text":"改成13"}]}}]},"usage":{"input_tokens":80,"output_tokens":4,"total_tokens":84}}"#.utf8)
                return try request.mockSuccess(data)
            }
            if url.contains("/compatible-mode/v1/chat/completions") {
                if bodyStr.contains("\"qwen-flash\"")
                    && bodyStr.contains("\"enable_thinking\":false")
                    && bodyStr.contains("<selected_text>\\n12\\n</selected_text>") {
                    sawDashScopeEditLLM.withLock { $0 = true }
                }
                let data = Data(#"{"choices":[{"message":{"content":"13"}}],"usage":{"prompt_tokens":120,"completion_tokens":2,"total_tokens":122}}"#.utf8)
                return try request.mockSuccess(data)
            }
            throw URLError(.badURL)
        }

        let pcm = audiblePCMData()

        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        // Also verify legacy retired `qwen-turbo` auto-migrates to `qwen-flash`
        settings.cleanupModel = "qwen-turbo"

        let outcome = try await fixture.pipeline.process(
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
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }

        // 1. Two-Stage mode MUST bypass Stage 2 LLM completely when ASR matches a snippet trigger
        let llmCallCount = OSAllocatedUnfairLock(initialState: 0)
        fixture.stub { request in
            let url = try XCTUnwrap(request.url)
            if url.path.hasSuffix("/audio/transcriptions") {
                return try request.mockSuccess(Data(#"{"text":"我的邮箱。"}"#.utf8))
            }
            if url.path.hasSuffix("/chat/completions") {
                llmCallCount.withLock { $0 += 1 }
                return try request.mockSuccess(Data(#"{"choices":[{"message":{"content":"改写后"}}]}"#.utf8))
            }
            throw URLError(.badURL)
        }

        var twoStageSettings = VoketSettings.defaultSettings()
        twoStageSettings.applyPreset(.siliconFlowSenseVoice)
        twoStageSettings.voiceSnippets = [VoiceSnippet(trigger: "我的邮箱", content: "secret@example.com")]
        let pcm = audiblePCMData()
        let outcome = try await fixture.pipeline.process(
            pcmData: pcm,
            settings: twoStageSettings,
            keys: ResolvedAPIKeys(asrKey: "sk-mock", cleanupKey: "sk-mock")
        )
        XCTAssertEqual(outcome.finalText, "secret@example.com")
        XCTAssertEqual(outcome.expandedSnippetTrigger, "我的邮箱")
        XCTAssertFalse(outcome.didRunCleanup)
        XCTAssertEqual(llmCallCount.withLock { $0 }, 0, "Stage 2 LLM must not be called when a local voice snippet expands")

        // 2. Live Streaming expands verbatim, never strips trailing '.', never auto-submits, and skips Speak-to-Edit

        var liveSettings = VoketSettings.defaultSettings()
        liveSettings.applyPreset(.dashscopeLiveStream)
        liveSettings.voiceSnippets = [VoiceSnippet(trigger: "会议链接", content: "https://meet.example.com/room.")]
        try fixture.configure(liveSettings)

        let socket1 = MockRealtimeSession()
        socket1.resultToReturn = LiveTranscribeResult(finalText: "会议链接。", usage: nil, postStopMs: 15)
        let coord = fixture.makeCoordinator { _, _, _ in socket1 }
        let docID = UUID()
        coord.insertionContextProvider = { (true, false, TextContextFormatter.keyboardTypeURLRawValue) }
        coord.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        coord.targetIdentityProvider = { (docID, nil) }
        _ = coord.markCaptureReady()

        let effect = try await submit(
            coord, send: true, keyboardType: TextContextFormatter.keyboardTypeURLRawValue, pcm: pcm
        )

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
        let coordEdit = fixture.makeCoordinator { _, _, _ in socket2 }
        coordEdit.insertionContextProvider = { (true, false, 0) }
        coordEdit.textContextProvider = { ("", 0) }
        coordEdit.targetIdentityProvider = { (docID, "旧文本") }
        _ = coordEdit.markCaptureReady()
        let editEffect = try await submit(coordEdit, selection: "旧文本", pcm: pcm)
        guard case .insertedText(let editedText, _, _, _) = editEffect else {
            return XCTFail("Expected Speak-to-Edit rewrite, got \(String(describing: editEffect))")
        }
        XCTAssertEqual(editedText, "改写后")
    }
}
