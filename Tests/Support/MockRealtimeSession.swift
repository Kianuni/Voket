import Foundation
import os

final class MockRealtimeSession: RealtimeTranscribeSessionProtocol, Sendable {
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

final class ThreadSafeTranscriptRecorder: Sendable {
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
