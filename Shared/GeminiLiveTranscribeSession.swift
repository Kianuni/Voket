import Foundation
import os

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

public struct LivePreviewSegments: Equatable, Sendable {
    public let stable: String
    public let tentative: String

    public init(stable: String, tentative: String) {
        self.stable = stable
        self.tentative = tentative
    }

    public var isEmpty: Bool {
        stable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && tentative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Splits a confirmed `stable` prefix and an unconfirmed `tentative` tail cleanly without duplicating shared prefixes.
    public static func split(stable: String, tentative: String) -> LivePreviewSegments {
        let cleanStable = stable.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTentative = tentative.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanTentative.isEmpty {
            return LivePreviewSegments(stable: cleanStable, tentative: "")
        }
        if cleanStable.isEmpty {
            return LivePreviewSegments(stable: "", tentative: cleanTentative)
        }
        if cleanTentative.hasPrefix(cleanStable) {
            let tail = String(cleanTentative.dropFirst(cleanStable.count))
            return LivePreviewSegments(stable: cleanStable, tentative: tail)
        }
        if cleanStable.hasSuffix(cleanTentative) {
            return LivePreviewSegments(stable: cleanStable, tentative: "")
        }
        let needsSpace: Bool
        if let last = cleanStable.unicodeScalars.last, let first = cleanTentative.unicodeScalars.first {
            needsSpace = last.isASCII
                && !CharacterSet.whitespacesAndNewlines.contains(last)
                && first.isASCII
                && CharacterSet.alphanumerics.contains(first)
        } else {
            needsSpace = false
        }
        return LivePreviewSegments(
            stable: cleanStable,
            tentative: needsSpace ? " \(cleanTentative)" : cleanTentative
        )
    }

    public var combinedText: String {
        "\(stable)\(tentative)".trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public protocol RealtimeTranscribeSessionProtocol: AnyObject, Sendable {
    var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)? { get set }
    var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)? { get set }
    var onError: (@Sendable (Error) -> Void)? { get set }
    var createdAt: ContinuousClock.Instant { get }
    var isUsableForPrewarm: Bool { get }

    func appendPCM(_ data: Data)
    func finishAudioAndAwaitFinal(timeoutSeconds: Double) async throws -> LiveTranscribeResult
    func cancel()
}

// MARK: - Google Gemini Live Transcribe 1 (`BidiGenerateContent` WebSocket)

public final class GeminiLiveTranscribeSession: RealtimeTranscribeSessionProtocol, Sendable {
    private struct State: Sendable {
        var webSocketTask: URLSessionWebSocketTask?
        var receiveTask: Task<Void, Never>?

        var isSetupComplete = false
        var isClosed = false
        var isFinishing = false
        var didReceiveFinalResult = false

        var pcmStaging = Data()
        var pendingPayloads: [String] = []

        var finalizedText = ""
        var interimText = ""
        var latestUsage: TokenUsage?
        var fatalError: Error?

        var setupContinuation: CheckedContinuation<Void, Error>?
        var finishContinuation: CheckedContinuation<Void, Error>?

        var onDisplayTextChanged: (@Sendable (String, Bool) -> Void)?
        var onPreviewSegmentsChanged: (@Sendable (LivePreviewSegments) -> Void)?
        var onError: (@Sendable (Error) -> Void)?
    }

    public let createdAt = ContinuousClock.now

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let session: URLSession
    private let chunkTargetBytes = 2_048 // 64 ms @ 16 kHz Int16 mono for snappy real-time streaming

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
        state.withLock { s in
            s.webSocketTask = task
            s.isSetupComplete = false
            s.isClosed = false
            s.isFinishing = false
            s.didReceiveFinalResult = false
            s.pcmStaging.removeAll(keepingCapacity: true)
            s.pendingPayloads.removeAll(keepingCapacity: true)
            s.finalizedText = ""
            s.interimText = ""
            s.latestUsage = nil
            s.fatalError = nil
        }

        task.resume()
        sendTextFrame(setupJSON, on: task)

        let rTask = Task<Void, Never> { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
        state.withLock { $0.receiveTask = rTask }
    }

    public func appendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        let framesToSend: [Data] = state.withLock { s in
            guard !s.isClosed, !s.isFinishing else { return [] }
            s.didReceiveFinalResult = false
            s.pcmStaging.append(data)
            var out: [Data] = []
            while s.pcmStaging.count >= chunkTargetBytes {
                out.append(Data(s.pcmStaging.prefix(chunkTargetBytes)))
                s.pcmStaging.removeFirst(chunkTargetBytes)
            }
            return out
        }
        for frame in framesToSend {
            enqueueOrSendAudio(frame)
        }
    }

    public func finishAudioAndAwaitFinal(timeoutSeconds: Double = 3.2) async throws -> LiveTranscribeResult {
        let stopStart = ContinuousClock.now

        let (trailingPCM, alreadyFailed): (Data, Error?) = state.withLock { s in
            s.isFinishing = true
            let rem = s.pcmStaging
            s.pcmStaging.removeAll(keepingCapacity: false)
            return (rem, s.fatalError)
        }

        if let alreadyFailed {
            close()
            throw alreadyFailed
        }

        if !trailingPCM.isEmpty {
            enqueueOrSendAudio(trailingPCM)
        }
        enqueueOrSendJSON(Self.makeAudioStreamEndPayload())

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
                    if s.didReceiveFinalResult {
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
        let (finalized, usage, didFinish, fatalErr): (String, TokenUsage?, Bool, Error?) = state.withLock { s in
            (s.finalizedText, s.latestUsage, s.didReceiveFinalResult, s.fatalError)
        }
        close()
        if let fatalErr {
            throw fatalErr
        }
        guard didFinish else {
            throw CloudDictationError.networkFailure(VoketL10n.tr("error.timeout"))
        }
        return LiveTranscribeResult(
            finalText: finalized.trimmingCharacters(in: .whitespacesAndNewlines),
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
            live.resolveSetup(with: CloudDictationError.networkFailure(VoketL10n.tr("connectivity.gemini_ws_timeout")))
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: (Bool, Error?) = live.state.withLock { s in
                    if s.isSetupComplete {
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
            let cleanModel = model.replacingOccurrences(of: "models/", with: "")
            return VoketL10n.tr("connectivity.gemini_ws_ok", cleanModel)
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
        let taskToSend: URLSessionWebSocketTask? = state.withLock { s in
            guard !s.isClosed else { return nil }
            if !s.isSetupComplete {
                s.pendingPayloads.append(json)
                return nil
            }
            return s.webSocketTask
        }
        if let taskToSend {
            sendTextFrame(json, on: taskToSend)
        }
    }

    private func flushPendingPayloads() {
        let (task, queued): (URLSessionWebSocketTask?, [String]) = state.withLock { s in
            guard !s.isClosed, s.isSetupComplete else { return (nil, []) }
            let items = s.pendingPayloads
            s.pendingPayloads.removeAll(keepingCapacity: false)
            return (s.webSocketTask, items)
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
                let alreadyClosed = state.withLock { $0.isClosed }
                if !alreadyClosed {
                    let closeCode = task.closeCode
                    let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let friendly: Error
                    if closeCode != .invalid && closeCode != .normalClosure {
                        let detail = closeReason.isEmpty ? "WS close \(closeCode.rawValue)" : "\(closeCode.rawValue): \(closeReason)"
                        friendly = CloudDictationError.networkFailure(VoketL10n.tr("error.live_disconnected", detail))
                    } else {
                        friendly = CloudDictationError.networkFailure(error.localizedDescription)
                    }
                    handleTransportFailure(friendly)
                }
                break
            }
        }
    }

    internal func handleIncomingData(_ data: Data) {
        let events = Self.parseServerMessage(data)
        for event in events {
            switch event {
            case .ready:
                state.withLock { $0.isSetupComplete = true }
                resolveSetup(with: nil)
                flushPendingPayloads()

            case .interim(let text):
                let (segments, callback, segCallback): (
                    LivePreviewSegments,
                    (@Sendable (String, Bool) -> Void)?,
                    (@Sendable (LivePreviewSegments) -> Void)?
                ) = state.withLock { s in
                    s.interimText = text
                    let seg = LivePreviewSegments.split(stable: s.finalizedText, tentative: s.interimText)
                    return (seg, s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
                }
                callback?(segments.combinedText, false)
                segCallback?(segments)

            case .finalTranscript(let text):
                let (shouldFinishAfterShortPause, segments, callback, segCallback): (
                    Bool,
                    LivePreviewSegments,
                    (@Sendable (String, Bool) -> Void)?,
                    (@Sendable (LivePreviewSegments) -> Void)?
                ) = state.withLock { s in
                    s.finalizedText = text
                    s.interimText = ""
                    if s.isFinishing {
                        s.didReceiveFinalResult = true
                    }
                    let seg = LivePreviewSegments.split(stable: s.finalizedText, tentative: "")
                    return (s.isFinishing, seg, s.onDisplayTextChanged, s.onPreviewSegmentsChanged)
                }
                callback?(text, true)
                segCallback?(segments)
                if shouldFinishAfterShortPause {
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(120))
                        self?.resolveFinish(with: nil)
                    }
                }

            case .turnComplete:
                let shouldFinish = state.withLock { s -> Bool in
                    s.didReceiveFinalResult = true
                    return s.isFinishing
                }
                if shouldFinish {
                    resolveFinish(with: nil)
                }

            case .usage(let usage):
                state.withLock { $0.latestUsage = usage }
            }
        }
    }

    private func handleTransportFailure(_ error: Error) {
        let errorCallback: (@Sendable (Error) -> Void)? = state.withLock { s in
            guard !s.isClosed else { return nil }
            if s.fatalError == nil {
                s.fatalError = error
            }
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
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    private func resolveFinish(with error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = state.withLock { s in
            let c = s.finishContinuation
            s.finishContinuation = nil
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
        ) = state.withLock { s in
            s.isClosed = true
            let t = s.webSocketTask
            s.webSocketTask = nil
            let r = s.receiveTask
            s.receiveTask = nil
            let sc = s.setupContinuation
            s.setupContinuation = nil
            let fc = s.finishContinuation
            s.finishContinuation = nil
            s.pcmStaging.removeAll(keepingCapacity: false)
            s.pendingPayloads.removeAll(keepingCapacity: false)
            s.finalizedText = ""
            s.interimText = ""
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

    internal static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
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
