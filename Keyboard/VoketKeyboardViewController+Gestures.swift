import AVFoundation
import UIKit

// MARK: - Three-Way Hero Drag, Hold-Undo Last-Utterance Revision & Spacebar Trackpad

extension VoketKeyboardViewController {
    // MARK: - Hero Record Button (Tap Toggle / Hold Talk / Left Cancel / Up Lock / Right Auto-Send)

    @objc func recordTouchDown(_ sender: UIButton, forEvent event: UIEvent?) {
        if !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.12) {
                self.recordButton.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            }
        }
        switch coordinator.phase {
        case .loading:
            return
        case .processing:
            impactLight.impactOccurred()
            coordinator.cancelInFlightProcessing()
            return
        case .recording, .startingMic:
            stopOnRelease = true
            isTrackingHeroHold = false
            return
        case .idle:
            if isTrackpadMode {
                exitTrackpadMode()
            }
            stopOnRelease = false
            isHandsFreeLocked = false
            activeDragZone = .none
            pressBeganAt = Date()
            heroTouchStartPoint = event?.allTouches?.first?.location(in: view)
            canAutoSendForActiveHold = AutoSendPolicy.isEligible(
                returnKeyTypeRawValue: textDocumentProxy.returnKeyType?.rawValue,
                hasSelection: currentSelectedText() != nil
            )
            isTrackingHeroHold = true
            impactRigid.prepare()
            selectionHaptic.prepare()
            beginRecording(trailingReplaceTarget: nil)
            if coordinator.phase != .startingMic && coordinator.phase != .recording {
                isTrackingHeroHold = false
                canAutoSendForActiveHold = false
                heroTouchStartPoint = nil
            }
        }
    }

    @objc func recordTouchDrag(_ sender: UIButton, forEvent event: UIEvent?) {
        guard isTrackingHeroHold,
              !isHandsFreeLocked,
              coordinator.phase == .recording || coordinator.phase == .startingMic,
              let start = heroTouchStartPoint,
              let current = event?.allTouches?.first?.location(in: view)
        else { return }

        let dx = current.x - start.x
        let dy = current.y - start.y
        let feedback = RecordDragEvaluator.computeDragFeedback(
            dx: dx,
            dy: dy,
            canAutoSend: canAutoSendForActiveHold,
            currentZone: activeDragZone
        )

        if feedback.zone == .lock {
            isHandsFreeLocked = true
            isTrackingHeroHold = false
            canAutoSendForActiveHold = false
            activeDragZone = .none
            restoreRecordButtonScale()
            applyDragZoneVisuals(.none, animated: true)
            impactRigid.impactOccurred(intensity: 0.8)
            updateUI(animated: true)
            return
        }

        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if !reduceMotion {
            recordButton.transform = CGAffineTransform(translationX: feedback.heroOffsetX, y: feedback.heroOffsetY)
                .scaledBy(x: 0.96, y: 0.96)
        }

        // Progressive upward lock affordance: smoothly crossfade recording dot -> translucent lock icon before snapping
        if feedback.lockProximity > 0 && feedback.zone == .none {
            stopRecordingDotPulse()
            livePreviewDot.alpha = max(0, 1.0 - feedback.lockProximity * 1.1)
            liveLockIconView.tintColor = mutedCaptionColor
            liveLockIconView.alpha = 0.25 + feedback.lockProximity * 0.65
            if !reduceMotion {
                let s = 0.85 + feedback.lockProximity * 0.22
                liveLockIconView.transform = CGAffineTransform(scaleX: s, y: s)
            }
        } else if feedback.zone == .none && liveLockIconView.alpha > 0 && !isHandsFreeLocked {
            liveLockIconView.alpha = 0
            liveLockIconView.transform = .identity
            if coordinator.phase == .recording {
                livePreviewDot.backgroundColor = .label
                livePreviewDot.alpha = 1.0
                startRecordingDotPulse()
            } else {
                livePreviewDot.backgroundColor = mutedCaptionColor
                livePreviewDot.alpha = 0.45
            }
        }

        // Continuous proximity approach feedback on Cancel & symmetric Return targets before latching
        if feedback.zone != activeDragZone {
            activeDragZone = feedback.zone
            switch feedback.zone {
            case .cancel, .autoSend:
                impactLight.impactOccurred()
            case .none:
                selectionHaptic.selectionChanged()
            case .lock:
                break
            }
            applyDragZoneVisuals(feedback.zone, animated: true)
        } else if feedback.zone == .none {
            if !reduceMotion {
                let cancelScale = 1.0 + feedback.cancelProximity * 0.10
                cancelButton.transform = CGAffineTransform(scaleX: cancelScale, y: cancelScale)
                if canAutoSendForActiveHold {
                    let returnScale = 1.0 + feedback.autoSendProximity * 0.10
                    returnButton.transform = CGAffineTransform(translationX: RecordDragEvaluator.symmetricReturnInwardOffsetX, y: 0)
                        .scaledBy(x: returnScale, y: returnScale)
                    returnButton.alpha = 0.55 + feedback.autoSendProximity * 0.35
                }
            }
        }
    }

    @objc func recordTouchUp() {
        restoreRecordButtonScale()
        guard coordinator.phase == .recording || coordinator.phase == .startingMic else {
            resetHeroDragState()
            return
        }

        if isHandsFreeLocked && !stopOnRelease {
            // Finger lifted right after upward Slide-to-Lock: stay in hands-free recording
            heroTouchStartPoint = nil
            pressBeganAt = nil
            return
        }

        if stopOnRelease {
            resetHeroDragState()
            finishRecordingAndSubmit()
            return
        }

        let latchedZone = activeDragZone
        let heldDuration = pressBeganAt.map { Date().timeIntervalSince($0) } ?? 0
        resetHeroDragState()

        switch latchedZone {
        case .cancel:
            impactLight.impactOccurred()
            coordinator.discardRecording()
        case .autoSend:
            coordinator.autoSubmitReturnOnCompletion = true
            finishRecordingAndSubmit()
        case .none, .lock:
            if heldDuration >= holdThresholdSeconds {
                finishRecordingAndSubmit()
            } else {
                // Quick tap (< 0.35s) enters hands-free tap-to-toggle mode; hide the right-side auto-send target cue
                updateUI(animated: true)
            }
        }
    }

    @objc func recordTouchCancel() {
        restoreRecordButtonScale()
        guard coordinator.phase == .recording || coordinator.phase == .startingMic else {
            resetHeroDragState()
            return
        }
        let latchedZone = activeDragZone
        let heldDuration = pressBeganAt.map { Date().timeIntervalSince($0) } ?? 0
        let wasLocked = isHandsFreeLocked
        resetHeroDragState()

        if latchedZone == .cancel {
            coordinator.discardRecording()
            return
        }
        if wasLocked {
            isHandsFreeLocked = true
            return
        }
        if heldDuration >= holdThresholdSeconds {
            finishRecordingAndSubmit()
        } else {
            updateUI(animated: true)
        }
    }

    func resetHeroDragState() {
        pressBeganAt = nil
        stopOnRelease = false
        isTrackingHeroHold = false
        canAutoSendForActiveHold = false
        heroTouchStartPoint = nil
        if activeDragZone != .none {
            activeDragZone = .none
            applyDragZoneVisuals(.none, animated: false)
        }
    }

    private func restoreRecordButtonScale() {
        if UIAccessibility.isReduceMotionEnabled {
            recordButton.transform = .identity
        } else {
            UIView.animate(withDuration: 0.18, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0.4) {
                self.recordButton.transform = .identity
            }
        }
    }

    func applyDragZoneVisuals(_ zone: RecordDragZone, animated: Bool) {
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let apply = {
            switch zone {
            case .cancel:
                self.cancelButton.backgroundColor = .systemRed
                self.cancelButton.tintColor = .white
                self.cancelButton.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 1.16, y: 1.16)
                self.resetReturnDragCueStyle()
                self.livePreviewCard.layer.borderColor = UIColor.systemRed.withAlphaComponent(0.45).cgColor
                self.livePreviewLabel.attributedText = nil
                self.livePreviewLabel.text = VoketL10n.tr("keyboard.drag.cancel")
                self.livePreviewLabel.textColor = .systemRed

            case .autoSend:
                self.resetCancelDragCueStyle()
                self.returnButton.alpha = 1.0
                self.returnButton.backgroundColor = self.primaryInkBackground
                self.returnButton.tintColor = self.primaryInkForeground
                let inwardShift = CGAffineTransform(translationX: RecordDragEvaluator.symmetricReturnInwardOffsetX, y: 0)
                self.returnButton.transform = reduceMotion ? inwardShift : inwardShift.scaledBy(x: 1.16, y: 1.16)
                self.livePreviewCard.layer.borderColor = self.primaryInkBackground.withAlphaComponent(0.35).cgColor
                self.livePreviewLabel.attributedText = nil
                self.livePreviewLabel.text = AutoSendPolicy.actionCaption(for: self.textDocumentProxy.returnKeyType?.rawValue)
                self.livePreviewLabel.textColor = .label

            case .none, .lock:
                self.resetCancelDragCueStyle()
                self.resetReturnDragCueStyle()
                self.livePreviewCard.layer.borderColor = self.subtleBorderColor.cgColor
                self.renderLivePreview()
            }
        }

        if animated && !reduceMotion {
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                usingSpringWithDamping: 0.78,
                initialSpringVelocity: 0.35,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: apply
            )
        } else {
            apply()
        }
    }

    func resetCancelDragCueStyle() {
        cancelButton.backgroundColor = frostedKeyFill
        cancelButton.tintColor = .label
        cancelButton.transform = .identity
    }

    func resetReturnDragCueStyle() {
        returnButton.backgroundColor = frostedKeyFill
        returnButton.tintColor = .label
        let showCue = (coordinator.phase == .startingMic || coordinator.phase == .recording)
            && isTrackingHeroHold
            && canAutoSendForActiveHold
            && !isHandsFreeLocked
        returnButton.transform = showCue
            ? CGAffineTransform(translationX: RecordDragEvaluator.symmetricReturnInwardOffsetX, y: 0)
            : .identity
        returnButton.alpha = showCue ? 0.55 : ((coordinator.phase == .idle || coordinator.phase == .loading) && !isTrackpadMode ? 1.0 : 0.0)
    }

    // MARK: - Hold Undo to Voice-Revise Last Utterance (Short Tap = Undo, Hold >= 0.28s = Revise)

    @objc func undoTouchDown(_ sender: UIButton, forEvent event: UIEvent?) {
        stopUndoHoldTimer()
        guard coordinator.phase == .idle, coordinator.lastUndoAction != nil else { return }
        undoTouchStartPoint = event?.allTouches?.first?.location(in: view)
        isHoldingUndoToRevise = false
        isCancellingUndoRevise = false

        let target = coordinator.resolvableLastUtteranceForRevision(
            documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
            hasSelection: currentSelectedText() != nil
        )
        guard target != nil else { return }

        impactRigid.prepare()
        undoHoldTimer = Timer.scheduledTimer(withTimeInterval: undoHoldThresholdSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.activateHoldUndoRevision()
            }
        }
    }

    private func activateHoldUndoRevision() {
        stopUndoHoldTimer()
        guard coordinator.phase == .idle,
              let target = coordinator.resolvableLastUtteranceForRevision(
                  documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
                  hasSelection: currentSelectedText() != nil
              )
        else { return }

        isHoldingUndoToRevise = true
        isCancellingUndoRevise = false
        beginRecording(trailingReplaceTarget: target)
        if coordinator.phase == .startingMic || coordinator.phase == .recording {
            applyHoldUndoActiveStyle(active: true)
            updateUI(animated: true)
        } else {
            isHoldingUndoToRevise = false
        }
    }

    @objc func undoTouchDrag(_ sender: UIButton, forEvent event: UIEvent?) {
        guard isHoldingUndoToRevise,
              coordinator.phase == .recording || coordinator.phase == .startingMic,
              let start = undoTouchStartPoint,
              let current = event?.allTouches?.first?.location(in: view)
        else { return }

        let dx = current.x - start.x
        let dy = current.y - start.y
        let cancelling = RecordDragEvaluator.evaluateHoldUndoCancel(
            dx: dx,
            dy: dy,
            isCurrentlyCancelling: isCancellingUndoRevise
        )
        guard cancelling != isCancellingUndoRevise else { return }
        isCancellingUndoRevise = cancelling
        impactLight.impactOccurred()
        applyDragZoneVisuals(cancelling ? .cancel : .none, animated: true)
    }

    @objc func undoTouchUpInside() {
        finishUndoTouch(inside: true)
    }

    @objc func undoTouchUpOutsideOrCancel() {
        finishUndoTouch(inside: false)
    }

    private func finishUndoTouch(inside: Bool) {
        stopUndoHoldTimer()
        undoTouchStartPoint = nil
        if isHoldingUndoToRevise {
            let shouldCancel = isCancellingUndoRevise
            isHoldingUndoToRevise = false
            isCancellingUndoRevise = false
            applyHoldUndoActiveStyle(active: false)
            applyDragZoneVisuals(.none, animated: false)
            if shouldCancel {
                impactLight.impactOccurred()
                coordinator.discardRecording()
            } else if coordinator.phase == .recording || coordinator.phase == .startingMic {
                finishRecordingAndSubmit()
            }
            return
        }
        if inside {
            undoTapped()
        }
    }

    func applyHoldUndoActiveStyle(active: Bool) {
        if active {
            undoButton.backgroundColor = primaryInkBackground
            undoButton.tintColor = primaryInkForeground
            undoButton.setImage(
                UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                for: .normal
            )
        } else {
            undoButton.backgroundColor = frostedKeyFill
            undoButton.tintColor = .label
            undoButton.setImage(
                UIImage(systemName: "arrow.uturn.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                for: .normal
            )
        }
    }

    func stopUndoHoldTimer() {
        undoHoldTimer?.invalidate()
        undoHoldTimer = nil
    }

    // MARK: - Spacebar Trackpad Cursor Scrubbing + Top-Bar Live Context Magnifier

    @objc func spaceTouchDown(_ sender: UIButton, forEvent event: UIEvent?) {
        stopSpaceTrackpadTimer()
        guard coordinator.phase == .idle else { return }
        // Retry mode preserves instant 1-tap retry without trackpad interception
        guard coordinator.failedVault.peekValidMeta() == nil else {
            spaceTouchStartPoint = nil
            return
        }
        spaceTouchStartPoint = event?.allTouches?.first?.location(in: view)
        isTrackpadMode = false
        trackpadDidMoveCursor = false
        selectionHaptic.prepare()
        spaceTrackpadHoldTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.coordinator.phase == .idle, let start = self.spaceTouchStartPoint else { return }
                self.enterTrackpadMode(anchorX: start.x)
            }
        }
    }

    @objc func spaceTouchDrag(_ sender: UIButton, forEvent event: UIEvent?) {
        guard coordinator.phase == .idle,
              coordinator.failedVault.peekValidMeta() == nil,
              let start = spaceTouchStartPoint,
              let current = event?.allTouches?.first?.location(in: view)
        else { return }

        if !isTrackpadMode {
            guard abs(current.x - start.x) >= 8 else { return }
            stopSpaceTrackpadTimer()
            enterTrackpadMode(anchorX: current.x)
        }
        advanceTrackpad(toX: current.x)
    }

    @objc func handleBackgroundPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let locationX = gesture.location(in: view).x

        switch gesture.state {
        case .began:
            isBackgroundTrackpadPanActive = false
            selectionHaptic.prepare()

        case .changed:
            if !isBackgroundTrackpadPanActive {
                guard coordinator.phase == .idle,
                      coordinator.failedVault.peekValidMeta() == nil,
                      TrackpadPanTrigger.shouldActivate(dx: translation.x, dy: translation.y)
                else { return }
                isBackgroundTrackpadPanActive = true
                enterTrackpadMode(anchorX: locationX)
            }
            advanceTrackpad(toX: locationX)

        case .ended, .cancelled, .failed:
            guard isBackgroundTrackpadPanActive else { return }
            isBackgroundTrackpadPanActive = false
            let moved = trackpadDidMoveCursor
            let hadRawRestore = (coordinator.pendingRawRestore != nil)
            exitTrackpadMode()
            if moved {
                coordinator.clearUndo()
                if hadRawRestore {
                    updateIdleHint()
                } else {
                    updateUtilityButtons()
                }
            }

        default:
            break
        }
    }

    private func advanceTrackpad(toX currentX: CGFloat) {
        var remaining = currentX - spaceLastStepX
        var stepsRemaining = 12
        while abs(remaining) >= trackpadStepPoints && stepsRemaining > 0 {
            let movingRight = remaining > 0
            if (movingRight && trackpadState.afterText.isEmpty) || (!movingRight && trackpadState.beforeText.isEmpty) {
                trackpadState.sync(
                    before: textDocumentProxy.documentContextBeforeInput,
                    after: textDocumentProxy.documentContextAfterInput
                )
            }
            if let utf16Offset = trackpadState.step(right: movingRight) {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: utf16Offset)
                trackpadDidMoveCursor = true
                lastTrackpadStepAt = Date()
                selectionHaptic.selectionChanged()
                renderTrackpadPreview()
            }
            spaceLastStepX += movingRight ? trackpadStepPoints : -trackpadStepPoints
            remaining = currentX - spaceLastStepX
            stepsRemaining -= 1
        }
    }

    @objc func spaceTouchUpInside() {
        finishSpaceTouch(inside: true)
    }

    @objc func spaceTouchUpOutsideOrCancel() {
        finishSpaceTouch(inside: false)
    }

    private func finishSpaceTouch(inside: Bool) {
        stopSpaceTrackpadTimer()
        spaceTouchStartPoint = nil
        if isTrackpadMode {
            let moved = trackpadDidMoveCursor
            let hadRawRestore = (coordinator.pendingRawRestore != nil)
            exitTrackpadMode()
            if moved {
                coordinator.clearUndo()
                if hadRawRestore {
                    updateIdleHint()
                } else {
                    updateUtilityButtons()
                }
            }
            return
        }
        if inside {
            spaceOrRetryTapped()
        }
    }

    func enterTrackpadMode(anchorX: CGFloat) {
        guard !isTrackpadMode, coordinator.phase == .idle else { return }
        isTrackpadMode = true
        spaceLastStepX = anchorX
        trackpadState.sync(
            before: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput
        )
        impactLight.impactOccurred()
        spaceOrRetryButton.backgroundColor = primaryInkBackground
        spaceOrRetryButton.tintColor = primaryInkForeground
        renderTrackpadPreview()
        updateUI(animated: true)
    }

    func exitTrackpadMode() {
        isBackgroundTrackpadPanActive = false
        guard isTrackpadMode else { return }
        isTrackpadMode = false
        trackpadDidMoveCursor = false
        livePreviewLabel.attributedText = nil
        livePreviewLabel.text = ""
        livePreviewLabel.textAlignment = .left
        livePreviewLabel.numberOfLines = 2
        livePreviewLabel.lineBreakMode = .byTruncatingHead
        liveTimerLabel.text = ""
        liveTimerLabel.textColor = mutedCaptionColor
        updateUI(animated: true)
    }

    func syncTrackpadPreviewFromProxyIfSettled() {
        guard isTrackpadMode, Date().timeIntervalSince(lastTrackpadStepAt) >= 0.08 else { return }
        trackpadState.sync(
            before: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput
        )
        renderTrackpadPreview()
    }

    func renderTrackpadPreview() {
        let slice = trackpadState.preview(maxSideChars: 11)
        let result = NSMutableAttributedString()
        let sideAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13.5, weight: .regular),
            .foregroundColor: UIColor.label,
        ]
        let edgeAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13.5, weight: .regular),
            .foregroundColor: mutedCaptionColor,
        ]
        let caretAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 15.5, weight: .bold),
            .foregroundColor: UIColor.tintColor,
        ]

        if slice.prefix.isEmpty && slice.suffix.isEmpty {
            result.append(NSAttributedString(string: VoketL10n.tr("keyboard.trackpad.empty"), attributes: edgeAttrs))
        } else {
            if slice.hasMoreBefore {
                result.append(NSAttributedString(string: "…", attributes: edgeAttrs))
            }
            result.append(NSAttributedString(string: slice.prefix, attributes: sideAttrs))
            result.append(NSAttributedString(string: "｜", attributes: caretAttrs))
            result.append(NSAttributedString(string: slice.suffix, attributes: sideAttrs))
            if slice.hasMoreAfter {
                result.append(NSAttributedString(string: "…", attributes: edgeAttrs))
            }
        }

        livePreviewLabel.numberOfLines = 1
        livePreviewLabel.textAlignment = .center
        livePreviewLabel.lineBreakMode = .byClipping
        livePreviewLabel.attributedText = result
        liveTimerLabel.textColor = mutedCaptionColor
        liveTimerLabel.text = "◀ ▶"
    }

    func stopSpaceTrackpadTimer() {
        spaceTrackpadHoldTimer?.invalidate()
        spaceTrackpadHoldTimer = nil
    }
}
