import Foundation
import os

// MARK: - Alibaba DashScope Streaming WebSocket (`qwen-audio-4-asr-streaming` Duplex Binary + `qwen3-asr-flash-realtime`)

public final class DashScopeLiveTranscribeSession: RealtimeTranscribeSessionProtocol, Sendable {
    public enum WireProtocol: Equatable, Sendable {
        /// `/api-ws/v1/inference` duplex binary PCM + instant weighted `vocabulary` (`qwen-audio-4-asr-streaming`).
        case inferenceDuplex
        /// `/api-ws/v1/realtime` server-VAD Base64 JSON (`qwen3-asr-flash-realtime`).
        case realtimeEvents
    }

    private enum OutboundFrame: Sendable {
        case text(String)
        case binary(Data)
    }

    private struct State: Sendable {
        var webSocketTask: URLSessionWebSocketTask?
        var receiveTask: Task<Void, Never>?

        var wireProtocol: WireProtocol = .inferenceDuplex
        var taskID: String = ""
        var isSessionReady = false
        var isClosed = false
        var isFinishing = false
        var didReceiveServerFinish = false

        var pcmStaging = Data()
        var pendingFrames: [OutboundFrame] = []

        var indexedSentences: [Int: String] = [:]
        var committedSentenceIDs = Set<Int>()
        var completedSegments: [String] = []
        var activeLiveSegment = ""
        var fatalError: Error?

        var setupContinuation: CheckedContinuation<Void, Error>?
        var finishContinuation: CheckedContinuation<Void, Error>?

        var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)?
        var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)?
        var onError: (@Sendable (Error) -> Void)?

        mutating func flushActivePartial() {
            let trimmed = activeLiveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                completedSegments.append(trimmed)
            }
            activeLiveSegment = ""
        }

        func previewSegments() -> LivePreviewSegments {
            var stableParts: [String] = []
            var tentativeParts: [String] = []
            for id in indexedSentences.keys.sorted() {
                guard let text = indexedSentences[id] else { continue }
                if committedSentenceIDs.contains(id) {
                    stableParts.append(text)
                } else {
                    tentativeParts.append(text)
                }
            }
            stableParts.append(contentsOf: completedSegments)
            let live = activeLiveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty {
                tentativeParts.append(live)
            }
            let stableStr = DashScopeLiveTranscribeSession.joinSegments(stableParts)
            let tentativeStr = DashScopeLiveTranscribeSession.joinSegments(tentativeParts)
            return LivePreviewSegments.split(stable: stableStr, tentative: tentativeStr)
        }

        func combinedTranscript() -> String {
            var ordered: [String] = indexedSentences.keys.sorted().compactMap { indexedSentences[$0] }
            ordered.append(contentsOf: completedSegments)
            let base = DashScopeLiveTranscribeSession.joinSegments(ordered)
            let live = activeLiveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if live.isEmpty { return base }
            if live.hasPrefix(base) { return live }
            return DashScopeLiveTranscribeSession.joinSegments([base, live])
        }
    }

    public let createdAt = ContinuousClock.now

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let session: URLSession
    private let chunkTargetBytes = 3_200 // 100 ms @ 16 kHz Int16 mono
    /// 150 ms trailing silence (4,800 bytes, <0.3 ms wire send) so DashScope VAD commits fast trailing light syllables cleanly even with 0 ms post-roll.
    private static let tailSilenceBytes = 4_800
    /// Concise single-sentence polishing guardrail for `qwen-audio-4-asr-streaming` `smooth_prompt` (used only when SMART disfluency removal is enabled).
    static let defaultSmoothPrompt = "去除口癖和无意义重复，合并中途改口，保留原意、否定词、时间、数字和英文专名。"

    public var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)? {
        get { state.withLock { $0.onDisplayTextChanged } }
        set { state.withLock { $0.onDisplayTextChanged = newValue } }
    }

    public var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)? {
        get { state.withLock { $0.onPreviewSegmentsChanged } }
        set { state.withLock { $0.onPreviewSegmentsChanged = newValue } }
    }

    public var onError: (@Sendable (Error) -> Void)? {
        get { state.withLock { $0.onError } }
        set { state.withLock { $0.onError = newValue } }
    }

    public var isUsableForPrewarm: Bool {
        state.withLock { !$0.isClosed && !$0.isFinishing && $0.fatalError == nil }
    }

    internal var currentTranscriptForTesting: String {
        state.withLock { $0.combinedTranscript() }
    }

    public init(session: URLSession = VoketURLSessionFactory.sharedEphemeral) {
        self.session = session
    }

    public static func selectWireProtocol(model: String, baseURL: String) -> WireProtocol {
        let lowerURL = baseURL.lowercased()
        let lowerModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerURL.contains("/api-ws/v1/inference") {
            return .inferenceDuplex
        }
        if lowerURL.contains("/api-ws/v1/realtime") || lowerModel.contains("realtime") {
            return .realtimeEvents
        }
        return .inferenceDuplex
    }

    public func start(
        baseURL: String,
        model: String,
        apiKey: String,
        smartMode: Bool = true,
        vocabulary: [String],
        languageHint: String
    ) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw CloudDictationError.missingAPIKey(CloudProviderKind.dashscope.displayName)
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? ProviderCatalog.dashScopeLiveModel : trimmedModel
        let proto = Self.selectWireProtocol(model: resolvedModel, baseURL: baseURL)
        let generatedTaskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let wsURL = try Self.webSocketURL(baseURL: baseURL, model: resolvedModel, wireProtocol: proto)

        let handshakeJSON: String
        switch proto {
        case .inferenceDuplex:
            handshakeJSON = try Self.makeInferenceRunTaskPayload(
                model: resolvedModel,
                taskID: generatedTaskID,
                vocabulary: vocabulary,
                disfluencyRemoval: smartMode,
                languageHint: languageHint
            )
        case .realtimeEvents:
            handshakeJSON = try Self.makeSessionUpdatePayload(
                vocabulary: vocabulary,
                languageHint: languageHint
            )
        }

        var request = URLRequest(url: wsURL)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        state.withLock { s in
            s.webSocketTask = task
            s.wireProtocol = proto
            s.taskID = generatedTaskID
            s.isSessionReady = false
            s.isClosed = false
            s.isFinishing = false
            s.didReceiveServerFinish = false
            s.pcmStaging.removeAll(keepingCapacity: true)
            s.pendingFrames.removeAll(keepingCapacity: true)
            s.indexedSentences.removeAll()
            s.committedSentenceIDs.removeAll()
            s.completedSegments.removeAll()
            s.activeLiveSegment = ""
            s.fatalError = nil
        }

        task.resume()
        sendFrame(.text(handshakeJSON), on: task)

        let rTask = Task<Void, Never> { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
        state.withLock { $0.receiveTask = rTask }
    }

    public func appendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        let (frames, proto): ([Data], WireProtocol) = state.withLock { s in
            guard !s.isClosed, !s.isFinishing else { return ([], s.wireProtocol) }
            s.didReceiveServerFinish = false
            s.pcmStaging.append(data)
            var out: [Data] = []
            while s.pcmStaging.count >= chunkTargetBytes {
                out.append(Data(s.pcmStaging.prefix(chunkTargetBytes)))
                s.pcmStaging.removeFirst(chunkTargetBytes)
            }
            return (out, s.wireProtocol)
        }
        for frame in frames {
            enqueueAudioChunk(frame, wireProtocol: proto)
        }
    }

    public func finishAudioAndAwaitFinal(timeoutSeconds: Double = 3.2) async throws -> LiveTranscribeResult {
        let stopStart = ContinuousClock.now
        let (trailing, alreadyFailed, proto, activeTaskID): (Data, Error?, WireProtocol, String) = state.withLock { s in
            s.isFinishing = true
            let rem = s.pcmStaging
            s.pcmStaging.removeAll(keepingCapacity: false)
            return (rem, s.fatalError, s.wireProtocol, s.taskID)
        }

        if let alreadyFailed {
            close()
            throw alreadyFailed
        }

        if !trailing.isEmpty {
            enqueueAudioChunk(trailing, wireProtocol: proto)
        }
        // Append 150 ms of trailing silence before finish-task / session.finish so server VAD flushes the final syllable promptly
        let tailSilence = Data(count: Self.tailSilenceBytes)
        for offset in stride(from: 0, to: tailSilence.count, by: chunkTargetBytes) {
            let end = min(offset + chunkTargetBytes, tailSilence.count)
            enqueueAudioChunk(tailSilence.subdata(in: offset..<end), wireProtocol: proto)
        }

        switch proto {
        case .inferenceDuplex:
            enqueueOrSendFrame(.text(Self.makeInferenceFinishTaskPayload(taskID: activeTaskID)))
        case .realtimeEvents:
            enqueueOrSendFrame(.text(Self.makeSessionFinishPayload()))
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            self?.resolveFinish(with: CloudDictationError.networkFailure(VoketL10n.tr("error.timeout")))
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: (Bool, Error?) = state.withLock { s in
                    if s.isClosed {
                        return (true, s.fatalError ?? CancellationError())
                    }
                    if s.didReceiveServerFinish {
                        return (true, nil)
                    }
                    s.finishContinuation = continuation
                    return (false, nil)
                }
                if immediate.0 {
                    if let err = immediate.1 {
                        continuation.resume(throwing: err)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            timeoutTask.cancel()
            close()
            throw error
        }

        timeoutTask.cancel()
        let (finalText, didFinish, fatalErr): (String, Bool, Error?) = state.withLock { s in
            if s.didReceiveServerFinish {
                s.flushActivePartial()
            }
            return (s.combinedTranscript(), s.didReceiveServerFinish, s.fatalError)
        }
        close()
        if let fatalErr {
            throw fatalErr
        }
        guard didFinish else {
            throw CloudDictationError.networkFailure(VoketL10n.tr("error.timeout"))
        }
        return LiveTranscribeResult(
            finalText: finalText.trimmingCharacters(in: .whitespacesAndNewlines),
            usage: nil,
            postStopMs: stopStart.elapsedMilliseconds
        )
    }

    public func cancel() {
        close()
    }

    public static func testHandshake(
        baseURL: String,
        model: String,
        apiKey: String,
        timeoutSeconds: Double = 10
    ) async throws -> String {
        let live = DashScopeLiveTranscribeSession()
        let effectiveModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ProviderCatalog.dashScopeLiveModel
            : model.trimmingCharacters(in: .whitespacesAndNewlines)
        try live.start(baseURL: baseURL, model: effectiveModel, apiKey: apiKey, vocabulary: [], languageHint: "")

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            live.resolveSetup(with: CloudDictationError.networkFailure(VoketL10n.tr("connectivity.dashscope_ws_timeout")))
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: (Bool, Error?) = live.state.withLock { s in
                    if s.isSessionReady {
                        return (true, nil)
                    } else if let err = s.fatalError {
                        return (true, err)
                    } else {
                        s.setupContinuation = continuation
                        return (false, nil)
                    }
                }
                if immediate.0 {
                    if let err = immediate.1 {
                        continuation.resume(throwing: err)
                    } else {
                        continuation.resume()
                    }
                }
            }
            timeoutTask.cancel()
            live.close()
            return VoketL10n.tr("connectivity.dashscope_ws_ok", effectiveModel)
        } catch {
            timeoutTask.cancel()
            live.close()
            throw error
        }
    }

    // MARK: - Internal Transport & Event Reduction

    /// Joins finalized/live transcript segments, inserting a single space across ASCII word boundaries while leaving CJK seamless.
    static func joinSegments(_ segments: [String]) -> String {
        var result = ""
        for raw in segments {
            let segment = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segment.isEmpty else { continue }
            if let last = result.last, let first = segment.first,
               last.isASCII, !last.isWhitespace,
               first.isASCII, (first.isLetter || first.isNumber) {
                result.append(" ")
            }
            result.append(segment)
        }
        return result
    }

    private func enqueueAudioChunk(_ pcm: Data, wireProtocol: WireProtocol) {
        switch wireProtocol {
        case .inferenceDuplex:
            enqueueOrSendFrame(.binary(pcm))
        case .realtimeEvents:
            enqueueOrSendFrame(.text(Self.makeAudioAppendPayload(pcmData: pcm)))
        }
    }

    private func enqueueOrSendFrame(_ frame: OutboundFrame) {
        let taskToSend: URLSessionWebSocketTask? = state.withLock { s in
            guard !s.isClosed else { return nil }
            if !s.isSessionReady {
                s.pendingFrames.append(frame)
                return nil
            }
            return s.webSocketTask
        }
        if let taskToSend {
            sendFrame(frame, on: taskToSend)
        }
    }

    private func flushPendingFrames() {
        let (task, items): (URLSessionWebSocketTask?, [OutboundFrame]) = state.withLock { s in
            guard !s.isClosed, s.isSessionReady else { return (nil, []) }
            let queued = s.pendingFrames
            s.pendingFrames.removeAll(keepingCapacity: false)
            return (s.webSocketTask, queued)
        }
        guard let task else { return }
        for item in items {
            sendFrame(item, on: task)
        }
    }

    private func sendFrame(_ frame: OutboundFrame, on task: URLSessionWebSocketTask) {
        let wsMessage: URLSessionWebSocketTask.Message
        switch frame {
        case .text(let text):
            wsMessage = .string(text)
        case .binary(let raw):
            wsMessage = .data(raw)
        }
        task.send(wsMessage) { [weak self] error in
            if let error {
                self?.handleTransportFailure(error)
            }
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                let data: Data
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: continue
                }
                handleIncomingData(data)
            } catch {
                let closed = state.withLock { $0.isClosed }
                if !closed {
                    handleTransportFailure(CloudDictationError.networkFailure(error.localizedDescription))
                }
                break
            }
        }
    }

    internal func handleIncomingData(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        // 1. DashScope Inference Duplex events (`header.event`: task-started / result-generated / task-finished / task-failed)
        if let header = json["header"] as? [String: Any],
           let event = header["event"] as? String {
            switch event {
            case "task-started":
                state.withLock { $0.isSessionReady = true }
                resolveSetup(with: nil)
                flushPendingFrames()

            case "result-generated":
                guard let payload = json["payload"] as? [String: Any],
                      let output = payload["output"] as? [String: Any],
                      let sentence = output["sentence"] as? [String: Any]
                else { return }
                if (sentence["heartbeat"] as? Bool) == true { return }
                let text = (sentence["text"] as? String) ?? ""
                let draft = ((sentence["stash"] as? [String: Any])?["text"] as? String) ?? ""
                let sentenceEnd = (sentence["sentence_end"] as? Bool) == true
                let sentenceID = sentence["sentence_id"] as? Int

                let (combined, segments, callback, segCallback): (
                    String?,
                    LivePreviewSegments?,
                    (@Sendable (String, Bool) -> Void)?,
                    (@Sendable (LivePreviewSegments) -> Void)?
                ) = state.withLock { s in
                    if let id = sentenceID, id > 0 {
                        if s.committedSentenceIDs.contains(id) && !sentenceEnd {
                            return (nil, nil, nil, nil)
                        }
                        let clean = (sentenceEnd ? text : (text + draft)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty && !sentenceEnd {
                            return (nil, nil, nil, nil)
                        }
                        if !clean.isEmpty {
                            s.indexedSentences[id] = clean
                        }
                        if sentenceEnd {
                            s.committedSentenceIDs.insert(id)
                            s.activeLiveSegment = draft
                        } else {
                            s.activeLiveSegment = ""
                        }
                        return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
                    }

                    if sentenceEnd {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            s.completedSegments.append(clean)
                        }
                        s.activeLiveSegment = draft
                    } else {
                        s.activeLiveSegment = text + draft
                    }
                    return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
                }
                if let combined {
                    callback?(combined, sentenceEnd)
                }
                if let segments {
                    segCallback?(segments)
                }

            case "task-finished":
                let (combined, segments, callback, segCallback): (
                    String,
                    LivePreviewSegments,
                    (@Sendable (String, Bool) -> Void)?,
                    (@Sendable (LivePreviewSegments) -> Void)?
                ) = state.withLock { s in
                    s.didReceiveServerFinish = true
                    s.flushActivePartial()
                    for id in s.indexedSentences.keys {
                        s.committedSentenceIDs.insert(id)
                    }
                    return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
                }
                callback?(combined, true)
                segCallback?(segments)
                resolveFinish(with: nil)

            case "task-failed":
                let code = (header["error_code"] as? String) ?? ""
                let msg = (header["error_message"] as? String) ?? VoketL10n.tr("error.dashscope_task_failed")
                let detail = code.isEmpty ? msg : "[\(code)] \(msg)"
                handleTransportFailure(CloudDictationError.httpError(statusCode: 400, message: detail))

            default:
                break
            }
            return
        }

        // 2. DashScope Realtime events (`type`: session.created / session.updated / ... / session.finished)
        guard let type = json["type"] as? String else { return }
        switch type {
        case "session.created", "session.updated":
            let becameReady: Bool = state.withLock { s in
                let first = !s.isSessionReady
                s.isSessionReady = true
                return first
            }
            if becameReady || type == "session.updated" {
                resolveSetup(with: nil)
                flushPendingFrames()
            }

        case "conversation.item.input_audio_transcription.text":
            let confirmed = (json["text"] as? String) ?? ""
            let stash = (json["stash"] as? String) ?? ""
            let (combined, segments, callback, segCallback): (
                String,
                LivePreviewSegments,
                (@Sendable (String, Bool) -> Void)?,
                (@Sendable (LivePreviewSegments) -> Void)?
            ) = state.withLock { s in
                s.activeLiveSegment = confirmed + stash
                return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
            }
            callback?(combined, false)
            segCallback?(segments)

        case "conversation.item.input_audio_transcription.delta":
            let delta = (json["delta"] as? String) ?? ""
            let (combined, segments, callback, segCallback): (
                String,
                LivePreviewSegments,
                (@Sendable (String, Bool) -> Void)?,
                (@Sendable (LivePreviewSegments) -> Void)?
            ) = state.withLock { s in
                s.activeLiveSegment += delta
                return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
            }
            callback?(combined, false)
            segCallback?(segments)

        case "conversation.item.input_audio_transcription.completed":
            let transcript = (json["transcript"] as? String) ?? ""
            let (combined, segments, callback, segCallback): (
                String,
                LivePreviewSegments,
                (@Sendable (String, Bool) -> Void)?,
                (@Sendable (LivePreviewSegments) -> Void)?
            ) = state.withLock { s in
                let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    s.completedSegments.append(clean)
                }
                s.activeLiveSegment = ""
                return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
            }
            callback?(combined, true)
            segCallback?(segments)

        case "session.finished":
            let (combined, segments, callback, segCallback): (
                String,
                LivePreviewSegments,
                (@Sendable (String, Bool) -> Void)?,
                (@Sendable (LivePreviewSegments) -> Void)?
            ) = state.withLock { s in
                s.didReceiveServerFinish = true
                s.flushActivePartial()
                return (s.combinedTranscript(), s.previewSegments(), s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
            }
            callback?(combined, true)
            segCallback?(segments)
            resolveFinish(with: nil)

        case "conversation.item.input_audio_transcription.failed", "error":
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? VoketL10n.tr("error.dashscope_stream_error")
            handleTransportFailure(CloudDictationError.httpError(statusCode: 400, message: msg))

        default:
            break
        }
    }

    private func handleTransportFailure(_ error: Error) {
        let errorCallback: (@Sendable (Error) -> Void)? = state.withLock { s in
            guard !s.isClosed else { return nil }
            if s.fatalError == nil { s.fatalError = error }
            return s.onError
        }
        resolveSetup(with: error)
        resolveFinish(with: error)
        errorCallback?(error)
    }

    private func resolveSetup(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = state.withLock { s in
            let c = s.setupContinuation
            s.setupContinuation = nil
            return c
        }
        guard let cont else { return }
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

    private func resolveFinish(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = state.withLock { s in
            let c = s.finishContinuation
            s.finishContinuation = nil
            return c
        }
        guard let cont else { return }
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

    private func close() {
        let (task, rTask, sCont, fCont): (
            URLSessionWebSocketTask?,
            Task<Void, Never>?,
            CheckedContinuation<Void, Error>?,
            CheckedContinuation<Void, Error>?
        ) = state.withLock { s in
            s.isClosed = true
            let t = s.webSocketTask; s.webSocketTask = nil
            let r = s.receiveTask; s.receiveTask = nil
            let sc = s.setupContinuation; s.setupContinuation = nil
            let fc = s.finishContinuation; s.finishContinuation = nil
            s.pcmStaging.removeAll(keepingCapacity: false)
            s.pendingFrames.removeAll(keepingCapacity: false)
            s.indexedSentences.removeAll(keepingCapacity: false)
            s.committedSentenceIDs.removeAll(keepingCapacity: false)
            s.completedSegments.removeAll(keepingCapacity: false)
            s.activeLiveSegment = ""
            s.onDisplayTextChanged = nil
            s.onPreviewSegmentsChanged = nil
            s.onError = nil
            return (t, r, sc, fc)
        }
        rTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        sCont?.resume(throwing: CancellationError())
        fCont?.resume(throwing: CancellationError())
    }

    // MARK: - Static Wire Builders (Unit-Tested)

    static func webSocketURL(
        baseURL: String,
        model: String,
        wireProtocol: WireProtocol? = nil
    ) throws -> URL {
        let resolvedProtocol = wireProtocol ?? selectWireProtocol(model: model, baseURL: baseURL)
        var base = CloudDictationClient.normalizedDashScopeBaseURL(baseURL)
        if base.hasSuffix("/compatible-mode/v1") {
            base = String(base.dropLast("/compatible-mode/v1".count))
        }
        if base.hasPrefix("https://") {
            base = "wss://" + base.dropFirst("https://".count)
        } else if base.hasPrefix("http://") {
            base = "ws://" + base.dropFirst("http://".count)
        } else if !base.hasPrefix("wss://") && !base.hasPrefix("ws://") {
            base = "wss://" + base
        }

        let full: String
        switch resolvedProtocol {
        case .inferenceDuplex:
            full = base.contains("/api-ws/v1/inference") ? base : "\(base)/api-ws/v1/inference"
        case .realtimeEvents:
            let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? model
            full = base.contains("/api-ws/v1/realtime")
                ? base
                : "\(base)/api-ws/v1/realtime?model=\(encodedModel)"
        }
        guard let url = URL(string: full) else {
            throw CloudDictationError.invalidEndpoint(full)
        }
        return url
    }

    static func makeInferenceRunTaskPayload(
        model: String,
        taskID: String,
        vocabulary: [String],
        disfluencyRemoval: Bool = true,
        languageHint: String = ""
    ) throws -> String {
        let hotwords = ParsedVocabulary(asrTerms: vocabulary).asrHotwordWeights(weight: 4)
        let lowerModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isQwenAudio4 = lowerModel.contains("qwen-audio-4")
        let supportsNearFieldVAD = isQwenAudio4 || lowerModel.contains("qwen-audio-3.1-asr-flash-streaming")

        var parameters: [String: Any] = [
            "format": "pcm",
            "sample_rate": 16_000,
            "max_sentence_silence": 800,
            "disfluency_removal_enabled": disfluencyRemoval,
        ]
        if supportsNearFieldVAD {
            parameters["vad_model"] = "near_meeting_16k"
        }
        if disfluencyRemoval && isQwenAudio4 {
            parameters["smooth_prompt"] = Self.defaultSmoothPrompt
        }
        let lang = languageHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lang.isEmpty, lang != "auto" {
            let code = lang.components(separatedBy: "-").first ?? lang
            if !code.isEmpty {
                parameters["language_hints"] = [code]
            }
        }
        if !hotwords.isEmpty {
            parameters["vocabulary"] = hotwords
        }

        let payload: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskID,
                "streaming": "duplex",
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": model,
                "input": [:] as [String: Any],
                "parameters": parameters,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func makeInferenceFinishTaskPayload(taskID: String) -> String {
        #"{"header":{"action":"finish-task","streaming":"duplex","task_id":"\#(taskID)"},"payload":{"input":{}}}"#
    }

    static func makeSessionUpdatePayload(vocabulary: [String], languageHint: String) throws -> String {
        var transcriptionCfg: [String: Any] = [:]
        let lang = languageHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lang.isEmpty, lang != "auto" {
            transcriptionCfg["language"] = lang.components(separatedBy: "-").first ?? lang
        }
        if !vocabulary.isEmpty {
            transcriptionCfg["corpus"] = [
                "text": String(vocabulary.prefix(200).joined(separator: ", ").prefix(4000)),
            ]
        }

        var sessionObj: [String: Any] = [
            "modalities": ["text"],
            "input_audio_format": "pcm",
            "sample_rate": 16_000,
            "turn_detection": [
                "type": "server_vad",
                "threshold": 0.2,
                "silence_duration_ms": 800,
            ],
        ]
        if !transcriptionCfg.isEmpty {
            sessionObj["input_audio_transcription"] = transcriptionCfg
        }

        let payload: [String: Any] = [
            "event_id": "evt_setup",
            "type": "session.update",
            "session": sessionObj,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func makeAudioAppendPayload(pcmData: Data) -> String {
        CloudDictationClient.makeASCIIWrappedBase64String(
            prefix: #"{"event_id":"evt_a","type":"input_audio_buffer.append","audio":""#,
            data: pcmData,
            suffix: #""}"#
        )
    }

    static func makeSessionFinishPayload() -> String {
        #"{"event_id":"evt_finish","type":"session.finish"}"#
    }
}
