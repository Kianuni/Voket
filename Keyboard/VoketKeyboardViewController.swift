import AVFoundation
import OSLog
import UIKit

private let kbLog = Logger(subsystem: "dev.voket.Voket.Keyboard", category: "dictation")

@objc(VoketKeyboardViewController)
final class VoketKeyboardViewController: UIInputViewController, UIGestureRecognizerDelegate {
    private enum KeyboardState: Equatable {
        case loading
        case idle
        case startingMic
        case recording
        case processing
    }

    private let capture = WebAudioCapture()
    private let configStore = VoketConfigStore.shared
    private let historyStore = DictationHistoryStore.shared
    private let failedVault = FailedDictationVault.shared
    private let pipeline = CloudDictationPipeline()

    private var state: KeyboardState = .loading
    private var activeSettings: VoketSettings = .defaultSettings()

    // Recording, streaming, anti-misinsertion guard & zero-loss retry state
    private var pcmBuffer = Data()
    private var inFlightPCMForCancelSave: Data?
    private var inFlightEditSelectionForCancelSave: String?
    private var discardCurrentRecording = false
    private var pendingAutoStartAfterCaptureReady = false
    private var activeDictationToken: UUID?
    private var recordingTargetKeyboardType: UIKeyboardType?
    private var processingTask: Task<Void, Never>?
    private var liveSession: (any RealtimeTranscribeSessionProtocol)?
    private var liveSessionEncounteredError: Error?
    private var livePreviewText = ""
    private var activeSelectedTextForEdit: String?

    // Standby pre-warmed WebSocket pool (0 ms handshake on tap, 75s idle auto-expiry)
    private var standbySession: (any RealtimeTranscribeSessionProtocol)?
    private var standbyFingerprint = ""
    private var standbyExpiryTimer: Timer?
    private let standbyMaxAgeSeconds: Double = 75.0

    // Tap-to-toggle + press-and-hold gesture tracking
    private var pressBeganAt: Date?
    private var stopOnRelease = false
    private let holdThresholdSeconds: TimeInterval = 0.35

    private enum UndoAction {
        case deleteInserted(count: Int)
        case restoreCleared(text: String)
    }

    // Undo & two-stage backspace (0.36s char repeat -> 1.0s clear all before cursor with undo recovery)
    private var lastUndoAction: UndoAction?
    private var backspaceDelayTimer: Timer?
    private var backspaceRepeatTimer: Timer?
    private var backspaceClearAllTimer: Timer?
    private var backspaceDeletedPieces: [String] = []

    // Haptics
    private let impactLight = UIImpactFeedbackGenerator(style: .light)
    private let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - Restrained Monochrome & Frosted Glass UI Elements

    // Top bar (quiet brand mark + 3-segment mode capsule + 32pt dismiss circle)
    private let brandStack = UIStackView()
    private let brandGlyphView = VoketBrandBadgeView()
    private let brandTitleLabel = UILabel()
    private let globeTopButton = UIButton(type: .custom)
    private let modePill = VoketModePill()
    private let dismissButton = UIButton(type: .custom)

    // Upper compact stage: in-place morph between [Brand / Status / Error Banner + Mode + Dismiss] and [Frosted Live Preview Card]
    private let topCaptionLabel = UILabel()
    private var captionTrailingToModePill: NSLayoutConstraint?
    private var captionTrailingToDismiss: NSLayoutConstraint?
    private var isShowingErrorCaption = false
    private var transientCaptionTimer: Timer?
    private let livePreviewCard = UIView()
    private let livePreviewDot = UIView()
    private let livePreviewLabel = UILabel()
    private let liveTimerLabel = UILabel()

    // Single-Horizon Bottom Ergonomic Dock: [Undo] [Space/Retry/Cancel]  [   Hero Voice Capsule   ]  [Backspace] [Return]
    private let undoButton = UIButton(type: .custom)
    private let spaceOrRetryButton = UIButton(type: .custom)
    private let cancelButton = UIButton(type: .custom)

    private let haloRingView = UIView()
    private let recordButton = UIButton(type: .custom)
    private let micIconView = UIImageView()
    private let insideWaveformView = WaveformBarsView()
    private let recordSpinner = UIActivityIndicatorView(style: .medium)

    private let backspaceButton = UIButton(type: .custom)
    private let returnButton = UIButton(type: .custom)

    // MARK: - Adaptive Monochrome Palette

    private var primaryInkBackground: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.95, alpha: 1.0)
                : UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
        }
    }

    private var primaryInkForeground: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
                : UIColor.white
        }
    }

    private var frostedKeyFill: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.22, alpha: 0.88)
                : UIColor(white: 1.0, alpha: 0.82)
        }
    }

    private var frostedPreviewFill: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.19, alpha: 0.94)
                : UIColor(white: 1.0, alpha: 0.94)
        }
    }

    private var subtleBorderColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.10)
                : UIColor(white: 0.0, alpha: 0.06)
        }
    }

    private var heroSpecularRimColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.35)
                : UIColor(white: 1.0, alpha: 0.16)
        }
    }

    private var mutedCaptionColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.60, alpha: 1.0)
                : UIColor(red: 0.46, green: 0.47, blue: 0.50, alpha: 1.0)
        }
    }

    private var haloFillColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.11)
                : UIColor(white: 0.0, alpha: 0.07)
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        activeSettings = configStore.loadSettings()
        configureUI()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.refreshLayerBorders()
        }
        wireCaptureCallbacks()
        capture.attach(to: view)
        updateUI(statusMessage: nil, animated: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        capture.attach(to: view)
        activeSettings = configStore.loadSettings()
        modePill.setSelectedMode(activeSettings.pipelineMode, animated: false)
        refreshDynamicReturnKey()
        globeTopButton.isHidden = !needsInputModeSwitchKey
        if state == .idle {
            updateIdleHint()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prewarmStandbyIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        activeDictationToken = nil
        pendingAutoStartAfterCaptureReady = false
        transientCaptionTimer?.invalidate()
        transientCaptionTimer = nil
        stopBackspaceTimers()
        tearDownStandbySession()
        if capture.isCapturing {
            discardCurrentRecording = true
            capture.stop(immediate: true)
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        inFlightPCMForCancelSave = nil
        tearDownStandbySession()
        if state != .recording {
            pcmBuffer.removeAll(keepingCapacity: false)
        }
        if state == .idle && !capture.isCapturing {
            capture.releaseForMemoryWarning()
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        globeTopButton.isHidden = !needsInputModeSwitchKey
        refreshDynamicReturnKey()
        if state == .idle {
            updateIdleHint()
        }
    }

    // MARK: - Standby WebSocket Pre-Warming (0 ms Handshake Latency)

    private func makeSessionFingerprint(for settings: VoketSettings, apiKey: String) -> String {
        "\(settings.pipelineMode.rawValue)|\(settings.asrProvider.rawValue)|\(settings.asrBaseURL)|\(settings.asrModel)|\(settings.enableLiveSmartMode)|\(settings.languageHint)|\(settings.customVocabularyText.hashValue)|\(apiKey.suffix(6))"
    }

    private func createRealtimeSession(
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

    private func prewarmStandbyIfNeeded() {
        guard hasFullAccess,
              AVAudioApplication.shared.recordPermission == .granted
        else { return }

        let settings = configStore.loadSettings()
        activeSettings = settings
        let keys = configStore.resolvedAPIKeys(for: settings)
        guard !keys.asrKey.isEmpty else { return }

        guard settings.pipelineMode == .realtimeStreaming,
              settings.asrProvider == .gemini || settings.asrProvider == .dashscope
        else {
            tearDownStandbySession()
            pipeline.prewarm(settings: settings)
            return
        }

        let fp = makeSessionFingerprint(for: settings, apiKey: keys.asrKey)
        if let existing = standbySession,
           standbyFingerprint == fp,
           existing.isUsableForPrewarm,
           existing.createdAt.duration(to: .now) < .seconds(standbyMaxAgeSeconds) {
            return
        }

        tearDownStandbySession()
        guard let warmed = try? createRealtimeSession(settings: settings, apiKey: keys.asrKey, sourceText: nil) else {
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

    private func takeOrCreateRealtimeSession(
        settings: VoketSettings,
        apiKey: String,
        sourceText: String?
    ) throws -> (any RealtimeTranscribeSessionProtocol)? {
        let trimmedSource = sourceText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canReuseStandby = trimmedSource.isEmpty || settings.asrProvider == .dashscope
        if canReuseStandby,
           let warm = standbySession,
           standbyFingerprint == makeSessionFingerprint(for: settings, apiKey: apiKey),
           warm.isUsableForPrewarm,
           warm.createdAt.duration(to: .now) < .seconds(standbyMaxAgeSeconds) {
            standbySession = nil
            standbyFingerprint = ""
            standbyExpiryTimer?.invalidate()
            standbyExpiryTimer = nil
            return warm
        }
        tearDownStandbySession()
        return try createRealtimeSession(
            settings: settings,
            apiKey: apiKey,
            sourceText: trimmedSource.isEmpty ? nil : trimmedSource
        )
    }

    private func tearDownStandbySession() {
        standbyExpiryTimer?.invalidate()
        standbyExpiryTimer = nil
        standbySession?.cancel()
        standbySession = nil
        standbyFingerprint = ""
    }

    // MARK: - Capture Wiring

    private func wireCaptureCallbacks() {
        capture.onReady = { [weak self] in
            guard let self else { return }
            if self.state == .loading {
                self.state = .idle
                self.updateUI(animated: false)
                self.updateIdleHint()
            }
            if self.pendingAutoStartAfterCaptureReady && self.state == .idle {
                self.pendingAutoStartAfterCaptureReady = false
                self.beginRecording()
            }
        }

        capture.onStarted = { [weak self] in
            guard let self else { return }
            guard self.state == .startingMic else { return }
            self.impactMedium.impactOccurred()
            self.state = .recording
            self.updateRecordingStage(seconds: 0)
            self.updateUI(statusMessage: nil, animated: true)
        }

        capture.onAudio = { [weak self] chunk, rms in
            guard let self, self.state == .recording || self.state == .startingMic else { return }
            if self.state == .startingMic {
                self.impactMedium.impactOccurred()
                self.state = .recording
                self.updateUI(statusMessage: nil, animated: true)
            }

            if self.pcmBuffer.count + chunk.count <= WAVEncoder.maxPCMBytes {
                self.pcmBuffer.append(chunk)
            } else {
                self.capture.stop()
                return
            }

            self.liveSession?.appendPCM(chunk)
            self.insideWaveformView.update(rms: rms)
            self.updateHaloScale(rms: rms)

            let secs = WAVEncoder.durationSeconds(pcmByteCount: self.pcmBuffer.count)
            self.updateRecordingStage(seconds: secs)
        }

        capture.onEnded = { [weak self] reason in
            guard let self else { return }
            self.handleCaptureEnded(reason)
        }
    }

    // MARK: - Mode Switcher

    private func handleModeSwitch(_ newMode: PipelineMode) {
        guard state == .idle else { return }
        impactLight.impactOccurred()

        var updated = configStore.loadSettings()
        updated.pipelineMode = newMode
        switch newMode {
        case .realtimeStreaming:
            if updated.asrProvider == .openAICompatible {
                updated.asrProvider = .gemini
                updated.asrBaseURL = CloudProviderKind.gemini.defaultBaseURL
                updated.asrModel = "gemini-transcribe-live-1"
            } else if updated.asrProvider == .gemini && !updated.asrModel.lowercased().contains("live") {
                updated.asrModel = "gemini-transcribe-live-1"
            } else if updated.asrProvider == .dashscope
                        && !updated.asrModel.lowercased().contains("streaming")
                        && !updated.asrModel.lowercased().contains("realtime") {
                updated.asrModel = "qwen-audio-4-asr-streaming"
            }
        case .directMultimodal:
            if updated.asrProvider == .gemini && updated.asrModel.lowercased().contains("live") {
                updated.asrModel = "gemini-3.5-flash-lite"
            } else if updated.asrProvider == .dashscope
                        && (updated.asrModel.lowercased().contains("streaming") || updated.asrModel.lowercased().contains("realtime")) {
                updated.asrModel = "qwen3-omni-flash"
            }
        case .twoStage:
            if updated.asrProvider == .gemini && updated.asrModel.lowercased().contains("live") {
                updated.asrModel = "gemini-transcribe-1"
            } else if updated.asrProvider == .dashscope
                        && (updated.asrModel.lowercased().contains("streaming") || updated.asrModel.lowercased().contains("realtime")) {
                updated.asrModel = "qwen-audio-4-asr"
            }
        }
        configStore.saveSettings(updated)
        activeSettings = updated
        modePill.setSelectedMode(newMode, animated: true)
        prewarmStandbyIfNeeded()
        updateUI(statusMessage: updated.shortStatusBadge, isError: false, animated: true, autoDismissAfter: 2.0)
    }

    // MARK: - Record Button Gesture (Tap-to-Toggle + Press-and-Hold)

    @objc private func recordTouchDown() {
        if !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.12) {
                self.recordButton.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            }
        }
        switch state {
        case .loading:
            return
        case .processing:
            cancelProcessing()
            return
        case .recording, .startingMic:
            stopOnRelease = true
            return
        case .idle:
            stopOnRelease = false
            pressBeganAt = Date()
            beginRecording()
        }
    }

    @objc private func recordTouchUp() {
        if UIAccessibility.isReduceMotionEnabled {
            recordButton.transform = .identity
        } else {
            UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0.4) {
                self.recordButton.transform = .identity
            }
        }
        guard state == .recording || state == .startingMic else {
            pressBeganAt = nil
            stopOnRelease = false
            return
        }

        if stopOnRelease {
            stopOnRelease = false
            pressBeganAt = nil
            finishRecordingAndSubmit()
            return
        }

        let heldDuration = pressBeganAt.map { Date().timeIntervalSince($0) } ?? 0
        pressBeganAt = nil
        if heldDuration >= holdThresholdSeconds {
            finishRecordingAndSubmit()
        } else if state == .recording {
            let secs = WAVEncoder.durationSeconds(pcmByteCount: pcmBuffer.count)
            updateRecordingStage(seconds: secs)
        }
    }

    @objc private func recordTouchCancel() {
        recordButton.transform = .identity
        guard state == .recording || state == .startingMic else { return }
        let heldDuration = pressBeganAt.map { Date().timeIntervalSince($0) } ?? 0
        pressBeganAt = nil
        stopOnRelease = false
        if heldDuration >= holdThresholdSeconds {
            finishRecordingAndSubmit()
        }
    }

    @objc private func cancelRecordingTapped() {
        guard state == .recording || state == .startingMic else { return }
        impactLight.impactOccurred()
        discardCurrentRecording = true
        capture.stop(immediate: true)
    }

    // MARK: - Recording Flow

    private func currentSelectedText() -> String? {
        guard let selected = textDocumentProxy.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty
        else { return nil }
        return selected
    }

    private func beginRecording() {
        activeSettings = configStore.loadSettings()
        modePill.setSelectedMode(activeSettings.pipelineMode, animated: false)

        guard hasFullAccess else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: "请在系统设置中开启「允许完全访问」", isError: true, animated: false)
            return
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: "请先打开 Voket 授予麦克风权限", isError: true, animated: false)
            return
        }

        let keys = configStore.resolvedAPIKeys(for: activeSettings)
        guard !keys.asrKey.isEmpty else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: "请先在 Voket 填写 \(activeSettings.asrShortVendorName) API Key", isError: true, animated: false)
            return
        }

        guard capture.isReady else {
            capture.attach(to: view)
            pendingAutoStartAfterCaptureReady = true
            updateUI(statusMessage: "语音模块唤醒中…", animated: false)
            return
        }

        pendingAutoStartAfterCaptureReady = false
        impactLight.impactOccurred()
        pcmBuffer.removeAll(keepingCapacity: true)
        discardCurrentRecording = false
        livePreviewText = ""
        activeSelectedTextForEdit = currentSelectedText()
        activeDictationToken = UUID()
        recordingTargetKeyboardType = textDocumentProxy.keyboardType
        liveSessionEncounteredError = nil
        liveSession?.cancel()
        liveSession = nil

        do {
            if let realtime = try takeOrCreateRealtimeSession(
                settings: activeSettings,
                apiKey: keys.asrKey,
                sourceText: activeSelectedTextForEdit
            ) {
                realtime.onDisplayTextChanged = { [weak self] text, _ in
                    Task { @MainActor in
                        guard let self, self.liveSession != nil else { return }
                        self.updateLivePreviewBubble(with: text)
                    }
                }
                realtime.onError = { [weak self] error in
                    Task { @MainActor in
                        guard let self else { return }
                        self.liveSessionEncounteredError = error
                        kbLog.error("live websocket error: \(error.localizedDescription, privacy: .public)")
                    }
                }
                liveSession = realtime
            } else {
                pipeline.prewarm(settings: activeSettings)
            }
        } catch {
            notificationHaptic.notificationOccurred(.error)
            updateUI(statusMessage: error.localizedDescription, isError: true, animated: false)
            return
        }

        insideWaveformView.reset()
        haloRingView.transform = .identity
        state = .startingMic
        livePreviewLabel.text = activeSelectedTextForEdit != nil ? "说出修改指令…" : "正在聆听…"
        livePreviewLabel.textColor = mutedCaptionColor
        liveTimerLabel.text = "00:00"
        updateUI(statusMessage: nil, animated: true)
        capture.start()
    }

    private func finishRecordingAndSubmit() {
        discardCurrentRecording = false
        capture.stop(immediate: false)
    }

    private func isSafeToInsertResult(sessionToken: UUID) -> Bool {
        guard view.window != nil,
              activeDictationToken == sessionToken,
              textDocumentProxy.isSecureTextEntry != true
        else {
            return false
        }
        if let expectedType = recordingTargetKeyboardType,
           let currentType = textDocumentProxy.keyboardType,
           currentType != expectedType {
            return false
        }
        return true
    }

    private func handleCaptureEnded(_ reason: WebAudioCapture.EndReason) {
        let captured = pcmBuffer
        pcmBuffer.removeAll(keepingCapacity: false)
        insideWaveformView.reset()
        haloRingView.transform = .identity

        if discardCurrentRecording {
            discardCurrentRecording = false
            liveSession?.cancel()
            liveSession = nil
            livePreviewText = ""
            activeSelectedTextForEdit = nil
            activeDictationToken = nil
            state = .idle
            updateIdleHint()
            prewarmStandbyIfNeeded()
            return
        }

        // Fire stop haptic strictly after mic capture + post-roll finishes so the tap motor is never recorded
        if case .stoppedByUser = reason {
            impactLight.impactOccurred()
        }

        if let activeLive = liveSession {
            switch reason {
            case .stoppedByUser:
                finalizeLiveSession(activeLive, capturedPCM: captured)
            case .interrupted(let detail):
                kbLog.warning("capture interrupted during live stream: \(detail, privacy: .public)")
                if !livePreviewText.isEmpty || WAVEncoder.hasAudibleSpeech(captured, minDurationSeconds: 0.40) {
                    finalizeLiveSession(activeLive, capturedPCM: captured)
                } else {
                    activeLive.cancel()
                    liveSession = nil
                    activeSelectedTextForEdit = nil
                    state = .idle
                    updateUI(statusMessage: "录音被中断（\(detail)）", isError: true, animated: true)
                }
            case .failed(let detail):
                kbLog.error("capture failed during live stream: \(detail, privacy: .public)")
                activeLive.cancel()
                liveSession = nil
                activeSelectedTextForEdit = nil
                state = .idle
                updateUI(statusMessage: "麦克风启动失败：\(detail)", isError: true, animated: true)
            }
            return
        }

        switch reason {
        case .stoppedByUser:
            submitPCM(captured)
        case .interrupted(let detail):
            kbLog.warning("capture interrupted: \(detail, privacy: .public)")
            if WAVEncoder.hasAudibleSpeech(captured, minDurationSeconds: 0.40) {
                submitPCM(captured)
            } else {
                activeSelectedTextForEdit = nil
                state = .idle
                updateUI(statusMessage: "录音被中断（\(detail)）", isError: true, animated: true)
            }
        case .failed(let detail):
            kbLog.error("capture failed: \(detail, privacy: .public)")
            activeSelectedTextForEdit = nil
            state = .idle
            updateUI(statusMessage: "麦克风启动失败：\(detail)", isError: true, animated: true)
        }
    }

    private func submitPCM(_ pcm: Data, explicitEditSelection: String? = nil, isAutoFallback: Bool = false) {
        let editSelection = explicitEditSelection ?? activeSelectedTextForEdit
        activeSelectedTextForEdit = nil

        guard WAVEncoder.hasAudibleSpeech(pcm) else {
            state = .idle
            updateUI(statusMessage: "未检测到人声", isError: false, animated: true)
            return
        }

        let settings = configStore.loadSettings()
        activeSettings = settings
        modePill.setSelectedMode(settings.pipelineMode, animated: false)
        let keys = configStore.resolvedAPIKeys(for: settings)

        inFlightPCMForCancelSave = pcm
        inFlightEditSelectionForCancelSave = editSelection
        state = .processing
        liveTimerLabel.text = ""
        if isAutoFallback {
            livePreviewLabel.text = "网络重连补发中…"
        } else if editSelection != nil {
            livePreviewLabel.text = "正在改写选中文本…"
        } else {
            livePreviewLabel.text = settings.pipelineMode == .directMultimodal ? "整理中…" : "识别中…"
        }
        livePreviewLabel.textColor = mutedCaptionColor
        updateUI(statusMessage: nil, animated: true)

        let sessionToken = activeDictationToken ?? UUID()
        activeDictationToken = sessionToken
        if recordingTargetKeyboardType == nil {
            recordingTargetKeyboardType = textDocumentProxy.keyboardType
        }

        processingTask?.cancel()
        processingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.pipeline.process(
                    pcmData: pcm,
                    settings: settings,
                    keys: keys,
                    selectedTextForEdit: editSelection
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.inFlightPCMForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.handleDictationSuccess(
                        outcome,
                        settings: settings,
                        wasEdit: editSelection != nil,
                        sessionToken: sessionToken
                    )
                    self.prewarmStandbyIfNeeded()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.inFlightPCMForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.state = .idle
                    self.updateIdleHint()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.inFlightPCMForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.stashFailedRecordingAndNotify(
                        pcm: pcm,
                        editSelection: editSelection,
                        errorMessage: error.localizedDescription
                    )
                    self.prewarmStandbyIfNeeded()
                }
            }
        }
    }

    private func stashFailedRecordingAndNotify(pcm: Data, editSelection: String?, errorMessage: String) {
        state = .idle
        notificationHaptic.notificationOccurred(.error)
        if let meta = failedVault.save(pcmData: pcm, selectedTextForEdit: editSelection, errorSummary: errorMessage) {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            let conciseErr = String(errorMessage.prefix(24))
            let detail = conciseErr.isEmpty ? "" : "（\(conciseErr)）"
            updateUI(statusMessage: "↻ \(secs)s 已保留\(detail) · 点此重试", isError: true, animated: true)
        } else {
            updateUI(statusMessage: errorMessage, isError: true, animated: true)
        }
    }

    private func handleDictationSuccess(
        _ outcome: DictationOutcome,
        settings: VoketSettings,
        wasEdit: Bool,
        sessionToken: UUID
    ) {
        state = .idle
        failedVault.clear()
        livePreviewText = ""
        let canInsert = isSafeToInsertResult(sessionToken: sessionToken)
        activeDictationToken = nil
        recordingTargetKeyboardType = nil

        let text = outcome.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            updateUI(statusMessage: "未识别到有效文字", isError: false, animated: true)
            return
        }

        guard canInsert else {
            if view.window != nil {
                updateUI(statusMessage: "输入框已切换 · 结果已存入历史", isError: false, animated: true)
            }
            return
        }

        var insertion = text
        if !wasEdit,
           settings.appendTrailingSpaceForLatin,
           let lastScalar = insertion.unicodeScalars.last,
           lastScalar.isASCII,
           CharacterSet.alphanumerics.contains(lastScalar) {
            insertion.append(" ")
        }

        textDocumentProxy.insertText(insertion)
        lastUndoAction = .deleteInserted(count: insertion.count)
        notificationHaptic.notificationOccurred(.success)

        let totalSec = Double(outcome.totalMs) / 1000.0
        let tokSuffix = outcome.usage.map { $0.totalTokens > 0 ? " · \($0.totalTokens) tok" : "" } ?? ""
        let actionVerb = wasEdit ? "已改写" : "已完成"
        updateUI(
            statusMessage: String(format: "%@ · %.2fs%@", actionVerb, totalSec, tokSuffix),
            isError: false,
            animated: true,
            autoDismissAfter: 2.8
        )
    }

    private func finalizeLiveSession(_ live: any RealtimeTranscribeSessionProtocol, capturedPCM: Data) {
        let settings = activeSettings
        let editSelection = activeSelectedTextForEdit
        let wasEdit = (editSelection != nil)
        let sessionToken = activeDictationToken ?? UUID()
        activeDictationToken = sessionToken
        activeSelectedTextForEdit = nil
        let audioSeconds = WAVEncoder.durationSeconds(pcmByteCount: capturedPCM.count)
        let priorSocketError = liveSessionEncounteredError
        liveSessionEncounteredError = nil

        guard !livePreviewText.isEmpty || WAVEncoder.hasAudibleSpeech(capturedPCM) else {
            live.cancel()
            liveSession = nil
            state = .idle
            updateUI(statusMessage: "未检测到人声", isError: false, animated: true)
            prewarmStandbyIfNeeded()
            return
        }

        if priorSocketError != nil, WAVEncoder.hasAudibleSpeech(capturedPCM) {
            live.cancel()
            liveSession = nil
            livePreviewText = ""
            submitPCM(capturedPCM, explicitEditSelection: editSelection, isAutoFallback: true)
            return
        }

        inFlightPCMForCancelSave = capturedPCM
        inFlightEditSelectionForCancelSave = editSelection
        state = .processing
        liveTimerLabel.text = ""
        if livePreviewText.isEmpty {
            livePreviewLabel.text = wasEdit ? "正在完成改写…" : "定稿中…"
            livePreviewLabel.textColor = mutedCaptionColor
        }
        updateUI(statusMessage: nil, animated: true)

        let keys = configStore.resolvedAPIKeys(for: settings)

        processingTask?.cancel()
        processingTask = Task { [weak self] in
            guard let self else { return }
            let result: LiveTranscribeResult
            do {
                result = try await live.finishAudioAndAwaitFinal(timeoutSeconds: 3.2)
            } catch is CancellationError {
                await MainActor.run {
                    self.liveSession = nil
                    self.inFlightPCMForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.state = .idle
                    self.livePreviewText = ""
                    self.updateIdleHint()
                    self.prewarmStandbyIfNeeded()
                }
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.liveSession = nil
                    self.inFlightPCMForCancelSave = nil
                    self.inFlightEditSelectionForCancelSave = nil
                    self.livePreviewText = ""
                    if WAVEncoder.hasAudibleSpeech(capturedPCM) {
                        self.submitPCM(capturedPCM, explicitEditSelection: editSelection, isAutoFallback: true)
                    } else {
                        self.state = .idle
                        self.notificationHaptic.notificationOccurred(.error)
                        self.updateUI(statusMessage: error.localizedDescription, isError: true, animated: true)
                        self.prewarmStandbyIfNeeded()
                    }
                }
                return
            }

            guard !Task.isCancelled else { return }

            let fallbackPreview = await MainActor.run {
                self.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let rawCommandText = result.finalText.isEmpty ? fallbackPreview : result.finalText

            var resolvedText = rawCommandText
            var editMs = 0
            var editUsage: TokenUsage? = nil
            var totalUsage = result.usage

            // Gemini Live natively embeds `sourceText` in its WebSocket setup; DashScope Live transcribes
            // the voice edit instruction first, then applies it cleanly via the configured cleanup LLM.
            if let selectedForEdit = editSelection,
               !selectedForEdit.isEmpty,
               settings.asrProvider != .gemini,
               !rawCommandText.isEmpty {
                await MainActor.run {
                    self.livePreviewLabel.text = "正在按指令改写…"
                    self.livePreviewLabel.textColor = self.mutedCaptionColor
                }
                let editStart = ContinuousClock.now
                do {
                    let edited = try await self.pipeline.applySpeakToEdit(
                        commandText: rawCommandText,
                        selectedText: selectedForEdit,
                        settings: settings,
                        keys: keys
                    )
                    guard !Task.isCancelled else { return }
                    let elapsed = editStart.duration(to: .now)
                    editMs = max(0, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
                    let cleaned = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        resolvedText = cleaned
                    }
                    editUsage = edited.usage
                    totalUsage = TokenUsage.combine(result.usage, edited.usage)
                } catch is CancellationError {
                    await MainActor.run {
                        self.liveSession = nil
                        self.inFlightPCMForCancelSave = nil
                        self.inFlightEditSelectionForCancelSave = nil
                        self.state = .idle
                        self.livePreviewText = ""
                        self.updateIdleHint()
                        self.prewarmStandbyIfNeeded()
                    }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let elapsed = editStart.duration(to: .now)
                    let failedEditMs = max(0, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
                    await MainActor.run {
                        self.liveSession = nil
                        self.inFlightPCMForCancelSave = nil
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
                            pcm: capturedPCM,
                            editSelection: editSelection,
                            errorMessage: error.localizedDescription
                        )
                        self.prewarmStandbyIfNeeded()
                    }
                    return
                }
            }

            await MainActor.run {
                self.liveSession = nil
                self.inFlightPCMForCancelSave = nil
                self.inFlightEditSelectionForCancelSave = nil
                self.state = .idle
                self.failedVault.clear()
                self.livePreviewText = ""

                var finalText = resolvedText

                if !finalText.isEmpty,
                   !wasEdit,
                   settings.appendTrailingSpaceForLatin,
                   let lastScalar = finalText.unicodeScalars.last,
                   lastScalar.isASCII,
                   CharacterSet.alphanumerics.contains(lastScalar) {
                    finalText.append(" ")
                }

                let totalMs = result.postStopMs + editMs
                let canInsert = self.isSafeToInsertResult(sessionToken: sessionToken)
                self.activeDictationToken = nil
                self.recordingTargetKeyboardType = nil

                if !canInsert {
                    if self.view.window != nil && !finalText.isEmpty {
                        self.updateUI(statusMessage: "输入框已切换 · 结果已存入历史", isError: false, animated: true)
                    }
                } else if finalText.isEmpty {
                    if wasEdit {
                        self.textDocumentProxy.deleteBackward()
                        self.lastUndoAction = nil
                        self.notificationHaptic.notificationOccurred(.success)
                        self.updateUI(statusMessage: "已清除选中文本", isError: false, animated: true, autoDismissAfter: 2.4)
                    } else {
                        self.updateUI(statusMessage: "未识别到有效文字", isError: false, animated: true, autoDismissAfter: 2.2)
                    }
                } else {
                    self.textDocumentProxy.insertText(finalText)
                    self.lastUndoAction = .deleteInserted(count: finalText.count)
                    self.notificationHaptic.notificationOccurred(.success)
                    let waitSec = Double(totalMs) / 1000.0
                    let tokSuffix = totalUsage.map { $0.totalTokens > 0 ? " · \($0.totalTokens) tok" : "" } ?? ""
                    let verb = wasEdit ? "已改写" : "已完成"
                    self.updateUI(
                        statusMessage: String(format: "%@ · %.2fs%@", verb, waitSec, tokSuffix),
                        isError: false,
                        animated: true,
                        autoDismissAfter: 2.8
                    )
                }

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

                self.historyStore.append(
                    DictationHistoryEntry(
                        providerSummary: settings.shortStatusBadge,
                        audioSeconds: audioSeconds,
                        asrMs: result.postStopMs,
                        cleanupMs: editMs,
                        totalMs: totalMs,
                        rawTranscript: rawCommandText,
                        finalText: finalText,
                        usage: totalUsage,
                        cost: liveCost
                    )
                )
                self.prewarmStandbyIfNeeded()
            }
        }
    }

    private func updateLivePreviewBubble(with text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        livePreviewText = trimmed
        guard !trimmed.isEmpty else { return }
        livePreviewLabel.text = trimmed
        livePreviewLabel.textColor = .label
    }

    private func cancelProcessing() {
        let pendingPCM = inFlightPCMForCancelSave
        let pendingEdit = inFlightEditSelectionForCancelSave
        inFlightPCMForCancelSave = nil
        inFlightEditSelectionForCancelSave = nil

        processingTask?.cancel()
        processingTask = nil
        liveSession?.cancel()
        liveSession = nil
        livePreviewText = ""
        activeSelectedTextForEdit = nil
        activeDictationToken = nil
        recordingTargetKeyboardType = nil
        state = .idle
        impactLight.impactOccurred()

        if let pendingPCM,
           let meta = failedVault.save(pcmData: pendingPCM, selectedTextForEdit: pendingEdit, errorSummary: "用户手动暂停") {
            let secs = max(1, Int(meta.audioSeconds.rounded()))
            updateUI(statusMessage: "↻ 已暂停（\(secs)s 录音已保留）· 点此重试", isError: true, animated: true)
        } else {
            updateIdleHint()
        }
        prewarmStandbyIfNeeded()
    }

    // MARK: - Bottom Dock Actions

    @objc private func undoTapped() {
        guard let action = lastUndoAction else { return }
        impactLight.impactOccurred()
        switch action {
        case .deleteInserted(let count):
            for _ in 0..<count {
                textDocumentProxy.deleteBackward()
            }
            lastUndoAction = nil
            updateUI(statusMessage: "已撤销", animated: true, autoDismissAfter: 2.0)
        case .restoreCleared(let text):
            textDocumentProxy.insertText(text)
            lastUndoAction = nil
            updateUI(statusMessage: "已恢复", animated: true, autoDismissAfter: 2.0)
        }
    }

    @objc private func returnButtonTapped() {
        impactLight.impactOccurred()
        textDocumentProxy.insertText("\n")
        lastUndoAction = nil
        updateUtilityButtons()
    }

    @objc private func dismissKeyboardTapped() {
        guard state == .idle || state == .loading else { return }
        impactLight.impactOccurred()
        dismissKeyboard()
    }

    @objc private func handleBackgroundSwipeDown() {
        guard state == .idle || state == .loading else { return }
        impactLight.impactOccurred()
        dismissKeyboard()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard state == .idle || state == .loading else { return false }
        var candidate: UIView? = touch.view
        while let current = candidate {
            if current is UIControl {
                return false
            }
            candidate = current.superview
        }
        return true
    }

    @objc private func retryCaptionTapped() {
        guard state == .idle else { return }
        _ = triggerSavedRetryIfAvailable()
    }

    @discardableResult
    private func triggerSavedRetryIfAvailable() -> Bool {
        guard let snapshot = failedVault.loadSnapshot() else {
            updateUtilityButtons()
            return false
        }
        impactLight.impactOccurred()
        let fallbackSelection = snapshot.meta.selectedTextForEdit ?? currentSelectedText()
        submitPCM(snapshot.pcmData, explicitEditSelection: fallbackSelection)
        return true
    }

    @objc private func spaceOrRetryTapped() {
        guard state == .idle else { return }
        if triggerSavedRetryIfAvailable() {
            return
        }
        impactLight.impactOccurred()
        textDocumentProxy.insertText(" ")
        lastUndoAction = nil
        updateUtilityButtons()
    }

    @objc private func backspaceTouchDown() {
        stopBackspaceTimers()
        backspaceDeletedPieces.removeAll(keepingCapacity: true)

        guard textDocumentProxy.hasText else {
            return
        }

        impactLight.impactOccurred()
        deleteSingleBackwardAndTrack()

        backspaceDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.startBackspaceRepeat()
            }
        }
        backspaceClearAllTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.clearAllTextBeforeCursor()
            }
        }
    }

    @objc private func backspaceTouchUp() {
        stopBackspaceTimers()
        backspaceDeletedPieces.removeAll(keepingCapacity: false)
    }

    private func deleteSingleBackwardAndTrack() {
        if let selected = textDocumentProxy.selectedText, !selected.isEmpty {
            backspaceDeletedPieces.append(selected)
        } else if let before = textDocumentProxy.documentContextBeforeInput, let lastChar = before.last {
            backspaceDeletedPieces.append(String(lastChar))
        }
        textDocumentProxy.deleteBackward()
        switch lastUndoAction {
        case .deleteInserted(let count) where count > 1:
            lastUndoAction = .deleteInserted(count: count - 1)
            updateUtilityButtons()
        case .deleteInserted, .restoreCleared:
            lastUndoAction = nil
            updateUtilityButtons()
        case nil:
            break
        }
    }

    private func startBackspaceRepeat() {
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.textDocumentProxy.hasText else {
                    self.stopBackspaceTimers()
                    return
                }
                self.deleteSingleBackwardAndTrack()
            }
        }
    }

    private func clearAllTextBeforeCursor() {
        stopBackspaceTimers()
        guard state == .idle else {
            backspaceDeletedPieces.removeAll(keepingCapacity: false)
            return
        }

        var remainingChunks: [String] = []
        var totalDeletedInLoop = 0
        let maxTotalDeletes = 4_000

        for _ in 0..<40 {
            guard totalDeletedInLoop < maxTotalDeletes,
                  let before = textDocumentProxy.documentContextBeforeInput,
                  !before.isEmpty
            else { break }

            let deleteCount = min(before.count, maxTotalDeletes - totalDeletedInLoop)
            if deleteCount == before.count {
                remainingChunks.append(before)
            } else {
                remainingChunks.append(String(before.suffix(deleteCount)))
            }
            for _ in 0..<deleteCount {
                textDocumentProxy.deleteBackward()
            }
            totalDeletedInLoop += deleteCount

            // Stop immediately if the host text field did not shrink (prevents loops in custom web inputs)
            if textDocumentProxy.documentContextBeforeInput == before {
                break
            }
        }

        // Reconstruct original text in reading order: [earlier chunks ... last chunk] + [chars deleted during 0–1.0s]
        let earlierText = remainingChunks.reversed().joined()
        let prefixDeleted = backspaceDeletedPieces.reversed().joined()
        backspaceDeletedPieces.removeAll(keepingCapacity: false)

        let fullCleared = earlierText + prefixDeleted
        guard !fullCleared.isEmpty else { return }

        impactMedium.impactOccurred()
        lastUndoAction = .restoreCleared(text: fullCleared)
        updateUI(statusMessage: "已清空 · 点撤销可恢复", isError: false, animated: true, autoDismissAfter: 3.4)
    }

    private func stopBackspaceTimers() {
        backspaceDelayTimer?.invalidate()
        backspaceDelayTimer = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
        backspaceClearAllTimer?.invalidate()
        backspaceClearAllTimer = nil
    }

    // MARK: - UI Construction (Compact 134pt Dual-Row Voice Bar + In-Place Morphing Stage)

    private func configureUI() {
        view.backgroundColor = .clear

        // Ultra-compact 134pt fixed profile: half the height of a standard QWERTY keyboard, zero wasted dead space,
        // and fixed height avoids dynamic-resize glitches in picky host bottom comment sheets.
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 134)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true

        // 1. Top-Left Brand Mark (Icon B Vector Layered Glass Panes + Voket Wordmark)
        brandGlyphView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            brandGlyphView.widthAnchor.constraint(equalToConstant: 22),
            brandGlyphView.heightAnchor.constraint(equalToConstant: 22),
        ])

        brandTitleLabel.text = "Voket"
        brandTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        brandTitleLabel.textColor = .label

        globeTopButton.setImage(
            UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
            for: .normal
        )
        globeTopButton.tintColor = mutedCaptionColor
        globeTopButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        globeTopButton.isHidden = !needsInputModeSwitchKey

        brandStack.axis = .horizontal
        brandStack.alignment = .center
        brandStack.spacing = 6.5
        brandStack.addArrangedSubview(globeTopButton)
        brandStack.addArrangedSubview(brandGlyphView)
        brandStack.addArrangedSubview(brandTitleLabel)
        brandStack.translatesAutoresizingMaskIntoConstraints = false

        // 2. Top-Right 3-Segment Mode Capsule + Matching 32pt Dismiss Circle
        modePill.translatesAutoresizingMaskIntoConstraints = false
        modePill.setSelectedMode(activeSettings.pipelineMode, animated: false)
        modePill.onSelectMode = { [weak self] mode in
            self?.handleModeSwitch(mode)
        }

        dismissButton.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.20, alpha: 0.90)
                : UIColor(white: 1.0, alpha: 0.88)
        }
        dismissButton.tintColor = .secondaryLabel
        dismissButton.setImage(
            UIImage(
                systemName: "keyboard.chevron.compact.down",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            ),
            for: .normal
        )
        dismissButton.layer.cornerRadius = 16
        dismissButton.layer.cornerCurve = .continuous
        dismissButton.layer.borderWidth = 0.6
        dismissButton.layer.shadowColor = UIColor.black.cgColor
        dismissButton.layer.shadowOpacity = 0.04
        dismissButton.layer.shadowRadius = 4
        dismissButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.addTarget(self, action: #selector(dismissKeyboardTapped), for: .touchUpInside)
        addTactileFeedback(to: dismissButton)

        // Downward swipe on empty background dismisses keyboard effortlessly one-handed
        let swipeDown = UISwipeGestureRecognizer(target: self, action: #selector(handleBackgroundSwipeDown))
        swipeDown.direction = .down
        swipeDown.delegate = self
        view.addGestureRecognizer(swipeDown)

        // 3. In-place top-left status caption (replaces brand mark while communicating status, selection hint, or retry)
        topCaptionLabel.font = .systemFont(ofSize: 13, weight: .medium)
        topCaptionLabel.textColor = mutedCaptionColor
        topCaptionLabel.textAlignment = .left
        topCaptionLabel.numberOfLines = 1
        topCaptionLabel.lineBreakMode = .byTruncatingTail
        topCaptionLabel.isUserInteractionEnabled = true
        topCaptionLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(retryCaptionTapped)))
        topCaptionLabel.translatesAutoresizingMaskIntoConstraints = false

        // 4. Frosted Glass Live Preview Sheet (morphs in-place over the compact upper row while speaking)
        livePreviewCard.backgroundColor = frostedPreviewFill
        livePreviewCard.layer.cornerRadius = 16
        livePreviewCard.layer.cornerCurve = .continuous
        livePreviewCard.layer.borderWidth = 0.6
        livePreviewCard.layer.shadowColor = UIColor.black.cgColor
        livePreviewCard.layer.shadowOpacity = 0.05
        livePreviewCard.layer.shadowRadius = 8
        livePreviewCard.layer.shadowOffset = CGSize(width: 0, height: 2)
        livePreviewCard.alpha = 0
        livePreviewCard.isUserInteractionEnabled = false
        livePreviewCard.translatesAutoresizingMaskIntoConstraints = false

        livePreviewDot.backgroundColor = .label
        livePreviewDot.layer.cornerRadius = 3
        livePreviewDot.translatesAutoresizingMaskIntoConstraints = false

        livePreviewLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        livePreviewLabel.textColor = .label
        livePreviewLabel.numberOfLines = 2
        livePreviewLabel.lineBreakMode = .byTruncatingHead
        livePreviewLabel.translatesAutoresizingMaskIntoConstraints = false

        liveTimerLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        liveTimerLabel.textColor = mutedCaptionColor
        liveTimerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        liveTimerLabel.setContentHuggingPriority(.required, for: .horizontal)
        liveTimerLabel.translatesAutoresizingMaskIntoConstraints = false

        livePreviewCard.addSubview(livePreviewDot)
        livePreviewCard.addSubview(livePreviewLabel)
        livePreviewCard.addSubview(liveTimerLabel)

        // 5. Single-Horizon Bottom Ergonomic Dock
        // Left Pair: [Undo] [Space/Retry] (with [Cancel] overlaid cleanly at Space's position during recording)
        configureDockCircleButton(undoButton, systemName: "arrow.uturn.backward", pointSize: 15)
        undoButton.addTarget(self, action: #selector(undoTapped), for: .touchUpInside)
        addTactileFeedback(to: undoButton)

        configureDockCircleButton(spaceOrRetryButton, systemName: "space", pointSize: 15)
        spaceOrRetryButton.addTarget(self, action: #selector(spaceOrRetryTapped), for: .touchUpInside)
        addTactileFeedback(to: spaceOrRetryButton)

        configureDockCircleButton(cancelButton, systemName: "xmark", pointSize: 14.5)
        cancelButton.alpha = 0
        cancelButton.addTarget(self, action: #selector(cancelRecordingTapped), for: .touchUpInside)
        addTactileFeedback(to: cancelButton)

        // Center Hero Voice Capsule (sits directly in the lower thumb resting arc, strictly centered)
        haloRingView.backgroundColor = haloFillColor
        haloRingView.layer.cornerRadius = 31
        haloRingView.layer.cornerCurve = .continuous
        haloRingView.alpha = 0
        haloRingView.isUserInteractionEnabled = false
        haloRingView.translatesAutoresizingMaskIntoConstraints = false

        recordButton.backgroundColor = primaryInkBackground
        recordButton.layer.cornerRadius = 27
        recordButton.layer.cornerCurve = .continuous
        recordButton.layer.borderWidth = 0.6
        recordButton.layer.shadowColor = UIColor.black.cgColor
        recordButton.layer.shadowOpacity = 0.14
        recordButton.layer.shadowRadius = 10
        recordButton.layer.shadowOffset = CGSize(width: 0, height: 4)
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        recordButton.addTarget(self, action: #selector(recordTouchDown), for: .touchDown)
        recordButton.addTarget(self, action: #selector(recordTouchUp), for: [.touchUpInside, .touchUpOutside])
        recordButton.addTarget(self, action: #selector(recordTouchCancel), for: .touchCancel)

        micIconView.image = UIImage(
            systemName: "mic.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        )
        micIconView.tintColor = primaryInkForeground
        micIconView.contentMode = .scaleAspectFit
        micIconView.isUserInteractionEnabled = false
        micIconView.translatesAutoresizingMaskIntoConstraints = false

        insideWaveformView.barColor = primaryInkForeground
        insideWaveformView.alpha = 0
        insideWaveformView.translatesAutoresizingMaskIntoConstraints = false

        recordSpinner.color = primaryInkForeground
        recordSpinner.hidesWhenStopped = true
        recordSpinner.isUserInteractionEnabled = false
        recordSpinner.translatesAutoresizingMaskIntoConstraints = false

        recordButton.addSubview(micIconView)
        recordButton.addSubview(insideWaveformView)
        recordButton.addSubview(recordSpinner)

        // Right Pair (Prime Right-Thumb Zone): [Backspace] [Return/Send]
        configureDockCircleButton(backspaceButton, systemName: "delete.left", pointSize: 15.5)
        backspaceButton.addTarget(self, action: #selector(backspaceTouchDown), for: .touchDown)
        backspaceButton.addTarget(self, action: #selector(backspaceTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addTactileFeedback(to: backspaceButton)

        configureDockCircleButton(returnButton, systemName: "return", pointSize: 15)
        returnButton.addTarget(self, action: #selector(returnButtonTapped), for: .touchUpInside)
        addTactileFeedback(to: returnButton)

        for sub in [
            brandStack, modePill, dismissButton, topCaptionLabel, livePreviewCard,
            haloRingView, undoButton, spaceOrRetryButton, cancelButton,
            recordButton, backspaceButton, returnButton,
        ] {
            view.addSubview(sub)
        }

        let guide = view.safeAreaLayoutGuide
        let dockKeySize: CGFloat = 42
        let pairSpacing: CGFloat = 8
        let heroGap: CGFloat = 12

        let trailingToMode = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: modePill.leadingAnchor, constant: -10)
        let trailingToDismiss = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: dismissButton.leadingAnchor, constant: -10)
        captionTrailingToModePill = trailingToMode
        captionTrailingToDismiss = trailingToDismiss
        trailingToMode.isActive = true

        NSLayoutConstraint.activate([
            // Upper-stage Frosted Live Preview Sheet (exact 48pt compact bar morphing over top row)
            livePreviewCard.topAnchor.constraint(equalTo: guide.topAnchor, constant: 10),
            livePreviewCard.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 15),
            livePreviewCard.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -15),
            livePreviewCard.heightAnchor.constraint(equalToConstant: 48),

            // Top bar centered on the exact same horizontal axis as the live preview stage
            brandStack.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            brandStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),

            dismissButton.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            dismissButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -15),
            dismissButton.widthAnchor.constraint(equalToConstant: 32),
            dismissButton.heightAnchor.constraint(equalToConstant: 32),

            modePill.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            modePill.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -7),
            modePill.heightAnchor.constraint(equalToConstant: 32),

            // In-place top-left status caption aligned with the top bar
            topCaptionLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            topCaptionLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),

            livePreviewDot.leadingAnchor.constraint(equalTo: livePreviewCard.leadingAnchor, constant: 14),
            livePreviewDot.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            livePreviewDot.widthAnchor.constraint(equalToConstant: 6),
            livePreviewDot.heightAnchor.constraint(equalToConstant: 6),

            livePreviewLabel.leadingAnchor.constraint(equalTo: livePreviewDot.trailingAnchor, constant: 9),
            livePreviewLabel.trailingAnchor.constraint(equalTo: liveTimerLabel.leadingAnchor, constant: -9),
            livePreviewLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

            liveTimerLabel.trailingAnchor.constraint(equalTo: livePreviewCard.trailingAnchor, constant: -14),
            liveTimerLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

            // Single-Horizon Symmetric Bottom Ergonomic Dock
            undoButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 15),
            undoButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            undoButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            undoButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            spaceOrRetryButton.leadingAnchor.constraint(equalTo: undoButton.trailingAnchor, constant: pairSpacing),
            spaceOrRetryButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            spaceOrRetryButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            spaceOrRetryButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            cancelButton.centerXAnchor.constraint(equalTo: spaceOrRetryButton.centerXAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: spaceOrRetryButton.centerYAnchor),
            cancelButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            cancelButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            returnButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -15),
            returnButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            returnButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            returnButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            backspaceButton.trailingAnchor.constraint(equalTo: returnButton.leadingAnchor, constant: -pairSpacing),
            backspaceButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            backspaceButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            backspaceButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            // Center Obsidian Voice Capsule spans the natural thumb comfort zone symmetrically between Left & Right pairs
            recordButton.leadingAnchor.constraint(equalTo: spaceOrRetryButton.trailingAnchor, constant: heroGap),
            recordButton.trailingAnchor.constraint(equalTo: backspaceButton.leadingAnchor, constant: -heroGap),
            recordButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -10),
            recordButton.heightAnchor.constraint(equalToConstant: 54),

            haloRingView.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            haloRingView.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            haloRingView.widthAnchor.constraint(equalTo: recordButton.widthAnchor, constant: 10),
            haloRingView.heightAnchor.constraint(equalTo: recordButton.heightAnchor, constant: 10),

            micIconView.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            micIconView.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),

            insideWaveformView.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            insideWaveformView.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            insideWaveformView.widthAnchor.constraint(equalToConstant: 58),
            insideWaveformView.heightAnchor.constraint(equalToConstant: 30),

            recordSpinner.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            recordSpinner.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
        ])

        refreshLayerBorders()
        refreshDynamicReturnKey()
    }

    private func refreshLayerBorders() {
        livePreviewCard.layer.borderColor = subtleBorderColor.cgColor
        recordButton.layer.borderColor = heroSpecularRimColor.cgColor
        for key in [dismissButton, undoButton, spaceOrRetryButton, cancelButton, backspaceButton, returnButton] {
            key.layer.borderColor = subtleBorderColor.cgColor
        }
    }

    private func configureDockCircleButton(_ button: UIButton, systemName: String, pointSize: CGFloat) {
        button.backgroundColor = frostedKeyFill
        button.tintColor = .label
        button.setImage(
            UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)),
            for: .normal
        )
        button.layer.cornerRadius = 21
        button.layer.cornerCurve = .continuous
        button.layer.borderWidth = 0.6
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.04
        button.layer.shadowRadius = 5
        button.layer.shadowOffset = CGSize(width: 0, height: 2)
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func addTactileFeedback(to button: UIButton) {
        button.addTarget(self, action: #selector(floatingButtonDown(_:)), for: .touchDown)
        button.addTarget(self, action: #selector(floatingButtonUp(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    @objc private func floatingButtonDown(_ sender: UIButton) {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        UIView.animate(withDuration: 0.10) {
            sender.transform = CGAffineTransform(scaleX: 0.91, y: 0.91)
        }
    }

    @objc private func floatingButtonUp(_ sender: UIButton) {
        if UIAccessibility.isReduceMotionEnabled {
            sender.transform = .identity
            return
        }
        UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.4) {
            sender.transform = .identity
        }
    }

    private func refreshDynamicReturnKey() {
        let symbolName: String
        let isPrimaryCommit: Bool
        switch textDocumentProxy.returnKeyType ?? .default {
        case .send:
            symbolName = "arrow.up"
            isPrimaryCommit = true
        case .search, .google, .yahoo:
            symbolName = "magnifyingglass"
            isPrimaryCommit = true
        case .go, .route, .join, .continue:
            symbolName = "arrow.right"
            isPrimaryCommit = true
        case .done:
            symbolName = "checkmark"
            isPrimaryCommit = true
        default:
            symbolName = "return"
            isPrimaryCommit = false
        }
        returnButton.setImage(
            UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: isPrimaryCommit ? .semibold : .medium)),
            for: .normal
        )
    }

    private func updateIdleHint() {
        guard state == .idle else { return }
        if !hasFullAccess {
            updateUI(statusMessage: "请在系统设置中开启「允许完全访问」", isError: true, animated: false)
        } else if AVAudioApplication.shared.recordPermission != .granted {
            updateUI(statusMessage: "请先打开 Voket 授予麦克风权限", isError: true, animated: false)
        } else if configStore.resolvedAPIKeys(for: activeSettings).asrKey.isEmpty {
            updateUI(statusMessage: "请先在 Voket 填写 \(activeSettings.asrShortVendorName) API Key", isError: true, animated: false)
        } else if let pendingMeta = failedVault.peekValidMeta() {
            let secs = max(1, Int(pendingMeta.audioSeconds.rounded()))
            updateUI(statusMessage: "↻ 上次 \(secs)s 录音已保留 · 点此重试", isError: true, animated: false)
        } else if currentSelectedText() != nil {
            updateUI(statusMessage: "已选中 · 开口改写", isError: false, animated: false)
        } else {
            // Quiet ready state: show iconic Voket brand mark on the left
            updateUI(statusMessage: "", isError: false, animated: false)
        }
    }

    private func updateRecordingStage(seconds: Double) {
        let total = max(0, Int(seconds.rounded(.down)))
        liveTimerLabel.text = String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func updateHaloScale(rms: Float) {
        guard !UIAccessibility.isReduceMotionEnabled else {
            haloRingView.transform = .identity
            return
        }
        let level = CGFloat(min(1.0, max(0.0, pow(Double(rms) * 5.0, 0.7))))
        let scaleX = 1.0 + level * 0.08
        let scaleY = 1.0 + level * 0.22
        UIView.animate(withDuration: 0.08, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.haloRingView.transform = CGAffineTransform(scaleX: scaleX, y: scaleY)
        }
    }

    private func updateUI(
        statusMessage: String? = nil,
        isError: Bool = false,
        animated: Bool,
        autoDismissAfter: TimeInterval? = nil
    ) {
        if let statusMessage {
            transientCaptionTimer?.invalidate()
            transientCaptionTimer = nil
            topCaptionLabel.text = statusMessage
            isShowingErrorCaption = isError && !statusMessage.isEmpty
            topCaptionLabel.textColor = isShowingErrorCaption ? .systemRed : mutedCaptionColor

            if let delay = autoDismissAfter, !statusMessage.isEmpty, !isError {
                transientCaptionTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.state == .idle else { return }
                        self.updateIdleHint()
                    }
                }
            }
        }

        let isFocusedVoiceMode = (state == .startingMic || state == .recording || state == .processing)
        if isFocusedVoiceMode {
            transientCaptionTimer?.invalidate()
            transientCaptionTimer = nil
        }
        let isCapturingVoice = (state == .startingMic || state == .recording)
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let hasCaption = (topCaptionLabel.text?.isEmpty == false)
        let showErrorBanner = !isFocusedVoiceMode && isShowingErrorCaption && hasCaption

        topCaptionLabel.isUserInteractionEnabled = !isFocusedVoiceMode && hasCaption
        modePill.isUserInteractionEnabled = !isFocusedVoiceMode && !showErrorBanner
        captionTrailingToModePill?.isActive = !showErrorBanner
        captionTrailingToDismiss?.isActive = showErrorBanner

        let applyVisuals = {
            self.recordButton.backgroundColor = self.state == .loading ? UIColor.systemGray3 : self.primaryInkBackground
            self.recordButton.isEnabled = (self.state != .loading)

            self.micIconView.alpha = isFocusedVoiceMode ? 0 : 1
            self.insideWaveformView.alpha = isCapturingVoice ? 1 : 0
            if self.state == .processing {
                self.recordSpinner.startAnimating()
            } else {
                self.recordSpinner.stopAnimating()
            }

            let chromeAlpha: CGFloat = isFocusedVoiceMode ? 0 : 1
            // In-place swap on the compact top row: status caption replaces brand mark cleanly without extra vertical height
            self.brandStack.alpha = (isFocusedVoiceMode || hasCaption) ? 0 : 1
            self.topCaptionLabel.alpha = (!isFocusedVoiceMode && hasCaption) ? 1 : 0
            self.modePill.alpha = showErrorBanner ? 0 : chromeAlpha
            self.dismissButton.alpha = chromeAlpha

            // Upper stage smoothly reveals the frosted Live Preview Sheet in place (instant when Reduce Motion is on)
            self.livePreviewCard.alpha = isFocusedVoiceMode ? 1 : 0
            self.livePreviewCard.transform = (isFocusedVoiceMode || reduceMotion)
                ? .identity
                : CGAffineTransform(scaleX: 0.96, y: 0.96)
            self.livePreviewDot.alpha = isCapturingVoice ? 1 : 0.35

            // Bottom dock transitions without jumping vertically
            self.undoButton.alpha = isFocusedVoiceMode ? 0 : (self.lastUndoAction != nil ? 1.0 : 0.38)
            self.spaceOrRetryButton.alpha = isFocusedVoiceMode ? 0 : 1
            self.backspaceButton.alpha = chromeAlpha
            self.returnButton.alpha = chromeAlpha

            self.cancelButton.alpha = isCapturingVoice ? 1 : 0
            self.haloRingView.alpha = isCapturingVoice ? 1 : 0

            self.view.layoutIfNeeded()
        }

        if animated && !reduceMotion {
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                usingSpringWithDamping: 0.86,
                initialSpringVelocity: 0.35,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: applyVisuals
            )
        } else {
            applyVisuals()
        }

        updateUtilityButtons()
    }

    private func updateUtilityButtons() {
        let isIdle = (state == .idle)
        undoButton.isEnabled = isIdle && lastUndoAction != nil
        if isIdle {
            undoButton.alpha = undoButton.isEnabled ? 1.0 : 0.38
        }

        if isIdle && failedVault.peekValidMeta() != nil {
            spaceOrRetryButton.setImage(
                UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
                for: .normal
            )
            spaceOrRetryButton.backgroundColor = primaryInkBackground
            spaceOrRetryButton.tintColor = primaryInkForeground
        } else {
            spaceOrRetryButton.setImage(
                UIImage(systemName: "space", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                for: .normal
            )
            spaceOrRetryButton.backgroundColor = frostedKeyFill
            spaceOrRetryButton.tintColor = .label
        }
    }
}

// MARK: - Top-Right Frosted 3-Segment Mode Capsule

@MainActor
private final class VoketModePill: UIView {
    var onSelectMode: ((PipelineMode) -> Void)?

    private let modes: [PipelineMode] = [.realtimeStreaming, .directMultimodal, .twoStage]
    private var buttons: [UIButton] = []
    private let activeThumb = UIView()
    private var thumbLeadingConstraint: NSLayoutConstraint?
    private var selectedIndex: Int = 0
    private let segmentWidth: CGFloat = 42

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.20, alpha: 0.90)
                : UIColor(white: 1.0, alpha: 0.88)
        }
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.04
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)

        activeThumb.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.31, alpha: 1.0)
                : UIColor(red: 0.91, green: 0.92, blue: 0.94, alpha: 1.0)
        }
        activeThumb.layer.cornerRadius = 13
        activeThumb.layer.cornerCurve = .continuous
        activeThumb.isUserInteractionEnabled = false
        activeThumb.translatesAutoresizingMaskIntoConstraints = false
        addSubview(activeThumb)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.alignment = .fill
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
        ])

        for (index, mode) in modes.enumerated() {
            let btn = UIButton(type: .system)
            btn.tag = index
            btn.tintColor = .label
            btn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .semibold)
            switch mode {
            case .realtimeStreaming:
                btn.setImage(
                    UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
                    for: .normal
                )
            case .directMultimodal:
                btn.setTitle("直出", for: .normal)
            case .twoStage:
                btn.setTitle("两段", for: .normal)
            }
            btn.addTarget(self, action: #selector(segmentTapped(_:)), for: .touchUpInside)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: segmentWidth).isActive = true
            buttons.append(btn)
            stack.addArrangedSubview(btn)
        }

        let leading = activeThumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3)
        thumbLeadingConstraint = leading
        NSLayoutConstraint.activate([
            activeThumb.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            activeThumb.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            leading,
            activeThumb.widthAnchor.constraint(equalToConstant: segmentWidth),
        ])
        refreshColors()
    }

    func setSelectedMode(_ mode: PipelineMode, animated: Bool) {
        guard let idx = modes.firstIndex(of: mode) else { return }
        selectedIndex = idx
        thumbLeadingConstraint?.constant = 3 + CGFloat(idx) * segmentWidth
        refreshColors()
        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0.35) {
                self.layoutIfNeeded()
            }
        } else {
            layoutIfNeeded()
        }
    }

    @objc private func segmentTapped(_ sender: UIButton) {
        guard sender.tag < modes.count else { return }
        let mode = modes[sender.tag]
        setSelectedMode(mode, animated: true)
        onSelectMode?(mode)
    }

    private func refreshColors() {
        for (idx, btn) in buttons.enumerated() {
            let active = (idx == selectedIndex)
            btn.tintColor = active ? .label : .secondaryLabel
            btn.setTitleColor(active ? .label : .secondaryLabel, for: .normal)
        }
    }
}

// MARK: - Icon B Vector Brand Badge (Isometric Cascading Smoked-to-Frosted Glass Panes)

@MainActor
private final class VoketBrandBadgeView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let boundsRect = rect.insetBy(dx: 0.4, dy: 0.4)
        let tilePath = UIBezierPath(roundedRect: boundsRect, cornerRadius: 5.8)

        ctx.saveGState()
        tilePath.addClip()
        let space = CGColorSpaceCreateDeviceRGB()
        let bgColors = [
            UIColor(red: 0.98, green: 0.985, blue: 0.995, alpha: 1.0).cgColor,
            UIColor(red: 0.90, green: 0.92, blue: 0.95, alpha: 1.0).cgColor,
        ] as CFArray
        if let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: boundsRect.minX, y: boundsRect.minY),
                end: CGPoint(x: boundsRect.maxX, y: boundsRect.maxY),
                options: []
            )
        }
        ctx.restoreGState()

        UIColor(white: 0.0, alpha: 0.10).setStroke()
        tilePath.lineWidth = 0.55
        tilePath.stroke()

        // Draw 3 cascading isometric rhombus panes matching Icon B
        func panePath(center: CGPoint, hw: CGFloat, hh: CGFloat) -> UIBezierPath {
            let top = CGPoint(x: center.x, y: center.y - hh)
            let right = CGPoint(x: center.x + hw, y: center.y)
            let bottom = CGPoint(x: center.x, y: center.y + hh)
            let left = CGPoint(x: center.x - hw, y: center.y)
            let p = UIBezierPath()
            p.move(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2))
            p.addQuadCurve(to: CGPoint(x: (top.x + right.x) / 2, y: (top.y + right.y) / 2), controlPoint: top)
            p.addQuadCurve(to: CGPoint(x: (right.x + bottom.x) / 2, y: (right.y + bottom.y) / 2), controlPoint: right)
            p.addQuadCurve(to: CGPoint(x: (bottom.x + left.x) / 2, y: (bottom.y + left.y) / 2), controlPoint: bottom)
            p.addQuadCurve(to: CGPoint(x: (left.x + top.x) / 2, y: (left.y + top.y) / 2), controlPoint: left)
            p.close()
            return p
        }

        let cx = rect.midX
        let cy = rect.midY
        let hw: CGFloat = 5.8
        let hh: CGFloat = 3.5

        let bottomPane = panePath(center: CGPoint(x: cx - 1.4, y: cy + 2.6), hw: hw, hh: hh)
        UIColor(red: 0.15, green: 0.17, blue: 0.20, alpha: 0.90).setFill()
        bottomPane.fill()

        let midPane = panePath(center: CGPoint(x: cx, y: cy), hw: hw, hh: hh)
        UIColor(red: 0.43, green: 0.47, blue: 0.52, alpha: 0.76).setFill()
        midPane.fill()
        UIColor(white: 1.0, alpha: 0.55).setStroke()
        midPane.lineWidth = 0.4
        midPane.stroke()

        let topPane = panePath(center: CGPoint(x: cx + 1.4, y: cy - 2.6), hw: hw, hh: hh)
        UIColor(red: 0.95, green: 0.97, blue: 0.99, alpha: 0.94).setFill()
        topPane.fill()
        UIColor(white: 1.0, alpha: 0.95).setStroke()
        topPane.lineWidth = 0.5
        topPane.stroke()
    }
}
