import Foundation
import XCTest

final class DictationEditingTests: XCTestCase {
    @MainActor
    func testVerifiedUndoBlocksCursorMoveDocumentSwitchSelectionAndRestoresRevisions() async throws {
        let docA = UUID()
        let docB = UUID()
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)
        let socket = MockRealtimeSession()
        socket.resultToReturn = LiveTranscribeResult(finalText: "你好世界", usage: nil, postStopMs: 20)
        let coordinator = fixture.makeCoordinator { _, _, _ in socket }
        coordinator.targetIdentityProvider = { (docA, nil) }
        coordinator.insertionContextProvider = { (true, false, 0) }
        coordinator.textContextProvider = { ("旧文本", 0) }
        _ = coordinator.markCaptureReady()

        // 1. Normal insert verified on docA
        let effect = try await submit(coordinator)
        guard case .insertedText("你好世界", false, _, _) = effect else {
            return XCTFail("Expected normal dictation, got \(effect)")
        }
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
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        let socket = MockRealtimeSession()
        let coordinator = fixture.makeCoordinator { _, _, _ in socket }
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

        fixture.stub { request in
            let data = Data(#"{"choices":[{"message":{"content":"新文本"}}]}"#.utf8)
            return try request.mockSuccess(data)
        }
        let socket2 = MockRealtimeSession()
        socket2.resultToReturn = LiveTranscribeResult(finalText: "改一下", usage: nil, postStopMs: 20)
        let coord2 = fixture.makeCoordinator { _, _, _ in socket2 }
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

    @MainActor
    func testTwoStageTransientRawRestoreVerificationAndUndo() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.openAI)
        try fixture.configure(settings)
        let coord = fixture.makeCoordinator()
        let docA = UUID()
        let docB = UUID()
        coord.insertionContextProvider = { (true, false, 0) }
        coord.textContextProvider = { ("", TextContextFormatter.returnKeySendRawValue) }
        coord.targetIdentityProvider = { (docA, nil) }
        _ = coord.markCaptureReady()

        let pcm = audiblePCMData()

        // 1. Two-Stage rewrite differs from raw -> arms pendingRawRestore + 4.0s caption
        fixture.respond(asr: #"{"text":"嗯那个明天开会"}"#, cleanup: #"{"choices":[{"message":{"content":"明天开会。"}}]}"#)
        let effect = try await submit(coord, pcm: pcm)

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
        fixture.respond(asr: #"{"text":"明天开会。"}"#, cleanup: #"{"choices":[{"message":{"content":"明天开会。"}}]}"#)
        _ = try await submit(coord, pcm: pcm)
        XCTAssertNil(coord.pendingRawRestore)

        // 3. Auto-submitted Two-Stage dictation MUST NOT arm pendingRawRestore
        fixture.respond(asr: #"{"text":"嗯那个发出去"}"#, cleanup: #"{"choices":[{"message":{"content":"发出去。"}}]}"#)
        _ = try await submit(coord, send: true, pcm: pcm)
        XCTAssertNil(coord.pendingRawRestore)
    }

    @MainActor
    func testSuccessfulEditControl() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, fixture in
            fixture.respond(asr: #"{"text":"翻译成英语"}"#, cleanup: #"{"choices":[{"message":{"content":"Tomorrow"}}]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .insertedText("Tomorrow", false, _, _) = effect else { return XCTFail("\(effect)") }
        }
    }

    @MainActor
    func testUnrecognizedEditPreservesSelection() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, fixture in
            fixture.respond(asr: #"{"text":""}"#, cleanup: #"{"choices":[]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .statusNotice = effect else { return XCTFail("Empty ASR must not edit text. Received \(effect)") }
        }
    }

    @MainActor
    func testEmptyRewriteDoesNotInsertSpokenCommand() async throws {
        try await withFixture(preset: .openAI) { coordinator, _, fixture in
            fixture.respond(asr: #"{"text":"翻译成英语"}"#, cleanup: #"{"choices":[{"message":{"content":""}}]}"#)
            let effect = try await submit(coordinator, selection: "明天")
            guard case .statusNotice = effect else { return XCTFail("Empty rewrite must preserve source. Received \(effect)") }
        }
    }

    @MainActor
    func testLiveStreamAppliesLocalAliasReplacementBeforeDelivery() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, fixture in
            var settings = coordinator.activeSettings
            settings.customVocabularyText = "压某 -> YAML\nsequel lite -> SQLite"
            try fixture.configure(settings)
            socket.resultToReturn = LiveTranscribeResult(
                finalText: "用压某和 Sequel Lite 跑通",
                usage: nil,
                postStopMs: 25
            )
            let effect = try await submit(coordinator)
            guard case .insertedText(let text, false, _, _) = effect else {
                return XCTFail("Expected .insertedText, got \(effect)")
            }
            XCTAssertEqual(text, "用YAML和 SQLite 跑通")
        }
    }

    @MainActor
    func testBlockedTargetSwitchRetainsRecoveryTextAndSupportsManualInsertUndo() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        let socket = MockRealtimeSession()
        socket.resultToReturn = LiveTranscribeResult(finalText: "切框保留文本", usage: nil, postStopMs: 18)
        let coord = fixture.makeCoordinator { _, _, _ in socket }

        let docA = UUID()
        let docB = UUID()
        var currentDoc = docA
        coord.insertionContextProvider = { (true, false, 0) }
        coord.targetIdentityProvider = { (currentDoc, nil) }
        _ = coord.markCaptureReady()

        let completion = CompletionRecorder(coord)
        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(audiblePCMData(), rms: 0.12)
        currentDoc = docB
        coord.noteStopInitiated()
        coord.handleCaptureEnded(.stoppedByUser)

        let effect = try await completion.next()
        XCTAssertEqual(effect, .blockedByTargetSwitch(showNoticeIfVisible: true))
        XCTAssertEqual(coord.pendingBlockedRecoveryText, "切框保留文本")

        let recovered = try XCTUnwrap(coord.consumeBlockedRecoveryText())
        XCTAssertEqual(recovered, "切框保留文本")
        XCTAssertNil(coord.pendingBlockedRecoveryText)

        coord.recordManualInsertionUndo(recovered, documentIdentifier: docB)
        let undo = coord.consumeVerifiedUndo(
            documentContextBeforeInput: "前缀切框保留文本",
            selectedText: nil,
            currentDocumentIdentifier: docB
        )
        XCTAssertEqual(undo, .deleteText(expectedSuffix: "切框保留文本"))
    }

    @MainActor
    func testHostWillResignActiveSavesAudibleRecordingToFailedVault() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        let socket = MockRealtimeSession()
        let coord = fixture.makeCoordinator { _, _, _ in socket }
        _ = coord.markCaptureReady()

        try coord.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coord.noteCaptureStarted()
        coord.appendCapturedAudio(audiblePCMData(sampleCount: 16_000), rms: 0.15)

        XCTAssertTrue(coord.handleHostWillResignActive(isCapturing: true))
        XCTAssertEqual(coord.phase, .idle)
        XCTAssertNotNil(fixture.vault.peekValidMeta())
    }
}


final class Voket132EditingReviewTests: XCTestCase {
    @MainActor
    func testGeminiEditPreservesUntouchedName() async throws {
        try await withFixture(preset: .geminiLiveStream) { c, socket, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            // Gemini Live performs the requested date change and returns the finished text.
            socket.resultToReturn = LiveTranscribeResult(finalText: "李明周五来", usage: nil, postStopMs: 42)
            let result = try await submit(c, selection: "李明周三来")
            guard case .insertedText(let text, false, _, _) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(fixture.history.loadEntries().first?.rawTranscript, "李明周五来")
            XCTAssertEqual(text, "李明周五来")
        }
    }

    @MainActor
    func testDashScopeEditKeepsOriginalCommand() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { c, socket, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            socket.resultToReturn = LiveTranscribeResult(finalText: "把李明改成小王", usage: nil, postStopMs: 42)
            fixture.stub { request in
                let json = try JSONSerialization.jsonObject(with: request.readTestBody())
                let messages = try XCTUnwrap((json as? [String: Any])?["messages"] as? [[String: Any]])
                let message = try XCTUnwrap(messages.last { $0["role"] as? String == "user" })
                let content = try XCTUnwrap(message["content"] as? String)
                let command = content.components(separatedBy: "<transcript>\n").last?
                    .components(separatedBy: "\n</transcript>").first
                XCTAssertEqual(command, "把李明改成小王")
                return try request.mockSuccess(Data(#"{"choices":[{"message":{"content":"小王周三来"}}]}"#.utf8))
            }
            let result = try await submit(c, selection: "李明周三来")
            guard case .insertedText("小王周三来", false, _, _) = result else { return XCTFail("\(result)") }
        }
    }

    @MainActor
    func testNormalDictationStillUsesAlias() async throws {
        try await withFixture(preset: .geminiLiveStream) { c, socket, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            socket.resultToReturn = LiveTranscribeResult(finalText: "李明周五来", usage: nil, postStopMs: 42)
            let result = try await submit(c)
            guard case .insertedText(let text, false, _, _) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(text, "黎明周五来")
        }
    }

    @MainActor
    func testUnifiedDictationTextRulesAndHoldUndoOrHTTPEditSkipAliasReplacement() async throws {
        let mappings = [VocabularyMapping(wrong: "李明", right: "黎明")]
        let snippets = [VoiceSnippet(trigger: "我的邮箱", content: "me@example.com")]

        // 1. Direct pure-function matrix on DictationTextRules.decide
        XCTAssertEqual(
            DictationTextRules.decide(transcript: "", intent: .dictate, snippets: snippets, aliasMappings: mappings),
            .empty
        )
        XCTAssertEqual(
            DictationTextRules.decide(transcript: "我的邮箱。", intent: .dictate, snippets: snippets, aliasMappings: mappings),
            .expandSnippet(snippets[0])
        )
        XCTAssertEqual(
            DictationTextRules.decide(transcript: "李明周五来", intent: .dictate, snippets: snippets, aliasMappings: mappings),
            .dictate(rawText: "李明周五来", aliasReplacedText: "黎明周五来")
        )
        XCTAssertEqual(
            DictationTextRules.decide(
                transcript: "把李明改成小王",
                intent: .editSelection("李明周三来"),
                snippets: snippets,
                aliasMappings: mappings
            ),
            .edit(text: "把李明改成小王", source: "李明周三来")
        )
        XCTAssertEqual(
            DictationTextRules.decide(
                transcript: "我的邮箱",
                intent: .reviseLast(source: "李明周三来", suffix: "李明周三来"),
                snippets: snippets,
                aliasMappings: mappings
            ),
            .edit(text: "我的邮箱", source: "李明周三来")
        )

        // 2. Hold-Undo trailing revision (reviseLast) over DashScope Live preserves raw command with alias rule configured
        try await withFixture(preset: .dashscopeLiveStream) { c, socket, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            socket.resultToReturn = LiveTranscribeResult(finalText: "把李明改成小王", usage: nil, postStopMs: 25)
            fixture.stub { request in
                let json = try JSONSerialization.jsonObject(with: request.readTestBody())
                let messages = try XCTUnwrap((json as? [String: Any])?["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.last { $0["role"] as? String == "user" }?["content"] as? String)
                XCTAssertTrue(content.contains("把李明改成小王"), "Trailing revision command must not be alias-replaced: \(content)")
                return try request.mockSuccess(Data(#"{"choices":[{"message":{"content":"小王周三来"}}]}"#.utf8))
            }
            var effect: CoordinatorCompletionEffect?
            c.onCompletion = { effect = $0 }
            try c.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0, trailingReplaceTarget: "李明周三来")
            c.noteCaptureStarted()
            c.appendCapturedAudio(audiblePCMData(), rms: 0.15)
            c.noteStopInitiated()
            c.handleCaptureEnded(.stoppedByUser)
            await c.processingTask?.value
            guard case .replaceTrailingText("李明周三来", "小王周三来", _, _) = effect else {
                return XCTFail("Expected .replaceTrailingText, got \(String(describing: effect))")
            }
        }

        // 3. HTTP Two-Stage selection edit keeps raw command; HTTP Gemini Direct selection edit preserves untouched name
        try await withFixture(preset: .openAI) { c, _, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            fixture.stub { request in
                let path = request.url?.path ?? ""
                if request.httpMethod == "HEAD" {
                    return try request.mockSuccess(Data())
                }
                if path.hasSuffix("/audio/transcriptions") {
                    return try request.mockSuccess(Data(#"{"text":"把李明改成小王"}"#.utf8))
                }
                let json = try JSONSerialization.jsonObject(with: request.readTestBody())
                let messages = try XCTUnwrap((json as? [String: Any])?["messages"] as? [[String: Any]])
                let content = try XCTUnwrap(messages.last { $0["role"] as? String == "user" }?["content"] as? String)
                let command = content.components(separatedBy: "<transcript>\n").last?
                    .components(separatedBy: "\n</transcript>").first
                XCTAssertEqual(command, "把李明改成小王")
                return try request.mockSuccess(Data(#"{"choices":[{"message":{"content":"小王周三来"}}]}"#.utf8))
            }
            let effect = try await submit(c, selection: "李明周三来")
            guard case .insertedText("小王周三来", false, _, _) = effect else {
                return XCTFail("Expected HTTP edit result, got \(effect)")
            }
        }

        try await withFixture(preset: .geminiDirect) { c, _, fixture in
            var settings = c.activeSettings
            settings.customVocabularyText = "李明 -> 黎明"
            try fixture.configure(settings)
            let directEditReply = #"{"outputs":[{"type":"text","text":"李明周五来"}]}"#
            fixture.respond(asr: directEditReply, cleanup: directEditReply)
            let effect = try await submit(c, selection: "李明周三来")
            guard case .insertedText("李明周五来", false, _, _) = effect else {
                return XCTFail("HTTP Gemini Direct edit must preserve untouched name, got \(effect)")
            }
        }
    }
}
