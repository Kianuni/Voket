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
    case insertedText(text: String, statusMessage: String, autoDismissAfter: TimeInterval)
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

    public private(set) var phase: KeyboardPhase = .loading {
        didSet {
            if oldValue != phase {
                onPhaseChanged?(phase)
            }
        }
    }
    public private(set) var activeSettings: VoketSettings
    public private(set) var lastUndoAction: KeyboardUndoAction?

    // Callbacks wired by VoketKeyboardViewController (or unit tests)
    public var onPhaseChanged: ((KeyboardPhase) -> Void)?
    public var onLivePreviewChanged: ((_ text: String, _ isPlaceholder: Bool) -> Void)?
    public var onRecordingDurationChanged: ((Double) -> Void)?
    public var onAudioLevelChanged: ((Float) -> Void)?
    public var onRequestStopCapture: ((_ immediate: Bool) -> Void)?
    public var onCompletion: ((CoordinatorCompletionEffect) -> Void)?
    public var insertionContextProvider: (() -> (hasWindow: Bool, isSecureTextEntry: Bool, currentKeyboardTypeRawValue: Int?))?

    // Active recording & streaming state (disk-spooled via PCMSpoolBuffer so heap PCM stays <= 16 KB)
    private let pcmSpool = PCMSpoolBuffer()
    private var inFlightSnapshotForCancelSave: MappedPCMSnapshot?
    private var inFlightEditSelectionForCancelSave: String?
    private var discardCurrentRecording = false
    public var pendingAutoStartAfterCaptureReady = false
    private var activeDictationToken: UUID?
    private var recordingTargetKeyboardTypeRawValue: Int?
    private var processingTask: Task<Void, Never>?
    private var liveSession: (any RealtimeTranscribeSessionProtocol)?
    private var liveSessionEncounteredError: Error?
    private var livePreviewText = ""
    private var activeSelectedTextForEdit: String?

    // Segmented latency telemetry timestamps
    private var tapBeganAt: ContinuousClock.Instant?
    private var micStartedAt: ContinuousClock.Instant?
    private var stopInitiatedAt: ContinuousClock.Instant?
    private var recordedMicStartupMs: Int?
    private var recordedFirstPartialMs: Int?

    // Standby pre-warmed WebSocket pool (0 ms handshake on tap, 75s idle auto-expiry)
    private var standbySession: (any RealtimeTranscribeSessionProtocol)?
    private var standbyFingerprint = ""
    private var standbyExpiryTimer: Timer?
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

        standbyExpiryTimer = Timer.scheduledTimer(withTimeInterval: standbyMaxAgeSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.tearDownStandbySession()
            }
        }
    }

    public func tearDownStandbySession() {
        standbyExpiryTimer?.invalidate()
        standbyExpiryTimer = nil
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

    // MARK: - Undo Tracking

    public func consumeUndo() -> KeyboardUndoAction? {
        let action = lastUndoAction
        lastUndoAction = nil
        return action
    }

    public func clearUndo() {
        lastUndoAction = nil
    }

    public func noteSingleBackspace() {
        if let action = lastUndoAction {
            lastUndoAction = action.decrementingAfterSingleBackspace()
        }
    }

    public func recordClearAllUndo(_ clearedText: String) {
        guard !clearedText.isEmpty else { return }
        lastUndoAction = .restoreCleared(text: clearedText)
    }

    // MARK: - Recording & Streaming Lifecycle

    public func prepareToStartRecording(
        selectedText: String?,
        targetKeyboardTypeRawValue: Int?
    ) throws {
        pendingAutoStartAfterCaptureReady = false
        pcmSpool.resetForNewRecording()
        discardCurrentRecording = false
        livePreviewText = ""
        activeSelectedTextForEdit = selectedText
        activeDictationToken = UUID()
        recordingTargetKeyboardTypeRawValue = targetKeyboardTypeRawValue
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
            sourceText: selectedText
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
            if selectedText != nil && settings.asrProvider != .gemini {
                pipeline.prewarmCleanupEndpoint(settings: settings)
            }
        } else {
            pipeline.prewarm(settings: settings)
        }

        phase = .startingMic
        onLivePreviewChanged?(selectedText != nil ? "说出修改指令…" : "正在聆听…", true)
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
            pcmSpool.discard()
            liveSession?.cancel()
            liveSession = nil
            livePreviewText = ""
            activeSelectedTextForEdit = nil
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
                    phase = .idle
                    onCompletion?(.statusNotice(message: "录音被中断（\(detail)）", isError: true, autoDismissAfter: nil))
                }
            case .failed(let detail):
                coordLog.error("capture failed during live stream: \(detail, privacy: .public)")
                captured.cleanup()
                activeLive.cancel()
                liveSession = nil
                activeSelectedTextForEdit = nil
                phase = .idle
                onCompletion?(.statusNotice(message: "麦克风启动失败：\(detail)", isError: true, autoDismissAfter: nil))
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
                phase = .idle
                onCompletion?(.statusNotice(message: "录音被中断（\(detail)）", isError: true, autoDismissAfter: nil))
            }
        case .failed(let detail):
            coordLog.error("capture failed: \(detail, privacy: .public)")
            captured.cleanup()
            activeSelectedTextForEdit = nil
            phase = .idle
            onCompletion?(.statusNotice(message: "麦克风启动失败：\(detail)", isError: true, autoDismissAfter: nil))
        }
    }

    public func cancelInFlightProcessing() {
        let pendingSnapshot = inFlightSnapshotForCancelSave
        let pendingEdit = inFlightEditSelectionForCancelSave
        inFlightSnapshotForCancelSave = nil
        inFlightEditSelectionForCancelSave = nil

        processingTask?.cancel()
        processingTask = nil
        liveSession?.cancel()
        liveSession = nil
        livePreviewText = ""
        activeSelectedTextForEdit = nil
        activeDictationToken = nil
        recordingTargetKeyboardTypeRawValue = nil
        phase = .idle

        defer { pendingSnapshot?.cleanup() }
        if let pendingSnapshot,
           let meta = failedVault.save(pcmData: pendingSnapshot.data, selectedTextForEdit: pendingEdit, errorSummary: "用户手动暂停") {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            onCompletion?(.statusNotice(message: "↻ 已暂停（\(secs)s 录音已保留）· 点此重试", isError: true, autoDismissAfter: nil))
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
        tapBeganAt = nil
        micStartedAt = nil
        recordedMicStartupMs = nil
        recordedFirstPartialMs = nil
        stopInitiatedAt = .now
        recordingTargetKeyboardTypeRawValue = targetKeyboardTypeRawValue
        let editSelection = snapshot.meta.selectedTextForEdit ?? fallbackSelectedText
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
            standbyExpiryTimer?.invalidate()
            standbyExpiryTimer = nil
            return warm
        }
        tearDownStandbySession()
        return try realtimeSessionFactory(
            settings,
            apiKey,
            trimmedSource.isEmpty ? nil : trimmedSource
        )
    }

    private func canInsertResult(for sessionToken: UUID) -> (allowed: Bool, hasWindow: Bool) {
        let ctx = insertionContextProvider?() ?? (hasWindow: true, isSecureTextEntry: false, currentKeyboardTypeRawValue: recordingTargetKeyboardTypeRawValue)
        let allowed = InsertionSafetyPolicy.canInsert(
            hasWindow: ctx.hasWindow,
            activeToken: activeDictationToken,
            expectedToken: sessionToken,
            isSecureTextEntry: ctx.isSecureTextEntry,
            expectedKeyboardTypeRawValue: recordingTargetKeyboardTypeRawValue,
            currentKeyboardTypeRawValue: ctx.currentKeyboardTypeRawValue
        )
        return (allowed, ctx.hasWindow)
    }

    private func submitPCM(_ captured: MappedPCMSnapshot, explicitEditSelection: String? = nil, isAutoFallback: Bool = false) {
        let editSelection = explicitEditSelection ?? activeSelectedTextForEdit
        activeSelectedTextForEdit = nil

        guard WAVEncoder.hasAudibleSpeech(captured.data) else {
            captured.cleanup()
            phase = .idle
            onCompletion?(.statusNotice(message: "未检测到人声", isError: false, autoDismissAfter: 2.2))
            return
        }

        let settings = reloadActiveSettings()
        let keys = configStore.resolvedAPIKeys(for: settings)

        inFlightSnapshotForCancelSave = captured
        inFlightEditSelectionForCancelSave = editSelection
        phase = .processing

        if isAutoFallback {
            onLivePreviewChanged?("网络重连补发中…", true)
        } else if editSelection != nil {
            onLivePreviewChanged?("正在改写选中文本…", true)
        } else {
            onLivePreviewChanged?(settings.pipelineMode == .directMultimodal ? "整理中…" : "识别中…", true)
        }

        let sessionToken = activeDictationToken ?? UUID()
        activeDictationToken = sessionToken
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
                captured.cleanup()
                self.completeUnaryOutcome(
                    outcome,
                    settings: settings,
                    wasEdit: editSelection != nil,
                    sessionToken: sessionToken,
                    releaseInstant: releaseInstant
                )
            } catch is CancellationError {
                if self.inFlightSnapshotForCancelSave != nil {
                    self.inFlightSnapshotForCancelSave = nil
                    captured.cleanup()
                }
                self.inFlightEditSelectionForCancelSave = nil
                self.phase = .idle
                self.onCompletion?(.cancelledToIdle)
            } catch {
                guard !Task.isCancelled else { return }
                self.inFlightSnapshotForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.stashFailedRecordingAndNotify(
                    pcm: captured.data,
                    editSelection: editSelection,
                    errorMessage: error.localizedDescription
                )
                captured.cleanup()
            }
        }
    }

    private func completeUnaryOutcome(
        _ outcome: DictationOutcome,
        settings: VoketSettings,
        wasEdit: Bool,
        sessionToken: UUID,
        releaseInstant: ContinuousClock.Instant
    ) {
        phase = .idle
        failedVault.clear()
        livePreviewText = ""
        let safety = canInsertResult(for: sessionToken)
        activeDictationToken = nil
        recordingTargetKeyboardTypeRawValue = nil

        let text = outcome.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            onCompletion?(.statusNotice(message: "未识别到有效文字", isError: false, autoDismissAfter: 2.2))
            return
        }

        guard safety.allowed else {
            onCompletion?(.blockedByTargetSwitch(showNoticeIfVisible: safety.hasWindow))
            return
        }

        let insertion = Self.applyTrailingLatinSpaceIfNeeded(text, wasEdit: wasEdit, settings: settings)
        lastUndoAction = .deleteInserted(count: insertion.count)

        let postStopSec = Double(GeminiLiveTranscribeSession.elapsedMs(since: releaseInstant)) / 1000.0
        let tokSuffix = outcome.usage.map { $0.totalTokens > 0 ? " · \($0.totalTokens) tok" : "" } ?? ""
        let verb = wasEdit ? "已改写" : "已完成"
        onCompletion?(
            .insertedText(
                text: insertion,
                statusMessage: String(format: "%@ · %.2fs%@", verb, postStopSec, tokSuffix),
                autoDismissAfter: 2.8
            )
        )
    }

    private func finalizeLiveSession(_ live: any RealtimeTranscribeSessionProtocol, captured: MappedPCMSnapshot) {
        let settings = activeSettings
        let editSelection = activeSelectedTextForEdit
        let wasEdit = (editSelection != nil)
        let sessionToken = activeDictationToken ?? UUID()
        activeDictationToken = sessionToken
        activeSelectedTextForEdit = nil
        let audioSeconds = WAVEncoder.durationSeconds(pcmByteCount: captured.data.count)
        let priorSocketError = liveSessionEncounteredError
        liveSessionEncounteredError = nil
        let releaseInstant = stopInitiatedAt ?? .now
        let capturedMicMs = recordedMicStartupMs

        guard !livePreviewText.isEmpty || WAVEncoder.hasAudibleSpeech(captured.data) else {
            captured.cleanup()
            live.cancel()
            liveSession = nil
            phase = .idle
            onCompletion?(.statusNotice(message: "未检测到人声", isError: false, autoDismissAfter: 2.2))
            return
        }

        if priorSocketError != nil, WAVEncoder.hasAudibleSpeech(captured.data) {
            live.cancel()
            liveSession = nil
            livePreviewText = ""
            submitPCM(captured, explicitEditSelection: editSelection, isAutoFallback: true)
            return
        }

        inFlightSnapshotForCancelSave = captured
        inFlightEditSelectionForCancelSave = editSelection
        phase = .processing
        if livePreviewText.isEmpty {
            onLivePreviewChanged?(wasEdit ? "正在完成改写…" : "定稿中…", true)
        }

        let keys = configStore.resolvedAPIKeys(for: settings)

        processingTask?.cancel()
        processingTask = Task { [weak self] in
            guard let self else {
                captured.cleanup()
                return
            }
            let result: LiveTranscribeResult
            do {
                result = try await live.finishAudioAndAwaitFinal(timeoutSeconds: 3.2)
            } catch is CancellationError {
                self.liveSession = nil
                if self.inFlightSnapshotForCancelSave != nil {
                    self.inFlightSnapshotForCancelSave = nil
                    captured.cleanup()
                }
                self.inFlightEditSelectionForCancelSave = nil
                self.phase = .idle
                self.livePreviewText = ""
                self.onCompletion?(.cancelledToIdle)
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.liveSession = nil
                self.inFlightSnapshotForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.livePreviewText = ""
                if WAVEncoder.hasAudibleSpeech(captured.data) {
                    self.submitPCM(captured, explicitEditSelection: editSelection, isAutoFallback: true)
                } else {
                    captured.cleanup()
                    self.phase = .idle
                    self.onCompletion?(.statusNotice(message: error.localizedDescription, isError: true, autoDismissAfter: nil))
                }
                return
            }

            guard !Task.isCancelled else { return }

            let fallbackPreview = self.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCommandText = result.finalText.isEmpty ? fallbackPreview : result.finalText

            var resolvedText = rawCommandText
            var editMs = 0
            var editUsage: TokenUsage? = nil
            var totalUsage = result.usage

            if let selectedForEdit = editSelection,
               !selectedForEdit.isEmpty,
               settings.asrProvider != .gemini,
               !rawCommandText.isEmpty {
                self.onLivePreviewChanged?("正在按指令改写…", true)
                let editStart = ContinuousClock.now
                do {
                    let edited = try await self.pipeline.applySpeakToEdit(
                        commandText: rawCommandText,
                        selectedText: selectedForEdit,
                        settings: settings,
                        keys: keys
                    )
                    guard !Task.isCancelled else { return }
                    editMs = GeminiLiveTranscribeSession.elapsedMs(since: editStart)
                    let cleaned = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        resolvedText = cleaned
                    }
                    editUsage = edited.usage
                    totalUsage = TokenUsage.combine(result.usage, edited.usage)
                } catch is CancellationError {
                    self.liveSession = nil
                    if self.inFlightSnapshotForCancelSave != nil {
                        self.inFlightSnapshotForCancelSave = nil
                        captured.cleanup()
                    }
                    self.inFlightEditSelectionForCancelSave = nil
                    self.phase = .idle
                    self.livePreviewText = ""
                    self.onCompletion?(.cancelledToIdle)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let failedEditMs = GeminiLiveTranscribeSession.elapsedMs(since: editStart)
                    self.liveSession = nil
                    self.inFlightSnapshotForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.livePreviewText = ""
                    self.historyStore.append(
                        DictationHistoryEntry(
                            providerSummary: settings.shortStatusBadge,
                            audioSeconds: audioSeconds,
                            asrMs: result.postStopMs,
                            cleanupMs: failedEditMs,
                            totalMs: result.postStopMs + failedEditMs,
                            rawTranscript: rawCommandText,
                            finalText: "",
                            errorMessage: error.localizedDescription
                        )
                    )
                    self.stashFailedRecordingAndNotify(
                        pcm: captured.data,
                        editSelection: editSelection,
                        errorMessage: error.localizedDescription
                    )
                    captured.cleanup()
                    return
                }
            }

            let truePostStopMs = GeminiLiveTranscribeSession.elapsedMs(since: releaseInstant)
            let capturedFirstPartialMs = self.recordedFirstPartialMs
            // Sample physical memory right at peak finalize BEFORE releasing the spool file or spawning the next standby socket
            let peakSessionMemoryMB = ProcessMemorySampler.currentPhysicalFootprintMB()

            self.liveSession = nil
            self.inFlightSnapshotForCancelSave = nil
            self.inFlightEditSelectionForCancelSave = nil
            captured.cleanup()
            self.phase = .idle
            self.failedVault.clear()
            self.livePreviewText = ""

            let finalText = Self.applyTrailingLatinSpaceIfNeeded(resolvedText, wasEdit: wasEdit, settings: settings)
            let safety = self.canInsertResult(for: sessionToken)
            self.activeDictationToken = nil
            self.recordingTargetKeyboardTypeRawValue = nil

            let liveCost = ModelPricingEstimator.estimate(
                asrProvider: settings.asrProvider,
                asrBaseURL: settings.asrBaseURL,
                asrModel: settings.asrModel,
                audioSeconds: audioSeconds,
                asrUsage: result.usage,
                outputCharCount: finalText.count,
                cleanupProvider: editUsage != nil ? settings.effectiveCleanupProvider : nil,
                cleanupBaseURL: editUsage != nil ? settings.effectiveCleanupBaseURL : nil,
                cleanupModel: editUsage != nil ? CloudDictationPipeline.resolvedSpeakToEditModel(for: settings) : nil,
                cleanupUsage: editUsage
            )

            let telemetry = DictationTelemetry(
                micStartupMs: capturedMicMs,
                firstPartialMs: capturedFirstPartialMs,
                postStopMs: truePostStopMs,
                residentMemoryMB: peakSessionMemoryMB
            )

            self.historyStore.append(
                DictationHistoryEntry(
                    providerSummary: settings.shortStatusBadge,
                    audioSeconds: audioSeconds,
                    asrMs: result.postStopMs,
                    cleanupMs: editMs,
                    totalMs: truePostStopMs,
                    rawTranscript: rawCommandText,
                    finalText: finalText,
                    usage: totalUsage,
                    cost: liveCost,
                    telemetry: telemetry
                )
            )

            if !safety.allowed {
                self.onCompletion?(.blockedByTargetSwitch(showNoticeIfVisible: safety.hasWindow && !finalText.isEmpty))
            } else if finalText.isEmpty {
                if wasEdit {
                    self.lastUndoAction = nil
                    self.onCompletion?(.deletedSelection(statusMessage: "已清除选中文本", autoDismissAfter: 2.4))
                } else {
                    self.onCompletion?(.statusNotice(message: "未识别到有效文字", isError: false, autoDismissAfter: 2.2))
                }
            } else {
                self.lastUndoAction = .deleteInserted(count: finalText.count)
                let waitSec = Double(truePostStopMs) / 1000.0
                let tokSuffix = totalUsage.map { $0.totalTokens > 0 ? " · \($0.totalTokens) tok" : "" } ?? ""
                let verb = wasEdit ? "已改写" : "已完成"
                self.onCompletion?(
                    .insertedText(
                        text: finalText,
                        statusMessage: String(format: "%@ · %.2fs%@", verb, waitSec, tokSuffix),
                        autoDismissAfter: 2.8
                    )
                )
            }
        }
    }

    private func stashFailedRecordingAndNotify(pcm: Data, editSelection: String?, errorMessage: String) {
        phase = .idle
        if let meta = failedVault.save(pcmData: pcm, selectedTextForEdit: editSelection, errorSummary: errorMessage) {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            let conciseErr = String(errorMessage.prefix(24))
            let detail = conciseErr.isEmpty ? "" : "（\(conciseErr)）"
            onCompletion?(.statusNotice(message: "↻ \(secs)s 已保留\(detail) · 点此重试", isError: true, autoDismissAfter: nil))
        } else {
            onCompletion?(.statusNotice(message: errorMessage, isError: true, autoDismissAfter: nil))
        }
    }

    private static func applyTrailingLatinSpaceIfNeeded(
        _ text: String,
        wasEdit: Bool,
        settings: VoketSettings
    ) -> String {
        guard !text.isEmpty,
              !wasEdit,
              settings.appendTrailingSpaceForLatin,
              let lastScalar = text.unicodeScalars.last,
              lastScalar.isASCII,
              CharacterSet.alphanumerics.contains(lastScalar)
        else {
            return text
        }
        return text + " "
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
