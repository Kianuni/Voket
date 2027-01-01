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

/// Pure, zero-UIKit keyboard dictation coordinator managing standby WebSocket prewarming, live streaming,
/// Speak-to-Edit rewrite, fallback M4A/WAV retry, anti-misinsertion guards, undo state, and segmented latency telemetry.
@MainActor
public final class KeyboardDictationCoordinator {
    public typealias RealtimeSessionFactory = (VoketSettings, String, String?) throws -> (any RealtimeTranscribeSessionProtocol)?

    public let configStore: VoketConfigStore
    public let historyStore: DictationHistoryStore
    public let failedVault: FailedDictationVault
    public let pipeline: CloudDictationPipeline
    private let realtimeSessionFactory: RealtimeSessionFactory

    public internal(set) var phase: KeyboardPhase = .loading {
        didSet {
            if oldValue != phase {
                onPhaseChanged?(phase)
            }
        }
    }
    public internal(set) var activeSettings: VoketSettings
    public internal(set) var lastUndoAction: KeyboardUndoAction?
    public internal(set) var lastUndoVerification: KeyboardUndoVerification?
    public internal(set) var lastInsertedUtterance: String?
    public internal(set) var activeTrailingReplaceTarget: String?
    public var autoSubmitReturnOnCompletion = false

    // Callbacks wired by VoketKeyboardViewController (or unit tests)
    public var onPhaseChanged: ((KeyboardPhase) -> Void)?
    public var onLivePreviewChanged: ((_ text: String, _ isPlaceholder: Bool) -> Void)?
    public var onRecordingDurationChanged: ((Double) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onRequestStopCapture: ((_ immediate: Bool) -> Void)?
    public var onCompletion: ((CoordinatorCompletionEffect) -> Void)?
    public var insertionContextProvider: (() -> (hasWindow: Bool, isSecureTextEntry: Bool, currentKeyboardTypeRawValue: Int?))?
    public var textContextProvider: (() -> (documentContextBeforeInput: String?, returnKeyTypeRawValue: Int?))?
    public var targetIdentityProvider: (() -> (documentIdentifier: UUID?, selectedText: String?))?

    // Active recording & streaming state (disk-spooled via PCMSpoolBuffer so heap PCM stays <= 16 KB)
    private let pcmSpool = PCMSpoolBuffer()
    var inFlightSnapshotForCancelSave: MappedPCMSnapshot?
    var inFlightEditSelectionForCancelSave: String?
    var inFlightTrailingTargetForCancelSave: String?
    private var discardCurrentRecording = false
    public var pendingAutoStartAfterCaptureReady = false
    var activeDictationToken: UUID?
    var recordingTargetKeyboardTypeRawValue: Int?
    var recordingDocumentIdentifier: UUID?
    var lastAppliedDocumentIdentifier: UUID?
    var processingTask: Task<Void, Never>?
    var liveSession: (any RealtimeTranscribeSessionProtocol)?
    var liveSessionEncounteredError: Error?
    var livePreviewText = ""
    var activeSelectedTextForEdit: String?

    // Segmented latency telemetry timestamps
    private var tapBeganAt: ContinuousClock.Instant?
    private var micStartedAt: ContinuousClock.Instant?
    var stopInitiatedAt: ContinuousClock.Instant?
    var recordedMicStartupMs: Int?
    var recordedFirstPartialMs: Int?

    // Standby pre-warmed WebSocket pool (0 ms handshake on tap, 75s idle auto-expiry)
    private var standbySession: (any RealtimeTranscribeSessionProtocol)?
    private var standbyFingerprint = ""
    private var standbyExpiryTask: Task<Void, Never>?
    private let standbyMaxAgeSeconds: Double = 75.0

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
        self.realtimeSessionFactory = realtimeSessionFactory ?? Self.defaultRealtimeSessionFactory
    }

    deinit {
        standbyExpiryTask?.cancel()
        standbySession?.cancel()
        processingTask?.cancel()
        liveSession?.cancel()
        inFlightSnapshotForCancelSave?.cleanup()
    }

    public static func defaultRealtimeSessionFactory(
        settings: VoketSettings,
        apiKey: String,
        sourceText: String?
    ) throws -> (any RealtimeTranscribeSessionProtocol)? {
        guard settings.pipelineMode == .realtimeStreaming else { return nil }
        switch settings.asrProvider {
        case .gemini:
            let live = GeminiLiveTranscribeSession()
            let model = settings.asrModel.isEmpty ? "gemini-transcribe-live-1" : settings.asrModel
            try live.start(
                baseURL: settings.asrBaseURL,
                model: model,
                apiKey: apiKey,
                smartMode: settings.enableLiveSmartMode,
                vocabulary: settings.parsedVocabulary,
                languageHint: settings.languageHint,
                sourceText: sourceText
            )
            return live

        case .dashscope:
            let live = DashScopeLiveTranscribeSession()
            let lowerModel = settings.asrModel.lowercased()
            let model = (lowerModel.contains("streaming") || lowerModel.contains("realtime"))
                ? settings.asrModel
                : "qwen-audio-4-asr-streaming"
            try live.start(
                baseURL: settings.asrBaseURL,
                model: model,
                apiKey: apiKey,
                smartMode: settings.enableLiveSmartMode,
                vocabulary: settings.parsedVocabulary,
                languageHint: settings.languageHint
            )
            return live

        case .openAICompatible:
            return nil
        }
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

        let fp = StandbyPrewarmPolicy.fingerprint(for: settings, apiKey: keys.asrKey)
        if let existing = standbySession {
            let age = Self.durationSeconds(existing.createdAt.duration(to: .now))
            if StandbyPrewarmPolicy.canReuseStandby(
                provider: settings.asrProvider,
                selectedSourceText: nil,
                standbyFingerprint: standbyFingerprint,
                currentFingerprint: fp,
                isSessionUsable: existing.isUsableForPrewarm,
                ageSeconds: age,
                maxAgeSeconds: standbyMaxAgeSeconds
            ) {
                return
            }
        }

        tearDownStandbySession()
        guard let warmed = try? realtimeSessionFactory(settings, keys.asrKey, nil) else {
            return
        }
        standbySession = warmed
        standbyFingerprint = fp

        let expirySeconds = standbyMaxAgeSeconds
        standbyExpiryTask = Task<Void, Never> { [weak self] in
            try? await Task.sleep(for: .seconds(expirySeconds))
            guard !Task.isCancelled else { return }
            self?.tearDownStandbySession()
        }
    }

    public func tearDownStandbySession() {
        standbyExpiryTask?.cancel()
        standbyExpiryTask = nil
        standbySession?.cancel()
        standbySession = nil
        standbyFingerprint = ""
    }

    public func handleViewWillDisappear(isCapturing: Bool) {
        activeDictationToken = nil
        pendingAutoStartAfterCaptureReady = false
        tearDownStandbySession()
        if isCapturing {
            discardCurrentRecording = true
        }
    }

    public func handleMemoryWarning() {
        inFlightSnapshotForCancelSave?.cleanup()
        inFlightSnapshotForCancelSave = nil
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

    // MARK: - Undo & Last-Utterance Revision Tracking

    public func consumeUndo() -> KeyboardUndoAction? {
        let action = lastUndoAction
        lastUndoAction = nil
        lastUndoVerification = nil
        lastInsertedUtterance = nil
        return action
    }

    public func canExecuteUndo(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> Bool {
        guard let action = lastUndoAction else { return false }
        let cmd = UndoExecutionPolicy.evaluate(
            action: action,
            verification: lastUndoVerification,
            documentContextBeforeInput: documentContextBeforeInput,
            selectedText: selectedText,
            currentDocumentIdentifier: currentDocumentIdentifier
        )
        return cmd != .contextMismatch
    }

    public func consumeVerifiedUndo(
        documentContextBeforeInput: String?,
        selectedText: String?,
        currentDocumentIdentifier: UUID?
    ) -> VerifiedUndoCommand? {
        guard let action = lastUndoAction else { return nil }
        let command = UndoExecutionPolicy.evaluate(
            action: action,
            verification: lastUndoVerification,
            documentContextBeforeInput: documentContextBeforeInput,
            selectedText: selectedText,
            currentDocumentIdentifier: currentDocumentIdentifier
        )
        lastUndoAction = nil
        lastUndoVerification = nil
        lastInsertedUtterance = nil
        return command
    }

    public func clearUndo() {
        lastUndoAction = nil
        lastUndoVerification = nil
        lastInsertedUtterance = nil
    }

    public func noteSingleBackspace() {
        lastInsertedUtterance = nil
        if let action = lastUndoAction {
            let nextAction = action.decrementingAfterSingleBackspace()
            lastUndoAction = nextAction
            lastUndoVerification = nextAction == nil ? nil : lastUndoVerification?.decrementingAfterSingleBackspace()
        }
    }

    public func recordClearAllUndo(_ clearedText: String, documentIdentifier: UUID? = nil) {
        lastInsertedUtterance = nil
        guard !clearedText.isEmpty else { return }
        lastUndoAction = .restoreCleared(text: clearedText)
        lastUndoVerification = KeyboardUndoVerification(
            expectedInsertedText: nil,
            restorePreviousText: nil,
            documentIdentifier: documentIdentifier ?? targetIdentityProvider?().documentIdentifier
        )
    }

    public func resolvableLastUtteranceForRevision(
        documentContextBeforeInput: String?,
        hasSelection: Bool
    ) -> String? {
        LastUtteranceRevisionPolicy.resolvableTarget(
            lastInsertedUtterance: lastInsertedUtterance,
            documentContextBeforeInput: documentContextBeforeInput,
            hasSelection: hasSelection
        )
    }

    public func recordTrailingReplacementApplied(newText: String, replacedSuffix: String, documentIdentifier: UUID? = nil) {
        let docID = documentIdentifier ?? lastAppliedDocumentIdentifier ?? targetIdentityProvider?().documentIdentifier
        if !newText.isEmpty {
            lastInsertedUtterance = newText
            lastUndoAction = .deleteInserted(count: newText.count)
            lastUndoVerification = KeyboardUndoVerification(
                expectedInsertedText: newText,
                restorePreviousText: replacedSuffix,
                documentIdentifier: docID
            )
        } else {
            lastInsertedUtterance = nil
            lastUndoAction = .restoreCleared(text: replacedSuffix)
            lastUndoVerification = KeyboardUndoVerification(
                expectedInsertedText: nil,
                restorePreviousText: nil,
                documentIdentifier: docID
            )
        }
    }

    // MARK: - Recording & Streaming Lifecycle

    public func prepareToStartRecording(
        selectedText: String?,
        targetKeyboardTypeRawValue: Int?,
        trailingReplaceTarget: String? = nil
    ) throws {
        pendingAutoStartAfterCaptureReady = false
        processingTask?.cancel()
        processingTask = nil
        inFlightSnapshotForCancelSave?.cleanup()
        inFlightSnapshotForCancelSave = nil
        inFlightEditSelectionForCancelSave = nil
        inFlightTrailingTargetForCancelSave = nil
        pcmSpool.resetForNewRecording()
        discardCurrentRecording = false
        autoSubmitReturnOnCompletion = false
        livePreviewText = ""
        let trimmedTrailing = trailingReplaceTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        activeTrailingReplaceTarget = trimmedTrailing.isEmpty ? nil : trailingReplaceTarget
        let effectiveEditSource = activeTrailingReplaceTarget ?? selectedText
        activeSelectedTextForEdit = effectiveEditSource
        activeDictationToken = UUID()
        recordingTargetKeyboardTypeRawValue = targetKeyboardTypeRawValue
        recordingDocumentIdentifier = targetIdentityProvider?().documentIdentifier
        liveSessionEncounteredError = nil
        liveSession?.cancel()
        liveSession = nil

        tapBeganAt = .now
        micStartedAt = nil
        stopInitiatedAt = nil
        recordedMicStartupMs = nil
        recordedFirstPartialMs = nil

        let settings = reloadActiveSettings()
        let keys = configStore.resolvedAPIKeys(for: settings)

        if let realtime = try takeOrCreateRealtimeSession(
            settings: settings,
            apiKey: keys.asrKey,
            sourceText: effectiveEditSource
        ) {
            realtime.onDisplayTextChanged = { [weak self] text, _ in
                Task { @MainActor in
                    guard let self, self.liveSession != nil else { return }
                    self.handleRealtimePartialText(text)
                }
            }
            realtime.onError = { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    self.liveSessionEncounteredError = error
                    coordLog.error("live websocket error: \(error.localizedDescription, privacy: .public)")
                }
            }
            liveSession = realtime
            if effectiveEditSource != nil && settings.asrProvider != .gemini {
                pipeline.prewarmCleanupEndpoint(settings: settings)
            }
        } else {
            pipeline.prewarm(settings: settings)
        }

        phase = .startingMic
        let preparingPlaceholder: String
        if activeTrailingReplaceTarget != nil {
            preparingPlaceholder = VoketL10n.tr("coordinator.preview.preparing_revise_last")
        } else if selectedText != nil {
            preparingPlaceholder = VoketL10n.tr("coordinator.preview.preparing_edit")
        } else {
            preparingPlaceholder = VoketL10n.tr("coordinator.preview.preparing")
        }
        onLivePreviewChanged?(preparingPlaceholder, true)
        onRecordingDurationChanged?(0)
    }

    public func noteCaptureStarted() {
        guard phase == .startingMic else { return }
        let now = ContinuousClock.now
        micStartedAt = now
        if let tapStart = tapBeganAt {
            recordedMicStartupMs = GeminiLiveTranscribeSession.elapsedMs(since: tapStart)
        }
        phase = .recording
        if livePreviewText.isEmpty {
            let listeningPlaceholder: String
            if activeTrailingReplaceTarget != nil {
                listeningPlaceholder = VoketL10n.tr("coordinator.preview.listening_revise_last")
            } else if activeSelectedTextForEdit != nil {
                listeningPlaceholder = VoketL10n.tr("coordinator.preview.listening_edit")
            } else {
                listeningPlaceholder = VoketL10n.tr("coordinator.preview.listening")
            }
            onLivePreviewChanged?(listeningPlaceholder, true)
        }
        onRecordingDurationChanged?(0)
    }

    public func appendCapturedAudio(_ chunk: Data, rms: Float) {
        guard phase == .recording || phase == .startingMic else { return }
        if phase == .startingMic {
            noteCaptureStarted()
        }

        if pcmSpool.totalByteCount + chunk.count <= WAVEncoder.maxPCMBytes {
            pcmSpool.append(chunk)
        } else {
            onRequestStopCapture?(false)
            return
        }

        liveSession?.appendPCM(chunk)
        onAudioLevelChanged?(rms)
        onRecordingDurationChanged?(WAVEncoder.durationSeconds(pcmByteCount: pcmSpool.totalByteCount))
    }

    public func noteStopInitiated() {
        discardCurrentRecording = false
        if stopInitiatedAt == nil {
            stopInitiatedAt = .now
        }
    }

    public func discardRecording() {
        guard phase == .recording || phase == .startingMic else { return }
        discardCurrentRecording = true
        onRequestStopCapture?(true)
    }

    public func handleCaptureEnded(_ reason: CaptureEndKind) {
        if discardCurrentRecording {
            discardCurrentRecording = false
            autoSubmitReturnOnCompletion = false
            pcmSpool.discard()
            liveSession?.cancel()
            liveSession = nil
            livePreviewText = ""
            activeSelectedTextForEdit = nil
            activeTrailingReplaceTarget = nil
            activeDictationToken = nil
            phase = .idle
            onCompletion?(.cancelledToIdle)
            return
        }

        let captured = pcmSpool.finalizeMappedSnapshot()

        if stopInitiatedAt == nil {
            stopInitiatedAt = .now
        }

        if let activeLive = liveSession {
            switch reason {
            case .stoppedByUser:
                finalizeLiveSession(activeLive, captured: captured)
            case .interrupted(let detail):
                coordLog.warning("capture interrupted during live stream: \(detail, privacy: .public)")
                if !livePreviewText.isEmpty || WAVEncoder.hasAudibleSpeech(captured.data, minDurationSeconds: 0.40) {
                    finalizeLiveSession(activeLive, captured: captured)
                } else {
                    captured.cleanup()
                    activeLive.cancel()
                    liveSession = nil
                    activeSelectedTextForEdit = nil
                    activeTrailingReplaceTarget = nil
                    autoSubmitReturnOnCompletion = false
                    phase = .idle
                    onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.error.interrupted", detail), isError: true, autoDismissAfter: nil))
                }
            case .failed(let detail):
                coordLog.error("capture failed during live stream: \(detail, privacy: .public)")
                captured.cleanup()
                activeLive.cancel()
                liveSession = nil
                activeSelectedTextForEdit = nil
                activeTrailingReplaceTarget = nil
                autoSubmitReturnOnCompletion = false
                phase = .idle
                onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.error.mic_start_failed", detail), isError: true, autoDismissAfter: nil))
            }
            return
        }

        switch reason {
        case .stoppedByUser:
            submitPCM(captured)
        case .interrupted(let detail):
            coordLog.warning("capture interrupted: \(detail, privacy: .public)")
            if WAVEncoder.hasAudibleSpeech(captured.data, minDurationSeconds: 0.40) {
                submitPCM(captured)
            } else {
                captured.cleanup()
                activeSelectedTextForEdit = nil
                activeTrailingReplaceTarget = nil
                autoSubmitReturnOnCompletion = false
                phase = .idle
                onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.error.interrupted", detail), isError: true, autoDismissAfter: nil))
            }
        case .failed(let detail):
            coordLog.error("capture failed: \(detail, privacy: .public)")
            captured.cleanup()
            activeSelectedTextForEdit = nil
            activeTrailingReplaceTarget = nil
            autoSubmitReturnOnCompletion = false
            phase = .idle
            onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.error.mic_start_failed", detail), isError: true, autoDismissAfter: nil))
        }
    }

    public func cancelInFlightProcessing() {
        let pendingSnapshot = inFlightSnapshotForCancelSave
        let pendingEdit = inFlightEditSelectionForCancelSave
        let pendingTrailing = inFlightTrailingTargetForCancelSave
        inFlightSnapshotForCancelSave = nil
        inFlightEditSelectionForCancelSave = nil
        inFlightTrailingTargetForCancelSave = nil

        processingTask?.cancel()
        processingTask = nil
        liveSession?.cancel()
        liveSession = nil
        livePreviewText = ""
        activeSelectedTextForEdit = nil
        activeTrailingReplaceTarget = nil
        autoSubmitReturnOnCompletion = false
        activeDictationToken = nil
        recordingTargetKeyboardTypeRawValue = nil
        recordingDocumentIdentifier = nil
        phase = .idle

        defer { pendingSnapshot?.cleanup() }
        if let pendingSnapshot,
           let meta = failedVault.save(
               pcmData: pendingSnapshot.data,
               selectedTextForEdit: pendingEdit,
               errorSummary: VoketL10n.tr("coordinator.vault.paused_reason"),
               isTrailingRevision: pendingTrailing != nil,
               expectedTrailingTarget: pendingTrailing
           ) {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.status.paused_saved", secs), isError: true, autoDismissAfter: nil))
        } else {
            onCompletion?(.cancelledToIdle)
        }
    }

    @discardableResult
    public func retrySavedRecording(
        fallbackSelectedText: String?,
        targetKeyboardTypeRawValue: Int?
    ) -> Bool {
        guard phase == .idle, let snapshot = failedVault.loadSnapshot() else {
            return false
        }
        let editSelection = snapshot.meta.selectedTextForEdit
        let exactTarget = snapshot.meta.expectedTrailingTarget ?? snapshot.meta.selectedTextForEdit
        let isPlainDictation = (editSelection == nil)
            && snapshot.meta.isTrailingRevision != true
            && (exactTarget?.isEmpty ?? true)
        let hasFallbackSelection = !(fallbackSelectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasLiveSelection = !(targetIdentityProvider?().selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if isPlainDictation && (hasFallbackSelection || hasLiveSelection) {
            onCompletion?(
                .statusNotice(
                    message: VoketL10n.tr("coordinator.status.retry_clear_selection"),
                    isError: true,
                    autoDismissAfter: nil
                )
            )
            return true
        }
        tapBeganAt = nil
        micStartedAt = nil
        recordedMicStartupMs = nil
        recordedFirstPartialMs = nil
        stopInitiatedAt = .now
        autoSubmitReturnOnCompletion = false
        activeDictationToken = UUID()
        recordingTargetKeyboardTypeRawValue = targetKeyboardTypeRawValue
        recordingDocumentIdentifier = targetIdentityProvider?().documentIdentifier
        if snapshot.meta.isTrailingRevision == true, let exactTarget, !exactTarget.isEmpty {
            activeTrailingReplaceTarget = exactTarget
        } else if let exactTarget,
                  !exactTarget.isEmpty,
                  fallbackSelectedText == nil,
                  textContextProvider?().documentContextBeforeInput?.hasSuffix(exactTarget) == true {
            activeTrailingReplaceTarget = exactTarget
        } else {
            activeTrailingReplaceTarget = nil
        }
        submitPCM(MappedPCMSnapshot(data: snapshot.pcmData), explicitEditSelection: editSelection)
        return true
    }

    // MARK: - Private Pipeline & Streaming Finalization

    private func handleRealtimePartialText(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        livePreviewText = trimmed
        guard !trimmed.isEmpty else { return }
        if recordedFirstPartialMs == nil {
            let ref = micStartedAt ?? tapBeganAt
            if let ref {
                recordedFirstPartialMs = GeminiLiveTranscribeSession.elapsedMs(since: ref)
            }
        }
        onLivePreviewChanged?(trimmed, false)
    }

    private func takeOrCreateRealtimeSession(
        settings: VoketSettings,
        apiKey: String,
        sourceText: String?
    ) throws -> (any RealtimeTranscribeSessionProtocol)? {
        let trimmedSource = sourceText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let warm = standbySession,
           StandbyPrewarmPolicy.canReuseStandby(
               provider: settings.asrProvider,
               selectedSourceText: trimmedSource,
               standbyFingerprint: standbyFingerprint,
               currentFingerprint: StandbyPrewarmPolicy.fingerprint(for: settings, apiKey: apiKey),
               isSessionUsable: warm.isUsableForPrewarm,
               ageSeconds: Self.durationSeconds(warm.createdAt.duration(to: .now)),
               maxAgeSeconds: standbyMaxAgeSeconds
           ) {
            standbySession = nil
            standbyFingerprint = ""
            standbyExpiryTask?.cancel()
            standbyExpiryTask = nil
            return warm
        }
        tearDownStandbySession()
        return try realtimeSessionFactory(
            settings,
            apiKey,
            trimmedSource.isEmpty ? nil : trimmedSource
        )
    }

    func canInsertResult(for sessionToken: UUID, expectedSelection: String? = nil) -> (allowed: Bool, hasWindow: Bool) {
        let ctx = insertionContextProvider?() ?? (hasWindow: true, isSecureTextEntry: false, currentKeyboardTypeRawValue: recordingTargetKeyboardTypeRawValue)
        let identity = targetIdentityProvider?()
        let allowed = InsertionSafetyPolicy.canInsert(
            hasWindow: ctx.hasWindow,
            activeToken: activeDictationToken,
            expectedToken: sessionToken,
            isSecureTextEntry: ctx.isSecureTextEntry,
            expectedKeyboardTypeRawValue: recordingTargetKeyboardTypeRawValue,
            currentKeyboardTypeRawValue: ctx.currentKeyboardTypeRawValue,
            expectedDocumentIdentifier: recordingDocumentIdentifier,
            currentDocumentIdentifier: identity?.documentIdentifier,
            expectedSelectedText: expectedSelection,
            currentSelectedText: identity?.selectedText,
            enforceSelectionMatch: targetIdentityProvider != nil
        )
        return (allowed, ctx.hasWindow)
    }

    func submitPCM(
        _ captured: MappedPCMSnapshot,
        explicitEditSelection: String? = nil,
        explicitTrailingReplaceTarget: String? = nil,
        isAutoFallback: Bool = false,
        inheritedSessionToken: UUID? = nil
    ) {
        let editSelection = explicitEditSelection ?? activeSelectedTextForEdit
        let trailingTarget = explicitTrailingReplaceTarget ?? activeTrailingReplaceTarget
        let autoSubmit = autoSubmitReturnOnCompletion
        activeSelectedTextForEdit = nil
        activeTrailingReplaceTarget = nil
        autoSubmitReturnOnCompletion = false

        guard WAVEncoder.hasAudibleSpeech(captured.data) else {
            captured.cleanup()
            phase = .idle
            onCompletion?(.statusNotice(message: VoketL10n.tr("coordinator.status.no_speech"), isError: false, autoDismissAfter: 2.2))
            return
        }

        let settings = reloadActiveSettings()
        guard settings.hasValidASREndpoint else {
            stashFailedRecordingAndNotify(
                pcm: captured.data,
                editSelection: editSelection,
                trailingTarget: trailingTarget,
                errorMessage: CloudDictationError.invalidEndpoint(settings.asrBaseURL.isEmpty ? "URL" : settings.asrBaseURL).localizedDescription
            )
            captured.cleanup()
            return
        }
        let keys = configStore.resolvedAPIKeys(for: settings)

        inFlightSnapshotForCancelSave = captured
        inFlightEditSelectionForCancelSave = editSelection
        inFlightTrailingTargetForCancelSave = trailingTarget
        phase = .processing

        if isAutoFallback {
            onLivePreviewChanged?(VoketL10n.tr("coordinator.preview.fallback_retrying"), true)
        } else if trailingTarget != nil {
            onLivePreviewChanged?(VoketL10n.tr("coordinator.preview.revising_last"), true)
        } else if editSelection != nil {
            onLivePreviewChanged?(VoketL10n.tr("coordinator.preview.editing_selection"), true)
        } else {
            onLivePreviewChanged?(
                VoketL10n.tr(settings.pipelineMode == .directMultimodal ? "coordinator.preview.polishing" : "coordinator.preview.transcribing"),
                true
            )
        }

        // Auto-fallback MUST NEVER resurrect or replace an invalidated `activeDictationToken`.
        let sessionToken: UUID
        if isAutoFallback {
            sessionToken = inheritedSessionToken ?? UUID()
        } else {
            sessionToken = activeDictationToken ?? UUID()
            activeDictationToken = sessionToken
        }
        let capturedMicMs = recordedMicStartupMs
        let releaseInstant = stopInitiatedAt ?? .now

        processingTask?.cancel()
        processingTask = Task { [weak self] in
            guard let self else {
                captured.cleanup()
                return
            }
            do {
                let outcome = try await self.pipeline.process(
                    pcmData: captured.data,
                    settings: settings,
                    keys: keys,
                    selectedTextForEdit: editSelection,
                    micStartupMs: capturedMicMs,
                    stopInitiatedAt: releaseInstant
                )
                guard !Task.isCancelled else { return }
                self.inFlightSnapshotForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.inFlightTrailingTargetForCancelSave = nil
                captured.cleanup()
                self.completeUnaryOutcome(
                    outcome,
                    settings: settings,
                    editSelection: editSelection,
                    trailingReplaceTarget: trailingTarget,
                    autoSubmitRequested: autoSubmit,
                    sessionToken: sessionToken,
                    releaseInstant: releaseInstant
                )
            } catch is CancellationError {
                if self.inFlightSnapshotForCancelSave != nil {
                    self.inFlightSnapshotForCancelSave = nil
                    captured.cleanup()
                }
                self.inFlightEditSelectionForCancelSave = nil
                self.inFlightTrailingTargetForCancelSave = nil
                self.phase = .idle
                self.onCompletion?(.cancelledToIdle)
            } catch {
                guard !Task.isCancelled else { return }
                self.inFlightSnapshotForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.inFlightTrailingTargetForCancelSave = nil
                self.stashFailedRecordingAndNotify(
                    pcm: captured.data,
                    editSelection: editSelection,
                    trailingTarget: trailingTarget,
                    errorMessage: error.localizedDescription
                )
                captured.cleanup()
            }
        }
    }

    private func completeUnaryOutcome(
        _ outcome: DictationOutcome,
        settings: VoketSettings,
        editSelection: String?,
        trailingReplaceTarget: String?,
        autoSubmitRequested: Bool,
        sessionToken: UUID,
        releaseInstant: ContinuousClock.Instant
    ) {
        let wasEdit = (editSelection != nil)
        phase = .idle
        failedVault.clear()
        livePreviewText = ""
        let expectedSel = (trailingReplaceTarget == nil) ? editSelection : nil
        let safety = canInsertResult(for: sessionToken, expectedSelection: expectedSel)
        let targetKeyboardType = recordingTargetKeyboardTypeRawValue
        let appliedDocID = recordingDocumentIdentifier
        if activeDictationToken == sessionToken {
            activeDictationToken = nil
            recordingTargetKeyboardTypeRawValue = nil
            recordingDocumentIdentifier = nil
        }

        let textCtx = textContextProvider?()
        let rawText = outcome.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalText = formatResolvedOutput(
            rawText,
            wasEdit: wasEdit,
            trailingTarget: trailingReplaceTarget,
            settings: settings,
            documentContextBeforeInput: textCtx?.documentContextBeforeInput,
            targetKeyboardType: targetKeyboardType,
            returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue
        )
        let postStopSec = Double(GeminiLiveTranscribeSession.elapsedMs(since: releaseInstant)) / 1000.0
        deliverResolvedOutput(
            finalText: finalText,
            wasEdit: wasEdit,
            replacedSelectionText: expectedSel,
            trailingTarget: trailingReplaceTarget,
            appliedDocumentIdentifier: appliedDocID,
            autoSubmitRequested: autoSubmitRequested,
            returnKeyTypeRawValue: textCtx?.returnKeyTypeRawValue,
            safety: safety,
            waitSec: postStopSec,
            usage: outcome.usage
        )
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
