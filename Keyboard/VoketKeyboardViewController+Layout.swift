import AVFoundation
import UIKit

// MARK: - Compact 134pt Dual-Row Voice Bar Layout, Adaptive Monochrome Palette & State Transitions

extension VoketKeyboardViewController {
    var primaryInkBackground: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.95, alpha: 1.0)
                : UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
        }
    }

    var primaryInkForeground: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
                : UIColor.white
        }
    }

    var frostedKeyFill: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.22, alpha: 0.88)
                : UIColor(white: 1.0, alpha: 0.82)
        }
    }

    var frostedPreviewFill: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.19, alpha: 0.94)
                : UIColor(white: 1.0, alpha: 0.94)
        }
    }

    var subtleBorderColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.10)
                : UIColor(white: 0.0, alpha: 0.06)
        }
    }

    var heroSpecularRimColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.35)
                : UIColor(white: 1.0, alpha: 0.16)
        }
    }

    var mutedCaptionColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.60, alpha: 1.0)
                : UIColor(red: 0.46, green: 0.47, blue: 0.50, alpha: 1.0)
        }
    }

    var haloFillColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.11)
                : UIColor(white: 0.0, alpha: 0.07)
        }
    }

    func configureUI() {
        view.backgroundColor = .clear

        // Ultra-compact 134pt fixed profile: half the height of a standard QWERTY keyboard, zero wasted dead space,
        // and fixed height avoids dynamic-resize glitches in picky host bottom comment sheets.
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 134)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true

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

        modePill.translatesAutoresizingMaskIntoConstraints = false
        modePill.setSelectedMode(coordinator.activeSettings.pipelineMode, animated: false)
        modePill.onCycleMode = { [weak self] in
            self?.handleModeCycle()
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

        let backgroundPan = UIPanGestureRecognizer(target: self, action: #selector(handleBackgroundPan(_:)))
        backgroundPan.maximumNumberOfTouches = 1
        backgroundPan.cancelsTouchesInView = false
        backgroundPan.delegate = self
        view.addGestureRecognizer(backgroundPan)

        topCaptionLabel.font = .systemFont(ofSize: 13, weight: .medium)
        topCaptionLabel.textColor = mutedCaptionColor
        topCaptionLabel.textAlignment = .left
        topCaptionLabel.numberOfLines = 1
        topCaptionLabel.lineBreakMode = .byTruncatingTail
        topCaptionLabel.isUserInteractionEnabled = true
        topCaptionLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(retryCaptionTapped)))
        topCaptionLabel.translatesAutoresizingMaskIntoConstraints = false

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

        liveLockIconView.image = UIImage(
            systemName: "lock.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        )
        liveLockIconView.tintColor = .label
        liveLockIconView.alpha = 0
        liveLockIconView.isUserInteractionEnabled = false
        liveLockIconView.translatesAutoresizingMaskIntoConstraints = false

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
        livePreviewCard.addSubview(liveLockIconView)
        livePreviewCard.addSubview(livePreviewLabel)
        livePreviewCard.addSubview(liveTimerLabel)

        configureDockCircleButton(undoButton, systemName: "arrow.uturn.backward", pointSize: 15)
        undoButton.addTarget(self, action: #selector(undoTouchDown(_:forEvent:)), for: .touchDown)
        undoButton.addTarget(self, action: #selector(undoTouchDrag(_:forEvent:)), for: [.touchDragInside, .touchDragOutside])
        undoButton.addTarget(self, action: #selector(undoTouchUpInside), for: .touchUpInside)
        undoButton.addTarget(self, action: #selector(undoTouchUpOutsideOrCancel), for: [.touchUpOutside, .touchCancel])
        addTactileFeedback(to: undoButton)

        configureDockCircleButton(spaceOrRetryButton, systemName: "space", pointSize: 15)
        spaceOrRetryButton.hitEdgeInsets = UIEdgeInsets(top: -8, left: -4, bottom: -8, right: -6)
        spaceOrRetryButton.addTarget(self, action: #selector(spaceTouchDown(_:forEvent:)), for: .touchDown)
        spaceOrRetryButton.addTarget(self, action: #selector(spaceTouchDrag(_:forEvent:)), for: [.touchDragInside, .touchDragOutside])
        spaceOrRetryButton.addTarget(self, action: #selector(spaceTouchUpInside), for: .touchUpInside)
        spaceOrRetryButton.addTarget(self, action: #selector(spaceTouchUpOutsideOrCancel), for: [.touchUpOutside, .touchCancel])
        addTactileFeedback(to: spaceOrRetryButton)

        configureDockCircleButton(cancelButton, systemName: "xmark", pointSize: 14.5)
        cancelButton.alpha = 0
        cancelButton.addTarget(self, action: #selector(cancelRecordingTapped), for: .touchUpInside)
        addTactileFeedback(to: cancelButton)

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
        recordButton.addTarget(self, action: #selector(recordTouchDown(_:forEvent:)), for: .touchDown)
        recordButton.addTarget(self, action: #selector(recordTouchDrag(_:forEvent:)), for: [.touchDragInside, .touchDragOutside])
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
            livePreviewCard.topAnchor.constraint(equalTo: guide.topAnchor, constant: 10),
            livePreviewCard.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 15),
            livePreviewCard.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -15),
            livePreviewCard.heightAnchor.constraint(equalToConstant: 48),

            brandStack.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            brandStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),

            dismissButton.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            dismissButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -15),
            dismissButton.widthAnchor.constraint(equalToConstant: 32),
            dismissButton.heightAnchor.constraint(equalToConstant: 32),

            modePill.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            modePill.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -7),
            modePill.heightAnchor.constraint(equalToConstant: 32),

            topCaptionLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            topCaptionLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),

            livePreviewDot.leadingAnchor.constraint(equalTo: livePreviewCard.leadingAnchor, constant: 14),
            livePreviewDot.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            livePreviewDot.widthAnchor.constraint(equalToConstant: 6),
            livePreviewDot.heightAnchor.constraint(equalToConstant: 6),

            liveLockIconView.centerXAnchor.constraint(equalTo: livePreviewDot.centerXAnchor),
            liveLockIconView.centerYAnchor.constraint(equalTo: livePreviewDot.centerYAnchor),

            livePreviewLabel.leadingAnchor.constraint(equalTo: livePreviewDot.trailingAnchor, constant: 9),
            livePreviewLabel.trailingAnchor.constraint(equalTo: liveTimerLabel.leadingAnchor, constant: -9),
            livePreviewLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

            liveTimerLabel.trailingAnchor.constraint(equalTo: livePreviewCard.trailingAnchor, constant: -14),
            liveTimerLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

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

    func refreshLayerBorders() {
        livePreviewCard.layer.borderColor = subtleBorderColor.cgColor
        recordButton.layer.borderColor = heroSpecularRimColor.cgColor
        modePill.layer.borderColor = subtleBorderColor.cgColor
        for key in [dismissButton, undoButton, spaceOrRetryButton, cancelButton, backspaceButton, returnButton] {
            key.layer.borderColor = subtleBorderColor.cgColor
        }
    }

    func startRecordingDotPulse() {
        guard !UIAccessibility.isReduceMotionEnabled else {
            stopRecordingDotPulse()
            return
        }
        guard livePreviewDot.layer.animation(forKey: "voketDotPulse") == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.28
        pulse.duration = 0.85
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        livePreviewDot.layer.add(pulse, forKey: "voketDotPulse")
    }

    func stopRecordingDotPulse() {
        livePreviewDot.layer.removeAnimation(forKey: "voketDotPulse")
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

    func refreshDynamicReturnKey() {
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

    func renderLivePreview() {
        guard activeDragZone == .none && !isCancellingUndoRevise && !isTrackpadMode else { return }
        livePreviewLabel.numberOfLines = 2
        livePreviewLabel.textAlignment = .left
        livePreviewLabel.lineBreakMode = .byTruncatingHead

        if !savedLivePreviewIsPlaceholder,
           let segments = savedLivePreviewSegments,
           !segments.tentative.isEmpty {
            let result = NSMutableAttributedString()
            let font = UIFont.systemFont(ofSize: 13.5, weight: .regular)
            if !segments.stable.isEmpty {
                result.append(NSAttributedString(string: segments.stable, attributes: [
                    .font: font,
                    .foregroundColor: UIColor.label,
                ]))
            }
            result.append(NSAttributedString(string: segments.tentative, attributes: [
                .font: font,
                .foregroundColor: mutedCaptionColor,
            ]))
            livePreviewLabel.attributedText = result
            return
        }

        livePreviewLabel.attributedText = nil
        livePreviewLabel.text = savedLivePreviewText
        livePreviewLabel.textColor = savedLivePreviewIsPlaceholder ? mutedCaptionColor : .label
    }

    func updateIdleHint() {
        guard coordinator.phase == .idle else { return }
        coordinator.clearPendingRawRestore()
        let settings = coordinator.activeSettings
        if !hasFullAccess {
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.full_access"), isError: true, animated: false)
        } else if AVAudioApplication.shared.recordPermission != .granted {
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.mic_permission"), isError: true, animated: false)
        } else if !settings.hasValidASREndpoint {
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.missing_endpoint"), isError: true, animated: false)
        } else if coordinator.configStore.resolvedAPIKeys(for: settings).asrKey.isEmpty {
            updateUI(statusMessage: VoketL10n.tr("keyboard.error.missing_key", settings.asrShortVendorName), isError: true, animated: false)
        } else if let pendingMeta = coordinator.failedVault.peekValidMeta() {
            let secs = max(1, Int(pendingMeta.audioSeconds.rounded()))
            updateUI(statusMessage: VoketL10n.tr("keyboard.status.retry_saved", secs), isError: true, animated: false)
        } else if currentSelectedText() != nil {
            updateUI(statusMessage: VoketL10n.tr("keyboard.status.selected_to_edit"), isError: false, animated: false)
        } else {
            updateUI(statusMessage: "", isError: false, animated: false)
        }
    }

    func updateRecordingStage(seconds: Double) {
        let total = max(0, Int(seconds.rounded(.down)))
        liveTimerLabel.text = String(format: "%02d:%02d", total / 60, total % 60)
        liveTimerLabel.textColor = RecordingDurationWarningPolicy.isApproachingLimit(seconds: seconds)
            ? .systemOrange
            : mutedCaptionColor
    }

    func updateHaloScale(rms: Float) {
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

    func updateUI(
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
            if isShowingErrorCaption {
                topCaptionLabel.textColor = .systemRed
            } else if coordinator.pendingRawRestore != nil {
                topCaptionLabel.textColor = .label
            } else {
                topCaptionLabel.textColor = mutedCaptionColor
            }

            if let delay = autoDismissAfter, !statusMessage.isEmpty, !isError {
                transientCaptionTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.coordinator.phase == .idle else { return }
                        self.updateIdleHint()
                    }
                }
            }
        }

        let phase = coordinator.phase
        let isFocusedVoiceMode = (phase == .startingMic || phase == .recording || phase == .processing)
        let showTopPreviewCard = isFocusedVoiceMode || isTrackpadMode
        if showTopPreviewCard {
            transientCaptionTimer?.invalidate()
            transientCaptionTimer = nil
        }
        let isCapturingVoice = (phase == .startingMic || phase == .recording)
        let showAutoSendCue = isCapturingVoice && isTrackingHeroHold && canAutoSendForActiveHold && !isHandsFreeLocked
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let hasCaption = (topCaptionLabel.text?.isEmpty == false)
        let showErrorBanner = !showTopPreviewCard && isShowingErrorCaption && hasCaption

        topCaptionLabel.isUserInteractionEnabled = !showTopPreviewCard && hasCaption
        modePill.isUserInteractionEnabled = !showTopPreviewCard && !showErrorBanner
        captionTrailingToModePill?.isActive = !showErrorBanner
        captionTrailingToDismiss?.isActive = showErrorBanner

        let applyVisuals = {
            self.recordButton.backgroundColor = phase == .loading ? UIColor.systemGray3 : self.primaryInkBackground
            self.recordButton.isEnabled = (phase != .loading)
            self.recordButton.alpha = self.isTrackpadMode ? 0.35 : 1.0

            self.micIconView.alpha = isFocusedVoiceMode ? 0 : 1
            self.insideWaveformView.alpha = isCapturingVoice ? 1 : 0
            if phase == .processing {
                self.recordSpinner.startAnimating()
            } else {
                self.recordSpinner.stopAnimating()
            }

            let topChromeAlpha: CGFloat = showTopPreviewCard ? 0 : 1
            let dockChromeAlpha: CGFloat = (isFocusedVoiceMode || self.isTrackpadMode) ? 0 : 1
            self.brandStack.alpha = (showTopPreviewCard || hasCaption) ? 0 : 1
            self.topCaptionLabel.alpha = (!showTopPreviewCard && hasCaption) ? 1 : 0
            self.modePill.alpha = showErrorBanner ? 0 : topChromeAlpha
            self.dismissButton.alpha = topChromeAlpha

            self.livePreviewCard.alpha = showTopPreviewCard ? 1 : 0
            if self.activeDragZone == .none && !self.isCancellingUndoRevise {
                self.livePreviewCard.layer.borderColor = self.subtleBorderColor.cgColor
            }
            self.livePreviewCard.transform = (showTopPreviewCard || reduceMotion)
                ? .identity
                : CGAffineTransform(scaleX: 0.96, y: 0.96)
            if self.isTrackpadMode {
                self.stopRecordingDotPulse()
                self.livePreviewDot.alpha = 0
                self.liveLockIconView.alpha = 0
                self.liveLockIconView.transform = .identity
            } else if isCapturingVoice && self.isHandsFreeLocked {
                self.stopRecordingDotPulse()
                self.livePreviewDot.alpha = 0
                self.liveLockIconView.tintColor = .label
                self.liveLockIconView.alpha = 1
                self.liveLockIconView.transform = .identity
            } else if phase == .recording {
                self.livePreviewDot.backgroundColor = .label
                self.livePreviewDot.alpha = 1.0
                self.liveLockIconView.alpha = 0
                self.liveLockIconView.transform = .identity
                self.startRecordingDotPulse()
            } else if phase == .startingMic {
                self.stopRecordingDotPulse()
                self.livePreviewDot.backgroundColor = self.mutedCaptionColor
                self.livePreviewDot.alpha = 0.45
                self.liveLockIconView.alpha = 0
                self.liveLockIconView.transform = .identity
            } else {
                self.stopRecordingDotPulse()
                self.livePreviewDot.backgroundColor = self.mutedCaptionColor
                self.livePreviewDot.alpha = 0.35
                self.liveLockIconView.alpha = 0
                self.liveLockIconView.transform = .identity
            }

            if self.isHoldingUndoToRevise && isCapturingVoice {
                self.undoButton.alpha = 1.0
            } else {
                self.undoButton.alpha = (isFocusedVoiceMode || self.isTrackpadMode) ? 0 : (self.coordinator.lastUndoAction != nil ? 1.0 : 0.38)
            }
            self.spaceOrRetryButton.alpha = isFocusedVoiceMode ? 0 : 1
            self.backspaceButton.alpha = dockChromeAlpha
            if showAutoSendCue {
                self.returnButton.alpha = self.activeDragZone == .autoSend ? 1.0 : 0.55
                let baseShift = CGAffineTransform(translationX: RecordDragEvaluator.symmetricReturnInwardOffsetX, y: 0)
                if self.activeDragZone == .autoSend && !reduceMotion {
                    self.returnButton.transform = baseShift.scaledBy(x: 1.16, y: 1.16)
                } else {
                    self.returnButton.transform = baseShift
                }
            } else {
                self.returnButton.alpha = dockChromeAlpha
                self.returnButton.transform = .identity
            }
            self.returnButton.isUserInteractionEnabled = (phase == .idle || phase == .loading) && !self.isTrackpadMode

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

    func updateUtilityButtons() {
        let isIdle = (coordinator.phase == .idle)
        if !isHoldingUndoToRevise {
            let canUndo = isIdle && !isTrackpadMode && coordinator.canExecuteUndo(
                documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput,
                selectedText: currentSelectedText(),
                currentDocumentIdentifier: textDocumentProxy.documentIdentifier
            )
            undoButton.isEnabled = canUndo
            if isIdle && !isTrackpadMode {
                undoButton.alpha = canUndo ? 1.0 : 0.38
            }
        }

        if isTrackpadMode {
            spaceOrRetryButton.setImage(
                UIImage(systemName: "space", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
                for: .normal
            )
            spaceOrRetryButton.backgroundColor = primaryInkBackground
            spaceOrRetryButton.tintColor = primaryInkForeground
        } else if isIdle && coordinator.failedVault.peekValidMeta() != nil {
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
