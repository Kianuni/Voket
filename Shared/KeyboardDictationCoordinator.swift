import Foundation
import OSLog

private let coordLog = Logger(subsystem: "dev.voket.Voket.Keyboard", category: "coordinator")

public enum KeyboardPhase: Equatable, Sendable {
    case loading
    case idle
    case startingMic
    case recording
    case processing
}

public enum CaptureEndKind: Equatable, Sendable {
    case stoppedByUser
    case interrupted(String)
    case failed(String)
}

public enum CoordinatorCompletionEffect: Equatable, Sendable {
    case insertedText(text: String, autoSubmitReturn: Bool, statusMessage: String, autoDismissAfter: TimeInterval)
    case replaceTrailingText(expectedSuffix: String, replacement: String, statusMessage: String, autoDismissAfter: TimeInterval)
    case deletedSelection(statusMessage: String, autoDismissAfter: TimeInterval)
    case blockedByTargetSwitch(showNoticeIfVisible: Bool)
    case statusNotice(message: String, isError: Bool, autoDismissAfter: TimeInterval?)
    case cancelledToIdle
}

/// Owns a single recording. Host app and keyboard effects cross this boundary
/// through callbacks, keeping the lifecycle independent of UIKit.
@MainActor
public final class KeyboardDictationCoordinator {
    public typealias RealtimeSessionFactory = (VoketSettings, String, String?) throws -> (any RealtimeTranscribeSessionProtocol)?

    public let configStore: VoketConfigStore
    public let historyStore: DictationHistoryStore
    public let failedVault: FailedDictationVault
    public let pipeline: CloudDictationPipeline
    private let standby: RealtimeStandby
    private let pcmSpool = PCMSpoolBuffer()
    private var streamHighPass = PCM16HighPassFilter()

    public private(set) var phase: KeyboardPhase = .loading {
        didSet {
            if oldValue != phase {
                onPhaseChanged?(phase)
            }
        }
    }
    public private(set) var activeSettings: VoketSettings
    public internal(set) var pendingBlockedRecoveryText: String?
    public var autoSubmitReturnOnCompletion = false
    public var pendingAutoStartAfterCaptureReady = false
    public var activeTrailingReplaceTarget: String? { recording?.target.intent.trailingTarget }

    // Callbacks wired by VoketKeyboardViewController (or unit tests)
    public var onPhaseChanged: ((KeyboardPhase) -> Void)?
    public var onLivePreviewChanged: ((_ text: String, _ isPlaceholder: Bool) -> Void)?
    public var onLivePreviewSegmentsChanged: ((LivePreviewSegments) -> Void)?
    public var onRecordingDurationChanged: ((Double) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onRequestStopCapture: ((_ immediate: Bool) -> Void)?
    public var onCompletion: ((CoordinatorCompletionEffect) -> Void)?
    public var insertionContextProvider: (() -> (hasWindow: Bool, isSecureTextEntry: Bool, currentKeyboardTypeRawValue: Int?))?
    public var textContextProvider: (() -> (documentContextBeforeInput: String?, returnKeyTypeRawValue: Int?))?
    public var targetIdentityProvider: (() -> (documentIdentifier: UUID?, selectedText: String?))?

    private struct Recording {
        let target: DictationTarget
        let tap = ContinuousClock.now
        var stopped: ContinuousClock.Instant?
        var micStartupMs: Int?
        var discarded = false
    }

    private struct ActiveStream: Sendable {
        let session: any RealtimeTranscribeSessionProtocol
        var previewStart: ContinuousClock.Instant
        var firstPartialMs: Int?
        var hasPreview = false
        var failed = false

        mutating func notePreview(_ text: String) -> Bool {
            hasPreview = !text.isEmpty
            if hasPreview && firstPartialMs == nil {
                firstPartialMs = previewStart.elapsedMilliseconds
            }
            return hasPreview
        }
    }

    private var recording: Recording?
    private var pending: DictationRequest?
    private(set) var processingTask: Task<Void, Never>?
    private(set) var activeDictationToken: UUID?
    private var stream: ActiveStream?
    var edits = KeyboardEditHistory()

    public init(
        configStore: VoketConfigStore = .shared,
        historyStore: DictationHistoryStore = .shared,
        failedVault: FailedDictationVault = .shared,
        pipeline: CloudDictationPipeline = CloudDictationPipeline(),
        realtimeSessionFactory: RealtimeSessionFactory? = nil
    ) {
        self.configStore = configStore
        self.historyStore = historyStore
        self.failedVault = failedVault
        self.pipeline = pipeline
        self.activeSettings = configStore.loadSettings()
        self.standby = RealtimeStandby(factory: realtimeSessionFactory ?? Self.defaultRealtimeSessionFactory)
    }

    deinit {
        processingTask?.cancel()
        stream?.session.cancel()
        pending?.audio.cleanup()
    }

    // MARK: - Lifecycle & Prewarming

    @discardableResult
    public func reloadActiveSettings() -> VoketSettings {
        let loaded = configStore.loadSettings()
        activeSettings = loaded
        return loaded
    }

    /// Transitions `.loading` -> `.idle` once `WebAudioCapture` finishes loading; returns `true` if a queued tap should auto-start.
    public func markCaptureReady() -> Bool {
        if phase == .loading {
            phase = .idle
        }
        if pendingAutoStartAfterCaptureReady && phase == .idle {
            pendingAutoStartAfterCaptureReady = false
            return true
        }
        return false
    }

    public func prewarmStandbyIfAllowed(hasFullAccess: Bool, hasMicPermission: Bool) {
        guard hasFullAccess, hasMicPermission else { return }

        let settings = reloadActiveSettings()
        let keys = configStore.resolvedAPIKeys(for: settings)
        guard !keys.asrKey.isEmpty else { return }

        guard settings.pipelineMode == .realtimeStreaming,
              settings.asrProvider == .gemini || settings.asrProvider == .dashscope
        else {
            tearDownStandbySession()
            pipeline.prewarm(settings: settings)
            return
        }

        standby.prewarm(settings: settings, apiKey: keys.asrKey)
    }

    public func tearDownStandbySession() {
        standby.cancel()
    }

    public func handleViewWillDisappear(isCapturing: Bool) {
        activeDictationToken = nil
        pendingAutoStartAfterCaptureReady = false
        pendingBlockedRecoveryText = nil
        clearPendingRawRestore()
        tearDownStandbySession()
        if isCapturing {
            recording?.discarded = true
        }
    }

    /// Synchronously persists any active recording (`>= 0.45s` audible PCM) into `failedVault` when iOS
    /// fires `NSExtensionHostWillResignActive` / `DidEnterBackground` (e.g. Low Power Mode 30s auto-lock)
    /// before `viewWillDisappear` finishes, so in-progress speech is never lost.
    @discardableResult
    public func handleHostWillResignActive(isCapturing: Bool) -> Bool {
        activeDictationToken = nil
        pendingAutoStartAfterCaptureReady = false
        pendingBlockedRecoveryText = nil
        clearPendingRawRestore()
        tearDownStandbySession()

        guard isCapturing, let capture = recording, !capture.discarded else {
            return false
        }
        recording = nil
        autoSubmitReturnOnCompletion = false
        let snapshot = pcmSpool.finalizeMappedSnapshot()
        stopProcessing()
        phase = .idle
        defer { snapshot.cleanup() }

        guard WAVEncoder.hasAudibleSpeech(snapshot.data, minDurationSeconds: 0.45) else {
            return false
        }
        let request = DictationRequest(
            target: capture.target,
            audio: snapshot,
            autoSubmit: false,
            stoppedAt: capture.stopped ?? .now,
            micStartupMs: capture.micStartupMs
        )
        return request.save(in: failedVault, reason: VoketL10n.tr("coordinator.vault.screen_locked_reason")) != nil
    }

    public func handleMemoryWarning() {
        releasePendingAudio()
        tearDownStandbySession()
        if phase != .recording {
            pcmSpool.discard()
        }
    }

    public func switchMode(
        _ newMode: PipelineMode,
        hasFullAccess: Bool,
        hasMicPermission: Bool
    ) -> VoketSettings? {
        guard phase == .idle else { return nil }
        var updated = configStore.loadSettings()
        ProviderCatalog.applyKeyboardModeSwitch(newMode, to: &updated)
        configStore.saveSettings(updated)
        activeSettings = updated
        prewarmStandbyIfAllowed(hasFullAccess: hasFullAccess, hasMicPermission: hasMicPermission)
        return updated
    }

    // MARK: - Recording

    public func prepareToStartRecording(
        selectedText: String?,
        targetKeyboardTypeRawValue: Int?,
        trailingReplaceTarget: String? = nil
    ) throws {
        pendingAutoStartAfterCaptureReady = false
        pendingBlockedRecoveryText = nil
        stopProcessing()
        pcmSpool.resetForNewRecording()
        streamHighPass.reset()
        autoSubmitReturnOnCompletion = false
        clearPendingRawRestore()
        let intent = DictationIntent(selection: selectedText, trailingTarget: trailingReplaceTarget)
        let target = makeTarget(intent, keyboardType: targetKeyboardTypeRawValue)
        let capture = Recording(target: target)
        let settings = reloadActiveSettings()
        let keys = configStore.resolvedAPIKeys(for: settings)

        if let session = try standby.takeOrCreate(settings: settings, apiKey: keys.asrKey, sourceText: intent.source) {
            stream = ActiveStream(session: session, previewStart: capture.tap)
            bindPreview(to: session)
            if intent != .dictate && settings.asrProvider != .gemini {
                pipeline.prewarmCleanupEndpoint(settings: settings)
            }
        } else {
            pipeline.prewarm(settings: settings)
        }
        recording = capture
        activeDictationToken = target.token
        phase = .startingMic
        onLivePreviewChanged?(intent.preparingMessage, true)
        onRecordingDurationChanged?(0)
    }

    public func noteCaptureStarted() {
        guard phase == .startingMic, var capture = recording else { return }
        stream?.previewStart = .now
        capture.micStartupMs = capture.tap.elapsedMilliseconds
        recording = capture
        phase = .recording
        if stream?.hasPreview != true {
            onLivePreviewChanged?(capture.target.intent.listeningMessage, true)
        }
        onRecordingDurationChanged?(0)
    }

    public func appendCapturedAudio(_ chunk: Data, rms: Float) {
        if phase == .startingMic { noteCaptureStarted() }
        guard phase == .recording else { return }
        guard pcmSpool.totalByteCount + chunk.count <= WAVEncoder.maxPCMBytes else {
            onRequestStopCapture?(false)
            return
        }
        let filtered = streamHighPass.process(chunk)
        pcmSpool.append(filtered)
        stream?.session.appendPCM(filtered)
        onAudioLevelChanged?(rms)
        onRecordingDurationChanged?(WAVEncoder.durationSeconds(pcmByteCount: pcmSpool.totalByteCount))
    }

    public func noteStopInitiated() {
        recording?.discarded = false
        if recording?.stopped == nil { recording?.stopped = .now }
    }

    public func discardRecording() {
        guard phase == .recording || phase == .startingMic else { return }
        recording?.discarded = true
        onRequestStopCapture?(true)
    }

    public func handleCaptureEnded(_ reason: CaptureEndKind) {
        guard let capture = recording else { return }
        recording = nil
        let autoSubmit = autoSubmitReturnOnCompletion
        autoSubmitReturnOnCompletion = false
        if capture.discarded {
            pcmSpool.discard()
            stopProcessing()
            phase = .idle
            onCompletion?(.cancelledToIdle)
            return
        }

        let request = DictationRequest(
            target: capture.target,
            audio: pcmSpool.finalizeMappedSnapshot(),
            autoSubmit: autoSubmit,
            stoppedAt: capture.stopped ?? .now,
            micStartupMs: capture.micStartupMs
        )
        switch reason {
        case .stoppedByUser:
            break
        case .interrupted(let detail):
            coordLog.warning("capture interrupted: \(detail, privacy: .public)")
            guard stream?.hasPreview == true || WAVEncoder.hasAudibleSpeech(request.audio.data, minDurationSeconds: 0.40) else {
                reject(request, message: VoketL10n.tr("coordinator.error.interrupted", detail))
                return
            }
        case .failed(let detail):
            coordLog.error("capture failed: \(detail, privacy: .public)")
            reject(request, message: VoketL10n.tr("coordinator.error.mic_start_failed", detail))
            return
        }
        startProcessing(request)
    }

    // MARK: - Cancellation and explicit retry

    public func cancelInFlightProcessing() {
        let cancelled = pending
        pending = nil
        stopProcessing()
        defer { cancelled?.audio.cleanup() }
        phase = .idle
        if let saved = cancelled?.save(in: failedVault, reason: VoketL10n.tr("coordinator.vault.paused_reason")) {
            let secs = max(1, Int(saved.audioSeconds.rounded()))
            showError(VoketL10n.tr("coordinator.status.paused_saved", secs))
        } else {
            onCompletion?(.cancelledToIdle)
        }
    }

    @discardableResult
    public func retrySavedRecording(
        fallbackSelectedText: String?,
        targetKeyboardTypeRawValue: Int?
    ) -> Bool {
        guard phase == .idle, let snapshot = failedVault.loadSnapshot() else { return false }
        let currentSelection = targetIdentityProvider?().selectedText
        let intent = DictationIntent.retry(
            snapshot.meta,
            hasSelection: fallbackSelectedText != nil,
            contextBeforeInput: textContextProvider?().documentContextBeforeInput
        )
        if intent == .dictate, [fallbackSelectedText, currentSelection].contains(where: {
            !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }) {
            showError(VoketL10n.tr("coordinator.status.retry_clear_selection"))
            // Consume the tap so the shared space/retry button does not insert a space.
            return true
        }
        clearPendingRawRestore()
        pendingBlockedRecoveryText = nil
        autoSubmitReturnOnCompletion = false
        let target = makeTarget(intent, keyboardType: targetKeyboardTypeRawValue)
        activeDictationToken = target.token
        startProcessing(DictationRequest(
            target: target,
            audio: MappedPCMSnapshot(data: snapshot.pcmData),
            autoSubmit: false,
            stoppedAt: .now,
            micStartupMs: nil
        ))
        return true
    }

    func revokeInsertion(for target: DictationTarget) {
        if activeDictationToken == target.token { activeDictationToken = nil }
    }

    private func makeTarget(_ intent: DictationIntent, keyboardType: Int?) -> DictationTarget {
        DictationTarget(
            intent: intent,
            keyboardType: keyboardType,
            documentID: targetIdentityProvider?().documentIdentifier
        )
    }

    // MARK: - One processing task per recording, including an optional HTTP fallback

    private func startProcessing(_ request: DictationRequest) {
        let audible = WAVEncoder.hasAudibleSpeech(request.audio.data)
        guard audible || stream?.hasPreview == true else {
            request.audio.cleanup()
            stopProcessing()
            phase = .idle
            onCompletion?(.statusNotice(
                message: VoketL10n.tr("coordinator.status.no_speech"), isError: false, autoDismissAfter: 2.2
            ))
            return
        }

        let session = stream?.session
        let settings = session == nil ? reloadActiveSettings() : activeSettings
        let skipStream = stream?.failed == true && audible
        pending = request
        processingTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                if let session, !skipStream,
                   let result = try await self.resolveStream(session, request: request, settings: settings) {
                    try Task.checkCancellation()
                    self.completeStream(result, request: request, settings: settings)
                } else {
                    try Task.checkCancellation()
                    let fallback = session != nil
                    if fallback { self.closeStream() }
                    let uploadSettings = fallback ? self.reloadActiveSettings() : settings
                    let outcome = try await self.upload(request, settings: uploadSettings, fallback: fallback)
                    try Task.checkCancellation()
                    self.finishProcessing()
                    self.deliver(outcome, for: request, settings: uploadSettings)
                }
            } catch {
                // User cancellation already detached this request. A late result
                // cannot release audio or reset the phase of a newer recording.
                guard !Task.isCancelled else { return }
                self.revokeInsertion(for: request.target)
                self.finishProcessing()
                if error is CancellationError {
                    self.onCompletion?(.cancelledToIdle)
                } else {
                    self.reportFailure(error, for: request)
                }
            }
        }
        phase = .processing
        if let stream, !stream.hasPreview && !skipStream {
            showFinalizingPreview(for: request.target.intent)
        }
    }

    private func completeStream(_ result: DictationRecord, request: DictationRequest, settings: VoketSettings) {
        // Sample while the recording is still mapped, before the keyboard can prewarm again.
        let telemetry = DictationTelemetry(
            micStartupMs: request.micStartupMs,
            firstPartialMs: stream?.firstPartialMs,
            postStopMs: result.outcome.totalMs
        )
        finishProcessing()
        deliver(result.outcome, for: request, settings: settings) { text in
            historyStore.append(result.historyEntry(text: text, settings: settings, telemetry: telemetry))
        }
    }

    private func upload(
        _ request: DictationRequest,
        settings: VoketSettings,
        fallback: Bool
    ) async throws -> DictationOutcome {
        guard settings.hasValidASREndpoint else {
            throw CloudDictationError.invalidEndpoint(settings.asrBaseURL.isEmpty ? "URL" : settings.asrBaseURL)
        }
        let key: String
        switch request.target.intent {
        case _ where fallback: key = "coordinator.preview.fallback_retrying"
        case .reviseLast: key = "coordinator.preview.revising_last"
        case .editSelection: key = "coordinator.preview.editing_selection"
        case .dictate:
            key = settings.pipelineMode == .directMultimodal ? "coordinator.preview.polishing" : "coordinator.preview.transcribing"
        }
        onLivePreviewChanged?(VoketL10n.tr(key), true)
        return try await pipeline.process(
            pcmData: request.audio.data,
            settings: settings,
            keys: configStore.resolvedAPIKeys(for: settings),
            selectedTextForEdit: request.target.intent.source,
            micStartupMs: request.micStartupMs,
            stopInitiatedAt: request.stoppedAt
        )
    }

    private func reportFailure(_ error: Error, for request: DictationRequest) {
        let detail = error.localizedDescription
        guard let meta = request.save(in: failedVault, reason: detail) else {
            showError(detail)
            return
        }
        let secs = max(1, Int(meta.audioSeconds.rounded()))
        showError(detail.isEmpty
            ? VoketL10n.tr("coordinator.status.failed_saved", secs)
            : VoketL10n.tr("coordinator.status.failed_saved_with_detail", secs, String(detail.prefix(24))))
    }

    private func reject(_ request: DictationRequest, message: String) {
        request.audio.cleanup()
        stopProcessing()
        phase = .idle
        showError(message)
    }

    private func showError(_ message: String) {
        onCompletion?(.statusNotice(message: message, isError: true, autoDismissAfter: nil))
    }

    private func stopProcessing() {
        processingTask?.cancel()
        activeDictationToken = nil
        recording = nil
        autoSubmitReturnOnCompletion = false
        finishProcessing(resetPhase: false)
    }

    private func finishProcessing(resetPhase: Bool = true) {
        processingTask = nil
        releasePendingAudio()
        closeStream()
        if resetPhase { phase = .idle }
    }

    private func releasePendingAudio() {
        pending?.audio.cleanup()
        pending = nil
    }

    private func closeStream() {
        let session = stream?.session
        stream = nil
        session?.cancel()
    }

    // MARK: - Stream callbacks

    private func bindPreview(to session: any RealtimeTranscribeSessionProtocol) {
        session.onDisplayTextChanged = { [weak self, weak session] text, _ in
            Task { @MainActor in
                guard let self, let session, self.stream?.session === session else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if self.stream?.notePreview(trimmed) == true {
                    self.onLivePreviewChanged?(trimmed, false)
                }
            }
        }
        session.onPreviewSegmentsChanged = { [weak self, weak session] segments in
            Task { @MainActor in
                guard let self, let session, self.stream?.session === session else { return }
                if self.stream?.notePreview(segments.combinedText) == true {
                    self.onLivePreviewSegmentsChanged?(segments)
                }
            }
        }
        session.onError = { [weak self, weak session] error in
            Task { @MainActor in
                guard let self, let session, self.stream?.session === session else { return }
                self.stream?.failed = true
                coordLog.error("live websocket error: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
