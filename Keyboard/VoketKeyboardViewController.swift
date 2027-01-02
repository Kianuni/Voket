import AVFoundation
import UIKit

/// Enables native iOS keyboard click sounds (`UIDevice.current.playInputClick()`) when enabled in Settings.
private final class VoketKeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

@objc(VoketKeyboardViewController)
final class VoketKeyboardViewController: UIInputViewController, UIGestureRecognizerDelegate {
    let capture = WebAudioCapture.shared
    let captureOwnerID = UUID()
    let coordinator = KeyboardDictationCoordinator()
    nonisolated(unsafe) private var hostLifecycleObservers: [NSObjectProtocol] = []

    // Tap-to-toggle + press-and-hold + three-way drag tracking (managed in +Gestures.swift)
    var pressBeganAt: Date?
    var stopOnRelease = false
    var isTrackingHeroHold = false
    var isHandsFreeLocked = false
    var heroTouchStartPoint: CGPoint?
    var activeDragZone: RecordDragZone = .none
    var canAutoSendForActiveHold = false
    var savedLivePreviewText = ""
    var savedLivePreviewIsPlaceholder = true
    var savedLivePreviewSegments: LivePreviewSegments?
    let holdThresholdSeconds: TimeInterval = 0.35

    // Hold-Undo last-utterance voice revision tracking
    var undoHoldTimer: Timer?
    var undoTouchStartPoint: CGPoint?
    var isHoldingUndoToRevise = false
    var isCancellingUndoRevise = false
    let undoHoldThresholdSeconds: TimeInterval = 0.28

    // Spacebar & wide-area horizontal trackpad cursor scrubbing tracking
    var spaceTrackpadHoldTimer: Timer?
    var spaceTouchStartPoint: CGPoint?
    var spaceLastStepX: CGFloat = 0
    var lastTrackpadStepAt: Date = .distantPast
    var isTrackpadMode = false
    var trackpadDidMoveCursor = false
    var trackpadState = CursorTrackpadState(before: nil, after: nil)
    let trackpadStepPoints: CGFloat = 11.0
    var isBackgroundTrackpadPanActive = false

    // Two-stage backspace (0.36s char repeat -> 1.0s clear all before cursor with undo recovery)
    private var backspaceDelayTimer: Timer?
    private var backspaceRepeatTimer: Timer?
    private var backspaceClearAllTimer: Timer?
    private var backspaceDeletedPieces: [String] = []

    // Haptics (pre-warmed Taptic feedback)
    let impactLight = UIImpactFeedbackGenerator(style: .light)
    let impactRigid = UIImpactFeedbackGenerator(style: .rigid)
    let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    let selectionHaptic = UISelectionFeedbackGenerator()
    let notificationHaptic = UINotificationFeedbackGenerator()

    // MARK: - UI Elements (Configured in VoketKeyboardViewController+Layout.swift)

    let brandStack = UIStackView()
    let brandGlyphView = VoketBrandBadgeView()
    let brandTitleLabel = UILabel()
    let globeTopButton = UIButton(type: .custom)
    let modePill = VoketModePill()
    let dismissButton = UIButton(type: .custom)

    let topCaptionLabel = UILabel()
    let retryPillButton = ExpandedHitButton(type: .custom)
    let recoveryPillStack = UIStackView()
    let recoveryInsertButton = ExpandedHitButton(type: .custom)
    let recoveryCopyButton = ExpandedHitButton(type: .custom)
    var captionTrailingToModePill: NSLayoutConstraint?
    var captionTrailingToRetryPill: NSLayoutConstraint?
    var captionTrailingToRecoveryPill: NSLayoutConstraint?
    var captionTrailingToDismiss: NSLayoutConstraint?
    var isShowingErrorCaption = false
    var isCompactWidthLayout: Bool?
    var isPrimaryCommitReturnKey = false
    var activeExternalMicDisplay: ExternalMicDisplay?
    var transientCaptionTimer: Timer?
    let livePreviewCard = UIView()
    let livePreviewDot = UIView()
    let liveLockIconView = UIImageView()
    let livePreviewLabel = UILabel()
    let liveRightMetaStack = UIStackView()
    let liveMicBadgeStack = UIStackView()
    let liveMicBadgeIcon = UIImageView()
    let liveMicBadgeLabel = UILabel()
    let liveTimerLabel = UILabel()

    let undoButton = UIButton(type: .custom)
    let spaceButton = ExpandedHitButton(type: .custom)
    let cancelButton = UIButton(type: .custom)

    let haloRingView = UIView()
    let recordButton = UIButton(type: .custom)
    let micIconView = UIImageView()
    let insideWaveformView = WaveformBarsView()
    let processingStack = UIStackView()
    let recordSpinner = UIActivityIndicatorView(style: .medium)
    let processingCancelLabel = UILabel()

    let backspaceButton = UIButton(type: .custom)
    let returnButton = UIButton(type: .custom)

    // MARK: - Lifecycle

    override func loadView() {
        inputView = VoketKeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    deinit {
        for observer in hostLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        coordinator.reloadActiveSettings()
        configureUI()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.refreshLayerBorders()
        }
        let center = NotificationCenter.default
        hostLifecycleObservers = [
            center.addObserver(forName: .NSExtensionHostWillResignActive, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleHostResignOrBackground()
                }
            },
            center.addObserver(forName: .NSExtensionHostDidEnterBackground, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleHostResignOrBackground()
                }
            },
        ]
        wireCoordinatorCallbacks()
        attachSharedCapture()
        updateUI(statusMessage: nil, animated: false)
    }

    private func handleHostResignOrBackground() {
        let wasCapturing = (capture.activeOwnerID == captureOwnerID) && capture.isCapturing
        guard wasCapturing else { return }
        stopRecordingDotPulse()
        resetHeroDragState()
        isHandsFreeLocked = false
        isHoldingUndoToRevise = false
        isCancellingUndoRevise = false
        applyHoldUndoActiveStyle(active: false)
        activeExternalMicDisplay = nil
        _ = coordinator.handleHostWillResignActive(isCapturing: true)
        capture.stop(immediate: true, ownerID: captureOwnerID)
    }

    func safeDocumentIdentifier() -> UUID? {
        SafeDocumentIdentifier.read(from: textDocumentProxy)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        attachSharedCapture()
        let settings = coordinator.reloadActiveSettings()
        modePill.setSelectedMode(settings.pipelineMode, animated: false)
        refreshDynamicReturnKey()
        globeTopButton.isHidden = !needsInputModeSwitchKey
        if coordinator.phase == .idle {
            updateIdleHint()
            updateUtilityButtons()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prewarmStandby()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyCompactWidthMetricsIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        transientCaptionTimer?.invalidate()
        transientCaptionTimer = nil
        stopBackspaceTimers()
        stopUndoHoldTimer()
        stopSpaceTrackpadTimer()
        if isTrackpadMode {
            exitTrackpadMode()
        }
        isHoldingUndoToRevise = false
        isCancellingUndoRevise = false
        isHandsFreeLocked = false
        activeExternalMicDisplay = nil
        stopRecordingDotPulse()
        resetHeroDragState()
        applyHoldUndoActiveStyle(active: false)
        let wasCapturing = (capture.activeOwnerID == captureOwnerID) && capture.isCapturing
        coordinator.handleViewWillDisappear(isCapturing: wasCapturing)
        capture.releaseOwnership(ownerID: captureOwnerID)
        if MemoryWatchdogPolicy.shouldReleaseIdleEngine(
            footprintMB: ProcessMemorySampler.currentPhysicalFootprintMB(),
            isCapturing: capture.isCapturing,
            phase: coordinator.phase
        ) {
            coordinator.handleMemoryWarning()
            capture.releaseForMemoryWarning()
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        coordinator.handleMemoryWarning()
        if coordinator.phase == .idle && !capture.isCapturing {
            capture.releaseForMemoryWarning()
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        globeTopButton.isHidden = !needsInputModeSwitchKey
        refreshDynamicReturnKey()
        if isTrackpadMode {
            syncTrackpadPreviewFromProxyIfSettled()
            return
        }
        if coordinator.phase == .idle {
            if coordinator.pendingBlockedRecoveryText != nil {
                updateUI(animated: false)
                return
            }
            if transientCaptionTimer != nil {
                let hasSelection = currentSelectedText() != nil
                let rawRestoreInvalidated = coordinator.pendingRawRestore != nil && !coordinator.canExecuteRawRestore(
                    documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
                    selectedText: currentSelectedText(),
                    currentDocumentIdentifier: safeDocumentIdentifier()
                )
                let hasUrgentIdleState = !hasFullAccess
                    || AVAudioApplication.shared.recordPermission != .granted
                    || coordinator.failedVault.peekValidMeta() != nil
                if hasSelection || rawRestoreInvalidated || hasUrgentIdleState {
                    updateIdleHint()
                }
                updateUtilityButtons()
                return
            }
            updateIdleHint()
            updateUtilityButtons()
        }
    }

    private func prewarmStandby() {
        guard view.window != nil, capture.activeOwnerID == captureOwnerID else { return }
        let micGranted = AVAudioApplication.shared.recordPermission == .granted
        if hasFullAccess && micGranted {
            capture.prewarmEngine(ownerID: captureOwnerID)
        }
        coordinator.prewarmStandbyIfAllowed(
            hasFullAccess: hasFullAccess,
            hasMicPermission: micGranted
        )
    }

    // MARK: - Coordinator & Capture Wiring

    private func wireCoordinatorCallbacks() {
        coordinator.insertionContextProvider = { [weak self] in
            guard let self else {
                return (hasWindow: false, isSecureTextEntry: false, currentKeyboardTypeRawValue: nil)
            }
            return (
                hasWindow: self.view.window != nil,
                isSecureTextEntry: self.textDocumentProxy.isSecureTextEntry == true,
                currentKeyboardTypeRawValue: self.textDocumentProxy.keyboardType?.rawValue
            )
        }

        coordinator.textContextProvider = { [weak self] in
            guard let self else {
                return (documentContextBeforeInput: nil, returnKeyTypeRawValue: nil)
            }
            return (
                documentContextBeforeInput: self.textDocumentProxy.documentContextBeforeInput,
                returnKeyTypeRawValue: self.textDocumentProxy.returnKeyType?.rawValue
            )
        }

        coordinator.targetIdentityProvider = { [weak self] in
            guard let self else {
                return (documentIdentifier: nil, selectedText: nil)
            }
            return (
                documentIdentifier: self.safeDocumentIdentifier(),
                selectedText: self.currentSelectedText()
            )
        }

        coordinator.onPhaseChanged = { [weak self] newPhase in
            guard let self else { return }
            switch newPhase {
            case .loading, .idle:
                self.savedLivePreviewSegments = nil
                self.activeExternalMicDisplay = nil
                self.isHandsFreeLocked = false
                self.resetHeroDragState()
                self.liveTimerLabel.textColor = self.mutedCaptionColor
                self.updateLiveMicBadge()
            case .startingMic:
                self.savedLivePreviewSegments = nil
                self.activeExternalMicDisplay = nil
                self.liveTimerLabel.text = "00:00"
                self.liveTimerLabel.textColor = self.mutedCaptionColor
                self.updateUI(statusMessage: nil, animated: true)
            case .recording:
                self.impactRigid.impactOccurred(intensity: 0.72)
                self.updateUI(statusMessage: nil, animated: true)
            case .processing:
                self.activeExternalMicDisplay = nil
                self.isHandsFreeLocked = false
                self.resetHeroDragState()
                self.liveTimerLabel.text = ""
                self.liveTimerLabel.textColor = self.mutedCaptionColor
                self.modePill.setSelectedMode(self.coordinator.activeSettings.pipelineMode, animated: false)
                self.updateUI(statusMessage: nil, animated: true)
            }
        }

        coordinator.onLivePreviewChanged = { [weak self] text, isPlaceholder in
            guard let self else { return }
            self.savedLivePreviewText = text
            self.savedLivePreviewIsPlaceholder = isPlaceholder
            if isPlaceholder || self.savedLivePreviewSegments?.combinedText != text {
                self.savedLivePreviewSegments = nil
            }
            self.renderLivePreview()
        }

        coordinator.onLivePreviewSegmentsChanged = { [weak self] segments in
            guard let self else { return }
            self.savedLivePreviewSegments = segments
            self.savedLivePreviewText = segments.combinedText
            self.savedLivePreviewIsPlaceholder = false
            self.renderLivePreview()
        }

        coordinator.onRecordingDurationChanged = { [weak self] seconds in
            self?.updateRecordingStage(seconds: seconds)
        }

        coordinator.onAudioLevelChanged = { [weak self] rms in
            guard let self else { return }
            self.insideWaveformView.update(rms: rms)
            self.updateHaloScale(rms: rms)
        }

        coordinator.onRequestStopCapture = { [weak self] immediate in
            guard let self else { return }
            self.capture.stop(immediate: immediate, ownerID: self.captureOwnerID)
        }

        coordinator.onCompletion = { [weak self] effect in
            guard let self else { return }
            self.isHandsFreeLocked = false
            self.isHoldingUndoToRevise = false
            self.isCancellingUndoRevise = false
            self.applyHoldUndoActiveStyle(active: false)
            self.resetHeroDragState()
            switch effect {
            case .insertedText(let text, let autoSubmitReturn, let statusMessage, let autoDismissAfter):
                self.textDocumentProxy.insertText(text)
                if autoSubmitReturn {
                    self.textDocumentProxy.insertText("\n")
                }
                self.notificationHaptic.notificationOccurred(.success)
                self.updateUI(statusMessage: statusMessage, isError: false, animated: true, autoDismissAfter: autoDismissAfter)

            case .replaceTrailingText(let expectedSuffix, let replacement, let statusMessage, let autoDismissAfter):
                if self.deleteVerifiedSuffix(expectedSuffix) {
                    if !replacement.isEmpty {
                        self.textDocumentProxy.insertText(replacement)
                    }
                    self.coordinator.recordTrailingReplacementApplied(
                        newText: replacement,
                        replacedSuffix: expectedSuffix,
                        documentIdentifier: self.safeDocumentIdentifier()
                    )
                    self.notificationHaptic.notificationOccurred(.success)
                    self.updateUI(statusMessage: statusMessage, isError: false, animated: true, autoDismissAfter: autoDismissAfter)
                } else {
                    self.notificationHaptic.notificationOccurred(.warning)
                    self.updateUI(statusMessage: VoketL10n.tr("keyboard.notice.cursor_moved"), isError: false, animated: true, autoDismissAfter: 3.2)
                }

            case .deletedSelection(let statusMessage, let autoDismissAfter):
                self.textDocumentProxy.deleteBackward()
                self.notificationHaptic.notificationOccurred(.success)
                self.updateUI(statusMessage: statusMessage, isError: false, animated: true, autoDismissAfter: autoDismissAfter)

            case .blockedByTargetSwitch(let showNotice):
                if showNotice {
                    self.updateUI(statusMessage: VoketL10n.tr("keyboard.notice.field_switched"), isError: false, animated: true)
                } else {
                    self.updateUI(animated: false)
                }

            case .statusNotice(let message, let isError, let autoDismissAfter):
                if isError {
                    self.notificationHaptic.notificationOccurred(.error)
                }
                self.updateUI(statusMessage: message, isError: isError, animated: true, autoDismissAfter: autoDismissAfter)

            case .cancelledToIdle:
                self.updateIdleHint()
            }
            self.prewarmStandby()
        }
    }

    private func attachSharedCapture() {
        capture.attach(
            to: view,
            ownerID: captureOwnerID,
            onReady: { [weak self] in
                guard let self else { return }
                let wasLoading = (self.coordinator.phase == .loading)
                let shouldAutoStart = self.coordinator.markCaptureReady()
                if wasLoading {
                    self.updateUI(animated: false)
                    self.updateIdleHint()
                }
                if shouldAutoStart {
                    self.beginRecording(trailingReplaceTarget: nil)
                } else if self.view.window != nil && self.hasFullAccess && AVAudioApplication.shared.recordPermission == .granted {
                    self.capture.prewarmEngine(ownerID: self.captureOwnerID)
                }
            },
            onStarted: { [weak self] micLabel in
                guard let self else { return }
                self.activeExternalMicDisplay = AudioInputDisplay.externalDisplay(for: micLabel)
                self.updateLiveMicBadge()
                self.coordinator.noteCaptureStarted()
            },
            onAudio: { [weak self] chunk, rms in
                self?.coordinator.appendCapturedAudio(chunk, rms: rms)
            },
            onEnded: { [weak self] reason in
                guard let self else { return }
                self.insideWaveformView.reset()
                self.haloRingView.transform = .identity
                let mapped: CaptureEndKind
                switch reason {
                case .stoppedByUser:
                    // Fire stop haptic strictly after mic capture + post-roll finishes so the tap motor is never recorded
                    if self.coordinator.phase != .idle {
                        self.impactLight.impactOccurred()
                    }
                    mapped = .stoppedByUser
                case .interrupted(let detail):
                    mapped = .interrupted(detail)
                case .failed(let detail):
                    mapped = .failed(detail)
                }
                self.coordinator.handleCaptureEnded(mapped)
            }
        )
        // Instant 0 ms ready when reusing the already-warm singleton WKWebView across keyboard opens
        if capture.isReady {
            _ = coordinator.markCaptureReady()
        }
    }

    // MARK: - Mode Switcher & Recording Entry

    func handleModeCycle() {
        let nextMode = ProviderCatalog.nextKeyboardMode(for: coordinator.activeSettings)
        guard let updated = coordinator.switchMode(
            nextMode,
            hasFullAccess: hasFullAccess,
            hasMicPermission: AVAudioApplication.shared.recordPermission == .granted
        ) else { return }
        impactLight.impactOccurred()
        modePill.setSelectedMode(updated.pipelineMode, animated: true)
        updateUI(statusMessage: updated.shortStatusBadge, isError: false, animated: true, autoDismissAfter: 2.0)
    }

    @objc func cancelRecordingTapped() {
        guard coordinator.phase == .recording || coordinator.phase == .startingMic else { return }
        impactLight.impactOccurred()
        coordinator.discardRecording()
    }

    func currentSelectedText() -> String? {
        guard let selected = textDocumentProxy.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty
        else { return nil }
        return selected
    }

    func beginRecording(trailingReplaceTarget: String?) {
        let settings = coordinator.reloadActiveSettings()
        modePill.setSelectedMode(settings.pipelineMode, animated: false)

        guard hasFullAccess else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.full_access"), isError: true, animated: false)
            return
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.mic_permission"), isError: true, animated: false)
            return
        }

        guard settings.hasValidASREndpoint else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.missing_endpoint"), isError: true, animated: false)
            return
        }

        let keys = coordinator.configStore.resolvedAPIKeys(for: settings)
        guard !keys.asrKey.isEmpty else {
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.missing_key", settings.asrShortVendorName), isError: true, animated: false)
            return
        }

        guard capture.isReady else {
            attachSharedCapture()
            coordinator.pendingAutoStartAfterCaptureReady = true
            updateUI(statusMessage: VoketL10n.tr("keyboard.status.waking"), animated: false)
            return
        }

        insideWaveformView.reset()
        haloRingView.transform = .identity

        do {
            try coordinator.prepareToStartRecording(
                selectedText: trailingReplaceTarget == nil ? currentSelectedText() : nil,
                targetKeyboardTypeRawValue: textDocumentProxy.keyboardType?.rawValue,
                trailingReplaceTarget: trailingReplaceTarget
            )
            // Kick off JS RemoteIO mic start immediately before triggering haptic IPC
            capture.start(ownerID: captureOwnerID)
            impactLight.impactOccurred()
        } catch {
            notificationHaptic.notificationOccurred(.error)
            updateUI(statusMessage: error.localizedDescription, isError: true, animated: false)
        }
    }

    func finishRecordingAndSubmit() {
        coordinator.noteStopInitiated()
        capture.stop(immediate: false, ownerID: captureOwnerID)
    }

    // MARK: - Bottom Dock Actions

    /// Deletes `expectedSuffix` only when the live text immediately before the caret matches verbatim,
    /// safely handling both standard grapheme clusters and multi-scalar ZWJ emoji sequences.
    @discardableResult
    func deleteVerifiedSuffix(_ expectedSuffix: String) -> Bool {
        guard !expectedSuffix.isEmpty else { return true }
        guard let before = textDocumentProxy.documentContextBeforeInput,
              before.hasSuffix(expectedSuffix)
        else {
            return false
        }
        let targetPrefix = String(before.dropLast(expectedSuffix.count))
        let maxSteps = max(expectedSuffix.count, expectedSuffix.unicodeScalars.count)
        for _ in 0..<expectedSuffix.count {
            textDocumentProxy.deleteBackward()
        }
        var extraSteps = expectedSuffix.count
        while extraSteps < maxSteps,
              let nowBefore = textDocumentProxy.documentContextBeforeInput,
              nowBefore.count > targetPrefix.count,
              nowBefore.hasPrefix(targetPrefix) {
            textDocumentProxy.deleteBackward()
            extraSteps += 1
        }
        return true
    }

    @objc func undoTapped() {
        guard let command = coordinator.consumeVerifiedUndo(
            documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
            selectedText: currentSelectedText(),
            currentDocumentIdentifier: safeDocumentIdentifier()
        ) else { return }

        switch command {
        case .deleteText(let expectedSuffix):
            if deleteVerifiedSuffix(expectedSuffix) {
                UIDevice.current.playInputClick()
                impactLight.impactOccurred()
                updateUI(statusMessage: VoketL10n.tr("keyboard.status.undone"), animated: true, autoDismissAfter: 2.0)
            } else {
                notificationHaptic.notificationOccurred(.warning)
                updateUI(statusMessage: VoketL10n.tr("keyboard.status.undo_cursor_moved"), isError: false, animated: true, autoDismissAfter: 2.4)
            }
        case .replaceText(let expectedSuffix, let restoreText):
            if deleteVerifiedSuffix(expectedSuffix) {
                textDocumentProxy.insertText(restoreText)
                UIDevice.current.playInputClick()
                impactLight.impactOccurred()
                updateUI(statusMessage: VoketL10n.tr("keyboard.status.restored_original"), animated: true, autoDismissAfter: 2.2)
            } else {
                notificationHaptic.notificationOccurred(.warning)
                updateUI(statusMessage: VoketL10n.tr("keyboard.status.undo_cursor_moved"), isError: false, animated: true, autoDismissAfter: 2.4)
            }
        case .insertText(let text):
            UIDevice.current.playInputClick()
            impactLight.impactOccurred()
            textDocumentProxy.insertText(text)
            updateUI(statusMessage: VoketL10n.tr("keyboard.status.restored"), animated: true, autoDismissAfter: 2.0)
        case .contextMismatch:
            notificationHaptic.notificationOccurred(.warning)
            updateUI(statusMessage: VoketL10n.tr("keyboard.status.undo_cursor_moved"), isError: false, animated: true, autoDismissAfter: 2.4)
        }
    }

    @objc func returnButtonTapped() {
        UIDevice.current.playInputClick()
        impactLight.impactOccurred()
        textDocumentProxy.insertText("\n")
        let hadTransientAction = (coordinator.pendingRawRestore != nil || coordinator.pendingBlockedRecoveryText != nil)
        coordinator.clearPendingBlockedRecovery()
        coordinator.clearUndo()
        if hadTransientAction {
            updateIdleHint()
        } else {
            updateUtilityButtons()
        }
    }

    @objc func dismissKeyboardTapped() {
        guard coordinator.phase == .idle || coordinator.phase == .loading else { return }
        impactLight.impactOccurred()
        dismissKeyboard()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard !isTrackpadMode, coordinator.phase == .idle else { return false }
        var candidate: UIView? = touch.view
        while let current = candidate {
            if current is UIControl {
                return false
            }
            candidate = current.superview
        }
        return true
    }

    @objc func retryCaptionTapped() {
        guard coordinator.phase == .idle else { return }
        if coordinator.pendingRawRestore != nil {
            if let restored = coordinator.consumeVerifiedRawRestore(
                documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
                selectedText: currentSelectedText(),
                currentDocumentIdentifier: safeDocumentIdentifier()
            ) {
                if deleteVerifiedSuffix(restored.insertedText) {
                    textDocumentProxy.insertText(restored.rawText)
                    coordinator.recordRawRestoreApplied(
                        rawText: restored.rawText,
                        previousPolishedText: restored.insertedText,
                        documentIdentifier: safeDocumentIdentifier()
                    )
                    impactLight.impactOccurred()
                    updateUI(
                        statusMessage: VoketL10n.tr("keyboard.status.restored_raw"),
                        isError: false,
                        animated: true,
                        autoDismissAfter: 2.2
                    )
                } else {
                    notificationHaptic.notificationOccurred(.warning)
                    updateUI(
                        statusMessage: VoketL10n.tr("keyboard.status.undo_cursor_moved"),
                        isError: false,
                        animated: true,
                        autoDismissAfter: 2.4
                    )
                }
            } else {
                notificationHaptic.notificationOccurred(.warning)
                updateUI(
                    statusMessage: VoketL10n.tr("keyboard.status.undo_cursor_moved"),
                    isError: false,
                    animated: true,
                    autoDismissAfter: 2.4
                )
            }
            return
        }
        _ = triggerSavedRetryIfAvailable()
    }

    @objc func retryButtonTapped() {
        guard coordinator.phase == .idle else { return }
        _ = triggerSavedRetryIfAvailable()
    }

    @objc func recoveryInsertTapped() {
        guard coordinator.phase == .idle,
              textDocumentProxy.isSecureTextEntry != true,
              let text = coordinator.consumeBlockedRecoveryText(),
              !text.isEmpty
        else { return }
        UIDevice.current.playInputClick()
        impactLight.impactOccurred()
        textDocumentProxy.insertText(text)
        coordinator.recordManualInsertionUndo(text, documentIdentifier: safeDocumentIdentifier())
        updateUI(statusMessage: VoketL10n.tr("keyboard.status.inserted"), isError: false, animated: true, autoDismissAfter: 2.0)
    }

    @objc func recoveryCopyTapped() {
        guard coordinator.phase == .idle,
              let text = coordinator.consumeBlockedRecoveryText(),
              !text.isEmpty
        else { return }
        UIPasteboard.general.string = text
        impactLight.impactOccurred()
        updateUI(statusMessage: VoketL10n.tr("keyboard.status.copied"), isError: false, animated: true, autoDismissAfter: 2.0)
    }

    @discardableResult
    private func triggerSavedRetryIfAvailable() -> Bool {
        let started = coordinator.retrySavedRecording(
            fallbackSelectedText: currentSelectedText(),
            targetKeyboardTypeRawValue: textDocumentProxy.keyboardType?.rawValue
        )
        if started {
            if coordinator.phase == .processing {
                impactLight.impactOccurred()
            }
        } else {
            updateIdleHint()
        }
        return started
    }

    @objc func spaceTapped() {
        guard coordinator.phase == .idle else { return }
        UIDevice.current.playInputClick()
        impactLight.impactOccurred()
        textDocumentProxy.insertText(" ")
        let hadTransientAction = (coordinator.pendingRawRestore != nil || coordinator.pendingBlockedRecoveryText != nil)
        coordinator.clearPendingBlockedRecovery()
        coordinator.clearUndo()
        if hadTransientAction {
            updateIdleHint()
        } else {
            updateUtilityButtons()
        }
    }

    @objc func backspaceTouchDown() {
        stopBackspaceTimers()
        backspaceDeletedPieces.removeAll(keepingCapacity: true)

        guard textDocumentProxy.hasText else { return }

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

    @objc func backspaceTouchUp() {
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
        UIDevice.current.playInputClick()
        let hadTransientAction = (coordinator.pendingRawRestore != nil || coordinator.pendingBlockedRecoveryText != nil)
        coordinator.clearPendingBlockedRecovery()
        coordinator.noteSingleBackspace()
        if hadTransientAction {
            updateIdleHint()
        } else {
            updateUtilityButtons()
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
        guard coordinator.phase == .idle else {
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

            if textDocumentProxy.documentContextBeforeInput == before {
                break
            }
        }

        let fullCleared = KeyboardUndoAction.reconstructClearedText(
            remainingChunks: remainingChunks,
            deletedPieces: backspaceDeletedPieces
        )
        backspaceDeletedPieces.removeAll(keepingCapacity: false)
        guard !fullCleared.isEmpty else { return }

        impactMedium.impactOccurred()
        coordinator.recordClearAllUndo(fullCleared, documentIdentifier: safeDocumentIdentifier())
        updateUI(statusMessage: VoketL10n.tr("keyboard.status.cleared_before_cursor"), isError: false, animated: true, autoDismissAfter: 3.4)
    }

    private func stopBackspaceTimers() {
        backspaceDelayTimer?.invalidate()
        backspaceDelayTimer = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
        backspaceClearAllTimer?.invalidate()
        backspaceClearAllTimer = nil
    }
}
