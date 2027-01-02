import Foundation
import XCTest

final class DictationLifecycleTests: XCTestCase {
    @MainActor
    func testCancelledFinalizationCannotFinishTheNextRecording() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.geminiLiveStream)
        settings.asrBaseURL = "https://a.invalid/v1"
        try fixture.configure(settings)

        let first = GeminiLiveTranscribeSession()
        first.handleIncomingData(Data(#"{"setupComplete":{}}"#.utf8))
        let second = MockRealtimeSession()
        second.resultToReturn = LiveTranscribeResult(finalText: "第二次录音", usage: nil, postStopMs: 3)
        var sessions: [any RealtimeTranscribeSessionProtocol] = [first, second]
        let coordinator = fixture.makeCoordinator { _, _, _ in
            try XCTUnwrap(sessions.isEmpty ? nil : sessions.removeFirst())
        }
        _ = coordinator.markCaptureReady()
        var effects: [CoordinatorCompletionEffect] = []
        coordinator.onCompletion = { effects.append($0) }

        let suffix = "Hello "
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0, trailingReplaceTarget: suffix)
        coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.1)
        coordinator.handleCaptureEnded(.stoppedByUser)
        let oldTask = try XCTUnwrap(coordinator.processingTask)
        // Wait for the actual parser to enter its finalization wait, without opening a socket.
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while first.isUsableForPrewarm && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(first.isUsableForPrewarm)
        coordinator.cancelInFlightProcessing()
        let saved = try XCTUnwrap(fixture.vault.peekValidMeta())
        XCTAssertEqual(saved.expectedTrailingTarget, suffix)
        XCTAssertEqual(saved.isTrailingRevision, true)

        // No suspension between cancel and start. The old task will finish later.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.1)
        await oldTask.value
        XCTAssertEqual(coordinator.phase, .recording)
        XCTAssertEqual(effects.count, 1)
        coordinator.handleCaptureEnded(.stoppedByUser)
        await coordinator.processingTask?.value
        XCTAssertEqual(effects.count, 2)
        guard case .insertedText("第二次录音", false, _, _) = effects.last else {
            return XCTFail("Missing second recording: \(effects)")
        }
        XCTAssertNil(fixture.vault.peekValidMeta())
        XCTAssertEqual(fixture.history.loadEntries().count, 1)
    }

    @MainActor
    func testUploadFallbackFinishesInTheOriginalTask() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, fixture in
            socket.errorToThrow = URLError(.timedOut)
            let received = #"{"output":{"choices":[{"message":{"content":[{"text":"补发结果"}]}}]}}"#
            fixture.respond(asr: received, cleanup: received)
            var effects: [CoordinatorCompletionEffect] = []
            coordinator.onCompletion = { effects.append($0) }
            try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
            coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.1)
            coordinator.handleCaptureEnded(.stoppedByUser)
            let task = try XCTUnwrap(coordinator.processingTask)
            await task.value
            XCTAssertFalse(task.isCancelled)
            XCTAssertEqual(coordinator.phase, .idle)
            XCTAssertNil(coordinator.processingTask)
            XCTAssertNil(coordinator.activeDictationToken)
            XCTAssertEqual(fixture.history.loadEntries().count, 1)
            XCTAssertEqual(effects.count, 1)
            guard case .insertedText("补发结果", false, _, _) = effects.first else {
                return XCTFail("Expected one insertion: \(effects)")
            }
        }
    }

    @MainActor
    func testFailedLiveEditRetainsSourceAndRecordsOneFailedAttempt() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, fixture in
            socket.resultToReturn = LiveTranscribeResult(finalText: "改到明天", usage: nil, postStopMs: 22)
            fixture.stub { request in
                if request.httpMethod == "POST" {
                    XCTAssertTrue(request.url?.path.hasSuffix("/chat/completions") == true,
                                  "A failed edit must not retranscribe the audio")
                }
                throw URLError(.notConnectedToInternet)
            }
            let effect = try await submit(coordinator, selection: "今天开会")
            guard case .statusNotice(_, true, _) = effect else { return XCTFail("\(effect)") }
            XCTAssertEqual(fixture.vault.peekValidMeta()?.selectedTextForEdit, "今天开会")
            let entries = fixture.history.loadEntries()
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.rawTranscript, "改到明天")
            XCTAssertNotNil(entries.first?.errorMessage)
            XCTAssertNil(coordinator.lastUndoAction)
        }
    }

    @MainActor
    func testSequentialDiscardCancelAndThirdRecordingRemainIsolated() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        let session1 = MockRealtimeSession()
        session1.resultToReturn = LiveTranscribeResult(finalText: "第一段已丢弃", usage: nil, postStopMs: 5)
        let session2 = GeminiLiveTranscribeSession()
        session2.handleIncomingData(Data(#"{"setupComplete":{}}"#.utf8))
        let session3 = MockRealtimeSession()
        session3.resultToReturn = LiveTranscribeResult(finalText: "第三段最终上屏", usage: nil, postStopMs: 8)

        var sessions: [any RealtimeTranscribeSessionProtocol] = [session1, session2, session3]
        let coordinator = fixture.makeCoordinator { _, _, _ in
            try XCTUnwrap(sessions.isEmpty ? nil : sessions.removeFirst())
        }
        _ = coordinator.markCaptureReady()
        var effects: [CoordinatorCompletionEffect] = []
        coordinator.onCompletion = { effects.append($0) }

        // 1. Start and discard during recording -> cancelledToIdle, zero vault/history pollution.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.15)
        coordinator.discardRecording()
        coordinator.handleCaptureEnded(.stoppedByUser)
        XCTAssertEqual(effects.last, .cancelledToIdle)
        XCTAssertNil(fixture.vault.peekValidMeta())
        XCTAssertTrue(fixture.history.loadEntries().isEmpty)

        // 2. Start, stop into processing, then cancel in-flight -> saves to vault without inserting.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.15)
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)
        let cancelledTask = try XCTUnwrap(coordinator.processingTask)
        coordinator.cancelInFlightProcessing()
        XCTAssertNotNil(fixture.vault.peekValidMeta())

        // 3. Immediately start third recording -> finishes cleanly, clears vault, writes once.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCMData(), rms: 0.15)
        await cancelledTask.value
        coordinator.noteStopInitiated()
        coordinator.handleCaptureEnded(.stoppedByUser)
        await coordinator.processingTask?.value

        guard case .insertedText("第三段最终上屏", false, _, _) = effects.last else {
            return XCTFail("Expected clean third insertion, got \(effects)")
        }
        XCTAssertNil(fixture.vault.peekValidMeta())
        XCTAssertEqual(fixture.history.loadEntries().map(\.finalText), ["第三段最终上屏"])
    }

    @MainActor
    func testHostResignSavesAudibleRecordingForRetryAndSkipsTooShortAudio() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        let coordinator = fixture.makeCoordinator { _, _, _ in MockRealtimeSession() }
        _ = coordinator.markCaptureReady()
        var effects: [CoordinatorCompletionEffect] = []
        coordinator.onCompletion = { effects.append($0) }

        // 1. Sub-0.45s clip on lock/background must NOT pollute failedVault.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCMData(sampleCount: 3_200), rms: 0.15) // 0.2s
        XCTAssertFalse(coordinator.handleHostWillResignActive(isCapturing: true))
        XCTAssertNil(fixture.vault.peekValidMeta())
        XCTAssertEqual(coordinator.phase, .idle)

        // 2. Audible 1.0s clip on lock/background persists to vault and recovers via retry.
        try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
        coordinator.noteCaptureStarted()
        coordinator.appendCapturedAudio(audiblePCMData(sampleCount: 16_000), rms: 0.15) // 1.0s
        XCTAssertTrue(coordinator.handleHostWillResignActive(isCapturing: true))
        XCTAssertNotNil(fixture.vault.peekValidMeta())

        let recoveryBody = #"{"output":{"choices":[{"message":{"content":[{"text":"锁屏后成功补发"}]}}]}}"#
        fixture.respond(asr: recoveryBody, cleanup: recoveryBody)
        XCTAssertTrue(coordinator.retrySavedRecording(fallbackSelectedText: nil, targetKeyboardTypeRawValue: 0))
        await coordinator.processingTask?.value

        guard case .insertedText("锁屏后成功补发", false, _, _) = effects.last else {
            return XCTFail("Expected lock-screen retry insertion, got \(effects)")
        }
        XCTAssertNil(fixture.vault.peekValidMeta())
    }

    @MainActor
    func testContinuousMultiTurnDictationReleasesResourcesAndBoundsFootprint() async throws {
        let fixture = try DictationFixture()
        defer { fixture.cleanUp() }
        var settings = VoketSettings.defaultSettings()
        settings.applyPreset(.dashscopeLiveStream)
        try fixture.configure(settings)

        var turnIndex = 0
        let coordinator = fixture.makeCoordinator { _, _, _ in
            turnIndex += 1
            let mock = MockRealtimeSession()
            mock.resultToReturn = LiveTranscribeResult(finalText: "连续听写第\(turnIndex)轮", usage: nil, postStopMs: 6)
            return mock
        }
        _ = coordinator.markCaptureReady()
        var inserted: [String] = []
        coordinator.onCompletion = { effect in
            if case .insertedText(let text, false, _, _) = effect {
                inserted.append(text)
            }
        }

        // 2 seconds of 16 kHz PCM split into 1,024-byte AudioWorklet packets per turn across 12 consecutive turns.
        let fullTurnPCM = audiblePCMData(sampleCount: 32_000)
        let baselineMB = ProcessMemorySampler.currentPhysicalFootprintMB()

        for _ in 1...12 {
            try coordinator.prepareToStartRecording(selectedText: nil, targetKeyboardTypeRawValue: 0)
            coordinator.noteCaptureStarted()
            var offset = 0
            while offset < fullTurnPCM.count {
                let end = min(fullTurnPCM.count, offset + 1_024)
                coordinator.appendCapturedAudio(fullTurnPCM[offset..<end], rms: 0.14)
                offset = end
            }
            coordinator.noteStopInitiated()
            coordinator.handleCaptureEnded(.stoppedByUser)
            await coordinator.processingTask?.value
            XCTAssertEqual(coordinator.phase, .idle)
            XCTAssertNil(coordinator.processingTask)
            XCTAssertNil(coordinator.activeDictationToken)
        }

        XCTAssertEqual(inserted.count, 12)
        XCTAssertEqual(inserted.first, "连续听写第1轮")
        XCTAssertEqual(inserted.last, "连续听写第12轮")
        XCTAssertEqual(fixture.history.loadEntries().count, 12)
        XCTAssertNil(fixture.vault.peekValidMeta())

        if let before = baselineMB, let after = ProcessMemorySampler.currentPhysicalFootprintMB() {
            XCTAssertLessThan(after - before, 25.0, "Continuous dictation footprint grew unexpectedly: \(before) -> \(after) MB")
        }
    }
}
