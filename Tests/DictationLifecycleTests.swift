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
}
