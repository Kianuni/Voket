import Foundation

public enum LiveTranscribeEvent: Equatable, Sendable {
    case ready
    case interim(String)
    case finalTranscript(String)
    case turnComplete
    case usage(TokenUsage)
}

public struct LiveTranscribeResult: Sendable {
    public let finalText: String
    public let usage: TokenUsage?
    public let postStopMs: Int
}

public protocol RealtimeTranscribeSessionProtocol: AnyObject, Sendable {
    var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)? { get set }
    var onError: (@Sendable (Error) -> Void)? { get set }
    var createdAt: ContinuousClock.Instant { get }
    var isUsableForPrewarm: Bool { get }

    func appendPCM(_ data: Data)
    func finishAudioAndAwaitFinal(timeoutSeconds: Double) async throws -> LiveTranscribeResult
    func cancel()
}

// MARK: - 1. Google Gemini Live Transcribe 1 (`BidiGenerateContent` WebSocket)

public final class GeminiLiveTranscribeSession: RealtimeTranscribeSessionProtocol, @unchecked Sendable {
    public let createdAt = ContinuousClock.now

    private let lock = NSLock()
    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    private var isSetupComplete = false
    private var isClosed = false
    private var isFinishing = false

    private var pcmStaging = Data()
    private var pendingPayloads: [String] = []
    private let chunkTargetBytes = 2_048 // 64 ms @ 16 kHz Int16 mono for snappy real-time streaming

    private var finalizedText = ""
    private var interimText = ""
    private var latestUsage: TokenUsage?
    private var fatalError: Error?

    private var setupContinuation: CheckedContinuation<Void, Error>?
    private var finishContinuation: CheckedContinuation<Void, Error>?

    public var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public var isUsableForPrewarm: Bool {
        lock.withLock {
            !isClosed && !isFinishing && fatalError == nil
        }
    }

    public init(session: URLSession = VoketURLSessionFactory.sharedEphemeral) {
        self.session = session
    }

    public func start(
        baseURL: String,
        model: String,
        apiKey: String,
        smartMode: Bool,
        vocabulary: [String],
        languageHint: String,
        sourceText: String? = nil
    ) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw CloudDictationError.missingAPIKey(CloudProviderKind.gemini.displayName)
        }
        let wsURL = try Self.webSocketURL(baseURL: baseURL)
        let setupJSON = try Self.makeSetupPayload(
            model: model,
            smartMode: smartMode,
            vocabulary: vocabulary,
            languageHint: languageHint,
            sourceText: sourceText
        )

        var request = URLRequest(url: wsURL)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        let task = session.webSocketTask(with: request)
        lock.withLock {
            self.webSocketTask = task
            self.isSetupComplete = false
            self.isClosed = false
            self.isFinishing = false
            self.pcmStaging.removeAll(keepingCapacity: true)
            self.pendingPayloads.removeAll(keepingCapacity: true)
            self.finalizedText = ""
            self.interimText = ""
            self.latestUsage = nil
            self.fatalError = nil
        }

        task.resume()
        sendTextFrame(setupJSON, on: task)

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    public func appendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        var framesToSend: [Data] = []
        lock.withLock {
            guard !isClosed, !isFinishing else { return }
            pcmStaging.append(data)
            while pcmStaging.count >= chunkTargetBytes {
                let slice = pcmStaging.prefix(chunkTargetBytes)
                framesToSend.append(Data(slice))
                pcmStaging.removeFirst(chunkTargetBytes)
            }
        }
        for frame in framesToSend {
            enqueueOrSendAudio(frame)
        }
    }

    public func finishAudioAndAwaitFinal(timeoutSeconds: Double = 3.2) async throws -> LiveTranscribeResult {
        let stopStart = ContinuousClock.now

        let (trailingPCM, alreadyFailed, currentFinal, currentInterim): (Data, Error?, String, String) = lock.withLock {
            self.isFinishing = true
            let rem = self.pcmStaging
            self.pcmStaging.removeAll(keepingCapacity: false)
            return (rem, self.fatalError, self.finalizedText, self.interimText)
        }

        if let alreadyFailed {
            close()
            if !currentFinal.isEmpty || !currentInterim.isEmpty {
                let merged = Self.mergedDisplayText(finalized: currentFinal, interim: currentInterim)
                return LiveTranscribeResult(finalText: merged, usage: latestUsage, postStopMs: Self.elapsedMs(since: stopStart))
            }
            throw alreadyFailed
        }

        if !trailingPCM.isEmpty {
            enqueueOrSendAudio(trailingPCM)
        }
        enqueueOrSendJSON(Self.makeAudioStreamEndPayload())

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            self?.resolveFinish(with: nil)
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var shouldResumeImmediately = false
                var immediateError: Error?
                lock.withLock {
                    if isClosed {
                        shouldResumeImmediately = true
                        immediateError = fatalError
                    } else {
                        self.finishContinuation = continuation
                    }
                }
                if shouldResumeImmediately {
                    if let immediateError {
                        continuation.resume(throwing: immediateError)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            timeoutTask.cancel()
            let fallbackText = lock.withLock { Self.mergedDisplayText(finalized: finalizedText, interim: interimText) }
            close()
            if !fallbackText.isEmpty {
                return LiveTranscribeResult(finalText: fallbackText, usage: latestUsage, postStopMs: Self.elapsedMs(since: stopStart))
            }
            throw error
        }

        timeoutTask.cancel()
        let (finalText, usage) = lock.withLock {
            (Self.mergedDisplayText(finalized: finalizedText, interim: interimText), latestUsage)
        }
        close()
        return LiveTranscribeResult(
            finalText: finalText.trimmingCharacters(in: .whitespacesAndNewlines),
            usage: usage,
            postStopMs: Self.elapsedMs(since: stopStart)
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
        let live = GeminiLiveTranscribeSession()
        try live.start(
            baseURL: baseURL,
            model: model,
            apiKey: apiKey,
            smartMode: true,
            vocabulary: [],
            languageHint: ""
        )

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            live.resolveSetup(with: CloudDictationError.networkFailure("WebSocket 握手超时"))
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumeNow = false
                var existingError: Error?
                live.lock.withLock {
                    if live.isSetupComplete {
                        resumeNow = true
                    } else if let err = live.fatalError {
                        resumeNow = true
                        existingError = err
                    } else {
                        live.setupContinuation = continuation
                    }
                }
                if resumeNow {
                    if let existingError {
                        continuation.resume(throwing: existingError)
                    } else {
                        continuation.resume()
                    }
                }
            }
            timeoutTask.cancel()
            live.close()
            let cleanModel = model.replacingOccurrences(of: "models/", with: "")
            return "实时流式 WebSocket 连接正常 (\(cleanModel))"
        } catch {
            timeoutTask.cancel()
            live.close()
            throw error
        }
    }

    // MARK: - Internal Send / Receive

    private func enqueueOrSendAudio(_ pcm: Data) {
        guard let json = try? Self.makeAudioPayload(pcmData: pcm) else { return }
        enqueueOrSendJSON(json)
    }

    private func enqueueOrSendJSON(_ json: String) {
        let taskToSend: URLSessionWebSocketTask? = lock.withLock {
            guard !isClosed else { return nil }
            if !isSetupComplete {
                pendingPayloads.append(json)
                return nil
            }
            return webSocketTask
        }
        if let taskToSend {
            sendTextFrame(json, on: taskToSend)
        }
    }

    private func flushPendingPayloads() {
        let (task, queued): (URLSessionWebSocketTask?, [String]) = lock.withLock {
            guard !isClosed, isSetupComplete else { return (nil, []) }
            let items = pendingPayloads
            pendingPayloads.removeAll(keepingCapacity: false)
            return (webSocketTask, items)
        }
        guard let task else { return }
        for item in queued {
            sendTextFrame(item, on: task)
        }
    }

    private func sendTextFrame(_ text: String, on task: URLSessionWebSocketTask) {
        task.send(.string(text)) { [weak self] error in
            if let error {
                self?.handleTransportFailure(error)
            }
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                handleIncomingData(data)
            } catch {
                let alreadyClosed = lock.withLock { isClosed }
                if !alreadyClosed {
                    let closeCode = task.closeCode
                    let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let friendly: Error
                    if closeCode != .invalid && closeCode != .normalClosure {
                        let detail = closeReason.isEmpty ? "WS close \(closeCode.rawValue)" : "\(closeCode.rawValue): \(closeReason)"
                        friendly = CloudDictationError.networkFailure("实时流式连接中断（\(detail)）")
                    } else {
                        friendly = CloudDictationError.networkFailure(error.localizedDescription)
                    }
                    handleTransportFailure(friendly)
                }
                break
            }
        }
    }

    private func handleIncomingData(_ data: Data) {
        let events = Self.parseServerMessage(data)
        for event in events {
            switch event {
            case .ready:
                lock.withLock { isSetupComplete = true }
                resolveSetup(with: nil)
                flushPendingPayloads()

            case .interim(let text):
                let merged: String = lock.withLock {
                    self.interimText = text
                    return Self.mergedDisplayText(finalized: self.finalizedText, interim: self.interimText)
                }
                onDisplayTextChanged?(merged, false)

            case .finalTranscript(let text):
                let shouldFinishAfterShortPause: Bool = lock.withLock {
                    self.finalizedText = text
                    self.interimText = ""
                    return self.isFinishing
                }
                onDisplayTextChanged?(text, true)
                if shouldFinishAfterShortPause {
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(120))
                        self?.resolveFinish(with: nil)
                    }
                }

            case .turnComplete:
                let shouldFinish = lock.withLock { isFinishing }
                if shouldFinish {
                    resolveFinish(with: nil)
                }

            case .usage(let usage):
                lock.withLock { self.latestUsage = usage }
            }
        }
    }

    private func handleTransportFailure(_ error: Error) {
        let shouldNotify: Bool = lock.withLock {
            guard !isClosed else { return false }
            if fatalError == nil {
                fatalError = error
            }
            return true
        }
        resolveSetup(with: error)
        resolveFinish(with: error)
        if shouldNotify {
            onError?(error)
        }
    }

    private func resolveSetup(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = setupContinuation
            setupContinuation = nil
            return c
        }
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    private func resolveFinish(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = finishContinuation
            finishContinuation = nil
            return c
        }
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    private func close() {
        let (task, rTask, sCont, fCont): (
            URLSessionWebSocketTask?,
            Task<Void, Never>?,
            CheckedContinuation<Void, Error>?,
            CheckedContinuation<Void, Error>?
        ) = lock.withLock {
            isClosed = true
            let t = webSocketTask
            webSocketTask = nil
            let r = receiveTask
            receiveTask = nil
            let s = setupContinuation
            setupContinuation = nil
            let f = finishContinuation
            finishContinuation = nil
            pcmStaging.removeAll(keepingCapacity: false)
            pendingPayloads.removeAll(keepingCapacity: false)
            return (t, r, s, f)
        }
        rTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        sCont?.resume(throwing: CancellationError())
        fCont?.resume()
    }

    fileprivate static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: .now)
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    // MARK: - Static Wire Builders & Parsers (Unit-Tested)

    static func webSocketURL(baseURL: String) throws -> URL {
        var base = CloudDictationClient.normalizedBaseURL(baseURL, fallback: CloudProviderKind.gemini.defaultBaseURL)
        for suffix in ["/interactions", "/v1beta", "/v1"] {
            if base.hasSuffix(suffix) {
                base = String(base.dropLast(suffix.count))
            }
        }
        if base.hasPrefix("https://") {
            base = "wss://" + base.dropFirst("https://".count)
        } else if base.hasPrefix("http://") {
            base = "ws://" + base.dropFirst("http://".count)
        } else if !base.hasPrefix("wss://") && !base.hasPrefix("ws://") {
            base = "wss://" + base
        }

        let path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        let full = base.contains("BidiGenerateContent") ? base : base + path
        guard let url = URL(string: full) else {
            throw CloudDictationError.invalidEndpoint(full)
        }
        return url
    }

    static func makeSetupPayload(
        model: String,
        smartMode: Bool,
        vocabulary: [String],
        languageHint: String,
        sourceText: String? = nil
    ) throws -> String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? "gemini-transcribe-live-1" : trimmedModel
        let fullModel = resolvedModel.hasPrefix("models/") ? resolvedModel : "models/\(resolvedModel)"

        let effectiveSmart = smartMode || (sourceText?.isEmpty == false)
        var transcriptionConfig: [String: Any] = [
            "mode": effectiveSmart ? "SMART" : "VERBATIM",
        ]
        if let sourceText, !sourceText.isEmpty, sourceText.utf8.count <= 64_000 {
            transcriptionConfig["sourceText"] = sourceText
        }
        if !vocabulary.isEmpty {
            transcriptionConfig["customVocabulary"] = Array(vocabulary.prefix(1000))
        }
        let bcp47 = CloudDictationClient.mapLanguageToBCP47(languageHint)
        if !bcp47.isEmpty {
            transcriptionConfig["languageCodes"] = [bcp47]
        }

        let payload: [String: Any] = [
            "setup": [
                "model": fullModel,
                "generationConfig": [
                    "responseModalities": ["TEXT"],
                ],
                "inputAudioTranscription": transcriptionConfig,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func makeAudioPayload(pcmData: Data) throws -> String {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcmData.base64EncodedString(),
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func makeAudioStreamEndPayload() -> String {
        #"{"realtimeInput":{"audioStreamEnd":true}}"#
    }

    static func parseServerMessage(_ data: Data) -> [LiveTranscribeEvent] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var events: [LiveTranscribeEvent] = []

        if json["setupComplete"] != nil {
            events.append(.ready)
        }

        if let usage = CloudDictationClient.parseTokenUsage(from: data) {
            events.append(.usage(usage))
        }

        if let sc = json["serverContent"] as? [String: Any] {
            if let interim = sc["interimInputTranscription"] as? [String: Any],
               let text = interim["text"] as? String {
                events.append(.interim(text))
            }
            if let finalObj = sc["inputTranscription"] as? [String: Any] {
                let text = (finalObj["text"] as? String) ?? ""
                events.append(.finalTranscript(text))
            }
            if (sc["generationComplete"] as? Bool) == true || (sc["turnComplete"] as? Bool) == true {
                events.append(.turnComplete)
            }
        }

        return events
    }

    /// Combines cumulative finalized SMART transcript with live in-progress interim text without duplicate prefixes.
    static func mergedDisplayText(finalized: String, interim: String) -> String {
        let cleanFinal = finalized.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInterim = interim.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanFinal.isEmpty { return cleanInterim }
        if cleanInterim.isEmpty { return cleanFinal }
        if cleanInterim.hasPrefix(cleanFinal) { return cleanInterim }
        if cleanFinal.hasSuffix(cleanInterim) { return cleanFinal }

        let needsSpace: Bool
        if let last = cleanFinal.unicodeScalars.last, let first = cleanInterim.unicodeScalars.first {
            needsSpace = last.isASCII && first.isASCII && CharacterSet.alphanumerics.contains(last) && CharacterSet.alphanumerics.contains(first)
        } else {
            needsSpace = false
        }
        return needsSpace ? "\(cleanFinal) \(cleanInterim)" : "\(cleanFinal)\(cleanInterim)"
    }
}

// MARK: - 2. Alibaba DashScope Streaming WebSocket (`qwen-audio-4-asr-streaming` Duplex Binary + `qwen3-asr-flash-realtime`)

public final class DashScopeLiveTranscribeSession: RealtimeTranscribeSessionProtocol, @unchecked Sendable {
    public enum WireProtocol: Equatable, Sendable {
        /// `/api-ws/v1/inference` duplex binary PCM + instant weighted `vocabulary` (`qwen-audio-4-asr-streaming`).
        case inferenceDuplex
        /// `/api-ws/v1/realtime` server-VAD Base64 JSON (`qwen3-asr-flash-realtime`).
        case realtimeEvents
    }

    private enum OutboundFrame {
        case text(String)
        case binary(Data)
    }

    public let createdAt = ContinuousClock.now

    private let lock = NSLock()
    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    private var wireProtocol: WireProtocol = .inferenceDuplex
    private var taskID: String = ""
    private var isSessionReady = false
    private var isClosed = false
    private var isFinishing = false

    private var pcmStaging = Data()
    private var pendingFrames: [OutboundFrame] = []
    private let chunkTargetBytes = 3_200 // 100 ms @ 16 kHz Int16 mono
    /// 320 ms trailing silence (5,120 Int16 zero samples = 10,240 bytes) so DashScope VAD flushes the final syllable cleanly.
    private static let tailSilenceBytes = 10_240

    private var indexedSentences: [Int: String] = [:]
    private var committedSentenceIDs = Set<Int>()
    private var completedSegments: [String] = []
    private var activeLiveSegment = ""
    private var fatalError: Error?

    private var setupContinuation: CheckedContinuation<Void, Error>?
    private var finishContinuation: CheckedContinuation<Void, Error>?

    public var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public var isUsableForPrewarm: Bool {
        lock.withLock {
            !isClosed && !isFinishing && fatalError == nil
        }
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
        let resolvedModel = trimmedModel.isEmpty ? "qwen-audio-4-asr-streaming" : trimmedModel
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
                disfluencyRemoval: smartMode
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
        lock.withLock {
            self.webSocketTask = task
            self.wireProtocol = proto
            self.taskID = generatedTaskID
            self.isSessionReady = false
            self.isClosed = false
            self.isFinishing = false
            self.pcmStaging.removeAll(keepingCapacity: true)
            self.pendingFrames.removeAll(keepingCapacity: true)
            self.indexedSentences.removeAll()
            self.committedSentenceIDs.removeAll()
            self.completedSegments.removeAll()
            self.activeLiveSegment = ""
            self.fatalError = nil
        }

        task.resume()
        sendFrame(.text(handshakeJSON), on: task)

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    public func appendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        var frames: [Data] = []
        var proto: WireProtocol = .inferenceDuplex
        lock.withLock {
            guard !isClosed, !isFinishing else { return }
            proto = wireProtocol
            pcmStaging.append(data)
            while pcmStaging.count >= chunkTargetBytes {
                frames.append(Data(pcmStaging.prefix(chunkTargetBytes)))
                pcmStaging.removeFirst(chunkTargetBytes)
            }
        }
        for frame in frames {
            enqueueAudioChunk(frame, wireProtocol: proto)
        }
    }

    public func finishAudioAndAwaitFinal(timeoutSeconds: Double = 3.2) async throws -> LiveTranscribeResult {
        let stopStart = ContinuousClock.now
        let (trailing, alreadyFailed, currentDisplay, proto, activeTaskID): (Data, Error?, String, WireProtocol, String) = lock.withLock {
            self.isFinishing = true
            let rem = self.pcmStaging
            self.pcmStaging.removeAll(keepingCapacity: false)
            return (rem, self.fatalError, self.combinedTranscriptLocked(), self.wireProtocol, self.taskID)
        }

        if let alreadyFailed {
            close()
            if !currentDisplay.isEmpty {
                return LiveTranscribeResult(finalText: currentDisplay, usage: nil, postStopMs: GeminiLiveTranscribeSession.elapsedMs(since: stopStart))
            }
            throw alreadyFailed
        }

        if !trailing.isEmpty {
            enqueueAudioChunk(trailing, wireProtocol: proto)
        }
        // Append 320 ms of trailing silence before finish-task / session.finish so server VAD commits the final word cleanly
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
            self?.resolveFinish(with: nil)
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumeNow = false
                var err: Error?
                lock.withLock {
                    if isClosed {
                        resumeNow = true
                        err = fatalError
                    } else {
                        self.finishContinuation = continuation
                    }
                }
                if resumeNow {
                    if let err { continuation.resume(throwing: err) } else { continuation.resume() }
                }
            }
        } catch {
            timeoutTask.cancel()
            let fallback = lock.withLock {
                flushActivePartialLocked()
                return combinedTranscriptLocked()
            }
            close()
            if !fallback.isEmpty {
                return LiveTranscribeResult(finalText: fallback, usage: nil, postStopMs: GeminiLiveTranscribeSession.elapsedMs(since: stopStart))
            }
            throw error
        }

        timeoutTask.cancel()
        let finalText = lock.withLock {
            flushActivePartialLocked()
            return combinedTranscriptLocked()
        }
        close()
        return LiveTranscribeResult(
            finalText: finalText.trimmingCharacters(in: .whitespacesAndNewlines),
            usage: nil,
            postStopMs: GeminiLiveTranscribeSession.elapsedMs(since: stopStart)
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
            ? "qwen-audio-4-asr-streaming"
            : model.trimmingCharacters(in: .whitespacesAndNewlines)
        try live.start(baseURL: baseURL, model: effectiveModel, apiKey: apiKey, vocabulary: [], languageHint: "")

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            live.resolveSetup(with: CloudDictationError.networkFailure("百炼实时流式握手超时"))
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumeNow = false
                var existingError: Error?
                live.lock.withLock {
                    if live.isSessionReady {
                        resumeNow = true
                    } else if let err = live.fatalError {
                        resumeNow = true
                        existingError = err
                    } else {
                        live.setupContinuation = continuation
                    }
                }
                if resumeNow {
                    if let existingError { continuation.resume(throwing: existingError) } else { continuation.resume() }
                }
            }
            timeoutTask.cancel()
            live.close()
            return "百炼实时流式连接正常 (\(effectiveModel))"
        } catch {
            timeoutTask.cancel()
            live.close()
            throw error
        }
    }

    // MARK: - Internal Transport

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

    private func flushActivePartialLocked() {
        let trimmed = activeLiveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            completedSegments.append(trimmed)
        }
        activeLiveSegment = ""
    }

    private func combinedTranscriptLocked() -> String {
        var ordered: [String] = indexedSentences.keys.sorted().compactMap { indexedSentences[$0] }
        ordered.append(contentsOf: completedSegments)
        let base = Self.joinSegments(ordered)
        let live = activeLiveSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        if live.isEmpty { return base }
        if live.hasPrefix(base) { return live }
        return Self.joinSegments([base, live])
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
        let taskToSend: URLSessionWebSocketTask? = lock.withLock {
            guard !isClosed else { return nil }
            if !isSessionReady {
                pendingFrames.append(frame)
                return nil
            }
            return webSocketTask
        }
        if let taskToSend {
            sendFrame(frame, on: taskToSend)
        }
    }

    private func flushPendingFrames() {
        let (task, items): (URLSessionWebSocketTask?, [OutboundFrame]) = lock.withLock {
            guard !isClosed, isSessionReady else { return (nil, []) }
            let queued = pendingFrames
            pendingFrames.removeAll(keepingCapacity: false)
            return (webSocketTask, queued)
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
                let closed = lock.withLock { isClosed }
                if !closed {
                    handleTransportFailure(CloudDictationError.networkFailure(error.localizedDescription))
                }
                break
            }
        }
    }

    private func handleIncomingData(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        // 1. DashScope Inference Duplex events (`header.event`: task-started / result-generated / task-finished / task-failed)
        if let header = json["header"] as? [String: Any],
           let event = header["event"] as? String {
            switch event {
            case "task-started":
                lock.withLock { isSessionReady = true }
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

                let combined: String? = lock.withLock {
                    if let id = sentenceID, id > 0 {
                        if self.committedSentenceIDs.contains(id) && !sentenceEnd {
                            return nil
                        }
                        let clean = (sentenceEnd ? text : (text + draft)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.isEmpty && !sentenceEnd {
                            return nil
                        }
                        if !clean.isEmpty {
                            self.indexedSentences[id] = clean
                        }
                        if sentenceEnd {
                            self.committedSentenceIDs.insert(id)
                            self.activeLiveSegment = draft
                        } else {
                            self.activeLiveSegment = ""
                        }
                        return self.combinedTranscriptLocked()
                    }

                    if sentenceEnd {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            self.completedSegments.append(clean)
                        }
                        self.activeLiveSegment = draft
                    } else {
                        self.activeLiveSegment = text + draft
                    }
                    return self.combinedTranscriptLocked()
                }
                if let combined {
                    onDisplayTextChanged?(combined, sentenceEnd)
                }

            case "task-finished":
                let combined: String = lock.withLock {
                    self.flushActivePartialLocked()
                    return self.combinedTranscriptLocked()
                }
                onDisplayTextChanged?(combined, true)
                resolveFinish(with: nil)

            case "task-failed":
                let code = (header["error_code"] as? String) ?? ""
                let msg = (header["error_message"] as? String) ?? "百炼流式任务失败"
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
            let becameReady: Bool = lock.withLock {
                let first = !isSessionReady
                isSessionReady = true
                return first
            }
            if becameReady || type == "session.updated" {
                resolveSetup(with: nil)
                flushPendingFrames()
            }

        case "conversation.item.input_audio_transcription.text":
            let confirmed = (json["text"] as? String) ?? ""
            let stash = (json["stash"] as? String) ?? ""
            let combined: String = lock.withLock {
                self.activeLiveSegment = confirmed + stash
                return self.combinedTranscriptLocked()
            }
            onDisplayTextChanged?(combined, false)

        case "conversation.item.input_audio_transcription.delta":
            let delta = (json["delta"] as? String) ?? ""
            let combined: String = lock.withLock {
                self.activeLiveSegment += delta
                return self.combinedTranscriptLocked()
            }
            onDisplayTextChanged?(combined, false)

        case "conversation.item.input_audio_transcription.completed":
            let transcript = (json["transcript"] as? String) ?? ""
            let combined: String = lock.withLock {
                let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    self.completedSegments.append(clean)
                }
                self.activeLiveSegment = ""
                return self.combinedTranscriptLocked()
            }
            onDisplayTextChanged?(combined, true)

        case "session.finished":
            let combined: String = lock.withLock {
                self.flushActivePartialLocked()
                return self.combinedTranscriptLocked()
            }
            onDisplayTextChanged?(combined, true)
            resolveFinish(with: nil)

        case "conversation.item.input_audio_transcription.failed", "error":
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "百炼流式识别错误"
            handleTransportFailure(CloudDictationError.httpError(statusCode: 400, message: msg))

        default:
            break
        }
    }

    private func handleTransportFailure(_ error: Error) {
        let notify: Bool = lock.withLock {
            guard !isClosed else { return false }
            if fatalError == nil { fatalError = error }
            return true
        }
        resolveSetup(with: error)
        resolveFinish(with: error)
        if notify { onError?(error) }
    }

    private func resolveSetup(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = setupContinuation
            setupContinuation = nil
            return c
        }
        guard let cont else { return }
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

    private func resolveFinish(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            let c = finishContinuation
            finishContinuation = nil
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
        ) = lock.withLock {
            isClosed = true
            let t = webSocketTask; webSocketTask = nil
            let r = receiveTask; receiveTask = nil
            let s = setupContinuation; setupContinuation = nil
            let f = finishContinuation; finishContinuation = nil
            pcmStaging.removeAll(keepingCapacity: false)
            pendingFrames.removeAll(keepingCapacity: false)
            return (t, r, s, f)
        }
        rTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        sCont?.resume(throwing: CancellationError())
        fCont?.resume()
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
        disfluencyRemoval: Bool = true
    ) throws -> String {
        let hotwords = ParsedVocabulary(asrTerms: vocabulary).asrHotwordWeights(weight: 4)
        var parameters: [String: Any] = [
            "format": "pcm",
            "sample_rate": 16_000,
            "max_sentence_silence": 800,
            "disfluency_removal_enabled": disfluencyRemoval,
        ]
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
        "{\"event_id\":\"evt_a\",\"type\":\"input_audio_buffer.append\",\"audio\":\"\(pcmData.base64EncodedString())\"}"
    }

    static func makeSessionFinishPayload() -> String {
        #"{"event_id":"evt_finish","type":"session.finish"}"#
    }
}
