import Foundation
import XCTest

final class DictationCoordinatorTests: XCTestCase {
    @MainActor
    func testKeyboardDictationCoordinatorEndToEndPrewarmFallbackGuardAndRetry() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        var createdMockSessions: [MockRealtimeSession] = []
        let coordinator = fixture.makeCoordinator { _, _, _ in
            let mock = MockRealtimeSession()
            createdMockSessions.append(mock)
            return mock
        }

        let allowWindow = true
        var isSecureField = false
        let currentKeyboardType = 0
        coordinator.insertionContextProvider = {
            (hasWindow: allowWindow, isSecureTextEntry: isSecureField, currentKeyboardTypeRawValue: currentKeyboardType)
        }

        let completion = CompletionRecorder(coordinator)
        let audiblePCM = audiblePCMData(sampleCount: 16_000, amplitude: 2800)

        XCTAssertFalse(coordinator.markCaptureReady())
        XCTAssertEqual(coordinator.phase, .idle)

        // 1. Prewarm standby socket -> reuse on DashScope Speak-to-Edit + record segmented telemetry
        fixture.stub { request in
            let data = Data(#"{"choices":[{"message":{"content":"后天下午三点"}}],"usage":{"prompt_tokens":110,"completion_tokens":6,"total_tokens":116}}"#.utf8)
            return try request.mockSuccess(data)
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

        let effect1 = try await completion.next()
        if case .insertedText(let text, let autoSubmit, _, _) = effect1 {
            XCTAssertEqual(text, "后天下午三点")
            XCTAssertFalse(autoSubmit)
        } else {
            XCTFail("Expected .insertedText, got \(effect1)")
        }
        XCTAssertEqual(coordinator.lastUndoAction, .deleteInserted(count: 6))

        let savedEntries1 = fixture.history.loadEntries()
        XCTAssertEqual(savedEntries1.count, 1)
        XCTAssertEqual(savedEntries1.first?.finalText, "后天下午三点")
        XCTAssertNotNil(savedEntries1.first?.micStartupMs)
        XCTAssertNotNil(savedEntries1.first?.firstPartialMs)
        XCTAssertNotNil(savedEntries1.first?.postStopMs)
        XCTAssertNotNil(savedEntries1.first?.residentMemoryMB)

        // 2. Anti-misinsertion guard blocks insertion when host field becomes a password box mid-flight
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        let session2 = try XCTUnwrap(createdMockSessions.last)
        session2.resultToReturn = LiveTranscribeResult(finalText: "敏感文本不该进密码框", usage: nil, postStopMs: 40)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.10)
        isSecureField = true
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let effect2 = try await completion.next()
        XCTAssertEqual(effect2, .blockedByTargetSwitch(showNoticeIfVisible: true))
        isSecureField = false

        // 3. Live WebSocket transport failure -> offline HTTP failure stashes into FailedDictationVault -> 1-tap retry succeeds
        fixture.stub { _ in
            throw URLError(.notConnectedToInternet)
        }
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        let failingSocket = try XCTUnwrap(createdMockSessions.last)
        failingSocket.errorToThrow = CloudDictationError.networkFailure("socket reset")
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.15)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let effect3 = try await completion.next()
        if case .statusNotice(let msg, let isErr, _) = effect3 {
            XCTAssertTrue(isErr)
            let expectedDetail = String(
                CloudDictationError.networkFailure(VoketL10n.tr("error.offline")).localizedDescription.prefix(24)
            )
            XCTAssertEqual(msg, VoketL10n.tr("coordinator.status.failed_saved_with_detail", 1, expectedDetail))
        } else {
            XCTFail("Expected stashed retry notice, got \(effect3)")
        }
        XCTAssertNotNil(fixture.vault.peekValidMeta())

        // Network recovers -> 1-tap retry delivers saved audio and clears vault
        fixture.stub { request in
            let data = Data(#"{"output":{"choices":[{"message":{"content":[{"text":"断网恢复后成功上屏。"}]}}]}}"#.utf8)
            return try request.mockSuccess(data)
        }
        XCTAssertTrue(coordinator.retrySavedRecording(fallbackSelectedText: nil, targetKeyboardTypeRawValue: 0))
        let effect4 = try await completion.next()
        if case .insertedText(let text, let autoSubmit, _, _) = effect4 {
            XCTAssertEqual(text, "断网恢复后成功上屏。")
            XCTAssertFalse(autoSubmit)
        } else {
            XCTFail("Expected retry .insertedText, got \(effect4)")
        }
        XCTAssertNil(fixture.vault.peekValidMeta())
    }

    @MainActor
    func testCoordinatorHoldUndoLastUtteranceRevisionAndAutoSend() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        var mockSessions: [MockRealtimeSession] = []
        let coordinator = fixture.makeCoordinator { _, _, _ in
            let mock = MockRealtimeSession()
            mockSessions.append(mock)
            return mock
        }

        var mockContextBefore = "Hi "
        var mockReturnKeyType = 0
        var mockKeyboardType = 0
        coordinator.insertionContextProvider = {
            (hasWindow: true, isSecureTextEntry: false, currentKeyboardTypeRawValue: mockKeyboardType)
        }
        coordinator.textContextProvider = {
            (documentContextBeforeInput: mockContextBefore, returnKeyTypeRawValue: mockReturnKeyType)
        }

        let completion = CompletionRecorder(coordinator)
        let audiblePCM = audiblePCMData(sampleCount: 16_000)

        _ = coordinator.markCaptureReady()

        // Step 1: Normal live dictation inserts utterance and stores `lastInsertedUtterance`
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        mockSessions.last?.resultToReturn = LiveTranscribeResult(finalText: "明天下午两点见。", usage: nil, postStopMs: 70)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let e1 = try await completion.next()
        guard case .insertedText(let inserted1, let autoSubmit1, let status1, _) = e1 else {
            return XCTFail("Expected .insertedText, got \(e1)")
        }
        XCTAssertEqual(inserted1, "明天下午两点见。")
        XCTAssertFalse(autoSubmit1)
        // First completion shows progressive Hold-Undo onboarding hint (max 2 times)
        let expectedHintSuffix = VoketL10n.tr("keyboard.complete.hold_undo_hint", "")
        XCTAssertTrue(status1.hasSuffix(expectedHintSuffix))
        XCTAssertTrue(fixture.store.consumeHoldUndoHintIfEligible())
        XCTAssertFalse(fixture.store.consumeHoldUndoHintIfEligible())
        mockContextBefore += inserted1

        // Step 2: Hold-Undo voice revision replaces trailing utterance cleanly without any text selection
        let target = try XCTUnwrap(
            coordinator.resolvableLastUtteranceForRevision(documentContextBeforeInput: mockContextBefore, hasSelection: false)
        )
        XCTAssertEqual(target, "明天下午两点见。")

        fixture.stub { request in
            let data = Data(#"{"choices":[{"message":{"content":"See you tomorrow at 2 PM."}}],"usage":{"prompt_tokens":95,"completion_tokens":8,"total_tokens":103}}"#.utf8)
            return try request.mockSuccess(data)
        }
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0, trailingReplaceTarget: target)
        mockSessions.last?.resultToReturn = LiveTranscribeResult(finalText: "翻成英文", usage: nil, postStopMs: 65)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCM, rms: 0.12)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)

        let e2 = try await completion.next()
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

        let e3 = try await completion.next()
        guard case .insertedText(let searchQuery, let autoSubmit3, _, _) = e3 else {
            return XCTFail("Expected search .insertedText, got \(e3)")
        }
        XCTAssertEqual(searchQuery, "明天北京天气")
        XCTAssertTrue(autoSubmit3)
        XCTAssertNil(coordinator.lastInsertedUtterance)
        XCTAssertNil(coordinator.lastUndoAction)
    }

    @MainActor
    func testCoordinatorAndStreamingSessionsDeallocateWithoutRetainCycles() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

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

            let coord = fixture.makeCoordinator { _, _, _ in MockRealtimeSession() }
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
}
