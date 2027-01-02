import Foundation
import os
import XCTest

final class DictationRetryTests: XCTestCase {
    @MainActor
    func testInvalidatedRecordingCannotAutoSendAfterFallback() async throws {
        try await withFixture(preset: .dashscopeLiveStream) { coordinator, socket, fixture in
            socket.errorToThrow = URLError(.timedOut)
            let fallback = #"{"output":{"choices":[{"message":{"content":[{"text":"来自旧输入框"}]}}]}}"#
            fixture.respond(asr: fallback, cleanup: fallback)
            let effect = try await submit(coordinator, send: true, disappearBeforeResult: true)
            guard case .blockedByTargetSwitch = effect else { return XCTFail("Old recording produced \(effect)") }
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

    @MainActor
    func testRetryKeepsExactTrailingEditTarget() async throws {
        try await withFixture(preset: .geminiLiveStream) { coordinator, _, fixture in
            let suffix = "Hello "
            coordinator.textContextProvider = { (suffix, 0) }
            var effect: CoordinatorCompletionEffect?
            coordinator.onCompletion = { effect = $0 }
            _ = try XCTUnwrap(coordinator.failedVault.save(
                pcmData: Data(repeating: 10, count: 32_000), selectedTextForEdit: suffix, errorSummary: "offline"
            ))
            let result = #"{"outputs":[{"type":"text","text":"你好"}]}"#
            fixture.respond(asr: result, cleanup: result)
            XCTAssertTrue(coordinator.retrySavedRecording(fallbackSelectedText: nil, targetKeyboardTypeRawValue: 0))
            await coordinator.processingTask?.value
            let value = try XCTUnwrap(effect)
            guard case .replaceTrailingText(suffix, _, _, _) = value else { return XCTFail("Retry produced \(value)") }
        }
    }

    @MainActor
    func testV122PlainRetryDoesNotRepurposeNewSelection() async throws {
        try await withFixture(preset: .openAI) { c, _, fixture in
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
            fixture.stub { request in
                let url = try XCTUnwrap(request.url)
                if url.path.hasSuffix("/chat/completions") {
                    let bytes = try request.readTestBody()
                    XCTAssertFalse(bytes.isEmpty, "Could not inspect mock POST")
                    let found = String(decoding: bytes, as: UTF8.self).contains(unrelated)
                    forwarded.withLock { $0 = $0 || found }
                }
                let body = url.path.hasSuffix("/audio/transcriptions")
                    ? #"{"text":"明天开会"}"# : #"{"choices":[{"message":{"content":"改写完成"}}]}"#
                return try request.mockSuccess(Data(body.utf8))
            }
            var effect: CoordinatorCompletionEffect?
            c.onCompletion = { effect = $0 }
            _ = c.retrySavedRecording(fallbackSelectedText: unrelated, targetKeyboardTypeRawValue: 0)
            await c.processingTask?.value
            XCTAssertFalse(forwarded.withLock { $0 }, "Unrelated text in a new editing request. Effect: \(String(describing: effect))")
        }
    }
}
