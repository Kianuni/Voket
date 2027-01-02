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

        configureRetryPillButton(compact: false)
        retryPillButton.hitEdgeInsets = UIEdgeInsets(top: -8, left: -6, bottom: -8, right: -4)
        retryPillButton.backgroundColor = primaryInkBackground
        retryPillButton.layer.cornerRadius = 16
        retryPillButton.layer.cornerCurve = .continuous
        retryPillButton.layer.borderWidth = 0.6
        retryPillButton.layer.shadowColor = UIColor.black.cgColor
        retryPillButton.layer.shadowOpacity = 0.06
        retryPillButton.layer.shadowRadius = 5
        retryPillButton.layer.shadowOffset = CGSize(width: 0, height: 1.5)
        retryPillButton.alpha = 0
        retryPillButton.isUserInteractionEnabled = false
        retryPillButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        retryPillButton.setContentHuggingPriority(.required, for: .horizontal)
        retryPillButton.translatesAutoresizingMaskIntoConstraints = false
        retryPillButton.addTarget(self, action: #selector(retryButtonTapped), for: .touchUpInside)
        addTactileFeedback(to: retryPillButton)

        configureRecoveryButtons(compact: false)
        recoveryInsertButton.hitEdgeInsets = UIEdgeInsets(top: -8, left: -4, bottom: -8, right: -2)
        recoveryInsertButton.backgroundColor = primaryInkBackground
        recoveryInsertButton.layer.cornerRadius = 16
        recoveryInsertButton.layer.cornerCurve = .continuous
        recoveryInsertButton.layer.borderWidth = 0.6
        recoveryInsertButton.layer.shadowColor = UIColor.black.cgColor
        recoveryInsertButton.layer.shadowOpacity = 0.06
        recoveryInsertButton.layer.shadowRadius = 4
        recoveryInsertButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        recoveryInsertButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        recoveryInsertButton.setContentHuggingPriority(.required, for: .horizontal)
        recoveryInsertButton.addTarget(self, action: #selector(recoveryInsertTapped), for: .touchUpInside)
        addTactileFeedback(to: recoveryInsertButton)

        recoveryCopyButton.hitEdgeInsets = UIEdgeInsets(top: -8, left: -2, bottom: -8, right: -4)
        recoveryCopyButton.backgroundColor = frostedKeyFill
        recoveryCopyButton.layer.cornerRadius = 16
        recoveryCopyButton.layer.cornerCurve = .continuous
        recoveryCopyButton.layer.borderWidth = 0.6
        recoveryCopyButton.layer.shadowColor = UIColor.black.cgColor
        recoveryCopyButton.layer.shadowOpacity = 0.04
        recoveryCopyButton.layer.shadowRadius = 4
        recoveryCopyButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        recoveryCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        recoveryCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        recoveryCopyButton.addTarget(self, action: #selector(recoveryCopyTapped), for: .touchUpInside)
        addTactileFeedback(to: recoveryCopyButton)

        recoveryPillStack.axis = .horizontal
        recoveryPillStack.alignment = .fill
        recoveryPillStack.spacing = 5
        recoveryPillStack.alpha = 0
        recoveryPillStack.isUserInteractionEnabled = false
        recoveryPillStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        recoveryPillStack.setContentHuggingPriority(.required, for: .horizontal)
        recoveryPillStack.translatesAutoresizingMaskIntoConstraints = false
        recoveryPillStack.addArrangedSubview(recoveryInsertButton)
        recoveryPillStack.addArrangedSubview(recoveryCopyButton)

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

        liveMicBadgeIcon.tintColor = mutedCaptionColor
        liveMicBadgeIcon.contentMode = .scaleAspectFit
        liveMicBadgeIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        liveMicBadgeIcon.setContentHuggingPriority(.required, for: .horizontal)

        liveMicBadgeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        liveMicBadgeLabel.textColor = mutedCaptionColor
        liveMicBadgeLabel.numberOfLines = 1
        liveMicBadgeLabel.lineBreakMode = .byTruncatingTail
        liveMicBadgeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        liveMicBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)

        liveMicBadgeStack.axis = .horizontal
        liveMicBadgeStack.alignment = .center
        liveMicBadgeStack.spacing = 3
        liveMicBadgeStack.isHidden = true
        liveMicBadgeStack.isUserInteractionEnabled = false
        liveMicBadgeStack.addArrangedSubview(liveMicBadgeIcon)
        liveMicBadgeStack.addArrangedSubview(liveMicBadgeLabel)

        liveRightMetaStack.axis = .horizontal
        liveRightMetaStack.alignment = .center
        liveRightMetaStack.spacing = 6
        liveRightMetaStack.isUserInteractionEnabled = false
        liveRightMetaStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        liveRightMetaStack.setContentHuggingPriority(.required, for: .horizontal)
        liveRightMetaStack.translatesAutoresizingMaskIntoConstraints = false
        liveRightMetaStack.addArrangedSubview(liveMicBadgeStack)
        liveRightMetaStack.addArrangedSubview(liveTimerLabel)

        livePreviewCard.addSubview(livePreviewDot)
        livePreviewCard.addSubview(liveLockIconView)
        livePreviewCard.addSubview(livePreviewLabel)
        livePreviewCard.addSubview(liveRightMetaStack)

        configureDockCircleButton(undoButton, systemName: "arrow.uturn.backward", pointSize: 15)
        undoButton.addTarget(self, action: #selector(undoTouchDown(_:forEvent:)), for: .touchDown)
        undoButton.addTarget(self, action: #selector(undoTouchDrag(_:forEvent:)), for: [.touchDragInside, .touchDragOutside])
        undoButton.addTarget(self, action: #selector(undoTouchUpInside), for: .touchUpInside)
        undoButton.addTarget(self, action: #selector(undoTouchUpOutsideOrCancel), for: [.touchUpOutside, .touchCancel])
        addTactileFeedback(to: undoButton)

        configureDockCircleButton(spaceButton, systemName: "space", pointSize: 15)
        spaceButton.hitEdgeInsets = UIEdgeInsets(top: -8, left: -4, bottom: -8, right: -6)
        spaceButton.addTarget(self, action: #selector(spaceTouchDown(_:forEvent:)), for: .touchDown)
        spaceButton.addTarget(self, action: #selector(spaceTouchDrag(_:forEvent:)), for: [.touchDragInside, .touchDragOutside])
        spaceButton.addTarget(self, action: #selector(spaceTouchUpInside), for: .touchUpInside)
        spaceButton.addTarget(self, action: #selector(spaceTouchUpOutsideOrCancel), for: [.touchUpOutside, .touchCancel])
        addTactileFeedback(to: spaceButton)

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
        recordSpinner.hidesWhenStopped = false
        recordSpinner.isUserInteractionEnabled = false
        recordSpinner.setContentCompressionResistancePriority(.required, for: .horizontal)
        recordSpinner.translatesAutoresizingMaskIntoConstraints = false

        processingCancelLabel.text = VoketL10n.tr("keyboard.action.cancel")
        processingCancelLabel.font = .systemFont(ofSize: 14, weight: .medium)
        processingCancelLabel.textColor = primaryInkForeground
        processingCancelLabel.numberOfLines = 1
        processingCancelLabel.adjustsFontSizeToFitWidth = true
        processingCancelLabel.minimumScaleFactor = 0.85
        processingCancelLabel.isUserInteractionEnabled = false
        processingCancelLabel.isAccessibilityElement = false
        processingCancelLabel.translatesAutoresizingMaskIntoConstraints = false

        processingStack.axis = .horizontal
        processingStack.alignment = .center
        processingStack.spacing = 6
        processingStack.alpha = 0
        processingStack.isUserInteractionEnabled = false
        processingStack.translatesAutoresizingMaskIntoConstraints = false
        processingStack.addArrangedSubview(recordSpinner)
        processingStack.addArrangedSubview(processingCancelLabel)

        recordButton.addSubview(micIconView)
        recordButton.addSubview(insideWaveformView)
        recordButton.addSubview(processingStack)

        configureDockCircleButton(backspaceButton, systemName: "delete.left", pointSize: 15.5)
        backspaceButton.addTarget(self, action: #selector(backspaceTouchDown), for: .touchDown)
        backspaceButton.addTarget(self, action: #selector(backspaceTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addTactileFeedback(to: backspaceButton)

        configureDockCircleButton(returnButton, systemName: "return", pointSize: 15)
        returnButton.addTarget(self, action: #selector(returnButtonTapped), for: .touchUpInside)
        addTactileFeedback(to: returnButton)

        for sub in [
            brandStack, modePill, retryPillButton, recoveryPillStack, dismissButton, topCaptionLabel, livePreviewCard,
            haloRingView, undoButton, spaceButton, cancelButton,
            recordButton, backspaceButton, returnButton,
        ] {
            view.addSubview(sub)
        }

        let guide = view.safeAreaLayoutGuide
        let dockKeySize: CGFloat = 42
        let pairSpacing: CGFloat = 8
        let heroGap: CGFloat = 12

        let trailingToMode = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: modePill.leadingAnchor, constant: -10)
        let trailingToRetry = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: retryPillButton.leadingAnchor, constant: -10)
        let trailingToRecovery = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: recoveryPillStack.leadingAnchor, constant: -8)
        let trailingToDismiss = topCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: dismissButton.leadingAnchor, constant: -10)
        captionTrailingToModePill = trailingToMode
        captionTrailingToRetryPill = trailingToRetry
        captionTrailingToRecoveryPill = trailingToRecovery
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

            retryPillButton.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            retryPillButton.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -7),
            retryPillButton.heightAnchor.constraint(equalToConstant: 32),

            recoveryPillStack.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            recoveryPillStack.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -7),
            recoveryPillStack.heightAnchor.constraint(equalToConstant: 32),

            topCaptionLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            topCaptionLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),

            livePreviewDot.leadingAnchor.constraint(equalTo: livePreviewCard.leadingAnchor, constant: 14),
            livePreviewDot.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),
            livePreviewDot.widthAnchor.constraint(equalToConstant: 6),
            livePreviewDot.heightAnchor.constraint(equalToConstant: 6),

            liveLockIconView.centerXAnchor.constraint(equalTo: livePreviewDot.centerXAnchor),
            liveLockIconView.centerYAnchor.constraint(equalTo: livePreviewDot.centerYAnchor),

            livePreviewLabel.leadingAnchor.constraint(equalTo: livePreviewDot.trailingAnchor, constant: 9),
            livePreviewLabel.trailingAnchor.constraint(equalTo: liveRightMetaStack.leadingAnchor, constant: -9),
            livePreviewLabel.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

            liveRightMetaStack.trailingAnchor.constraint(equalTo: livePreviewCard.trailingAnchor, constant: -14),
            liveRightMetaStack.centerYAnchor.constraint(equalTo: livePreviewCard.centerYAnchor),

            undoButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 15),
            undoButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            undoButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            undoButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            spaceButton.leadingAnchor.constraint(equalTo: undoButton.trailingAnchor, constant: pairSpacing),
            spaceButton.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            spaceButton.widthAnchor.constraint(equalToConstant: dockKeySize),
            spaceButton.heightAnchor.constraint(equalToConstant: dockKeySize),

            cancelButton.centerXAnchor.constraint(equalTo: spaceButton.centerXAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: spaceButton.centerYAnchor),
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

            recordButton.leadingAnchor.constraint(equalTo: spaceButton.trailingAnchor, constant: heroGap),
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

            processingStack.centerXAnchor.constraint(equalTo: recordButton.centerXAnchor),
            processingStack.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),
            processingStack.leadingAnchor.constraint(greaterThanOrEqualTo: recordButton.leadingAnchor, constant: 8),
            processingStack.trailingAnchor.constraint(lessThanOrEqualTo: recordButton.trailingAnchor, constant: -8),
        ])

        refreshLayerBorders()
        refreshDynamicReturnKey()
    }

    func configureRetryPillButton(compact: Bool) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: "arrow.clockwise",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: compact ? 11.5 : 12.5, weight: .semibold)
        )
        config.imagePadding = compact ? 3.5 : 4.5
        config.contentInsets = NSDirectionalEdgeInsets(
            top: 0,
            leading: compact ? 8.5 : 11,
            bottom: 0,
            trailing: compact ? 8.5 : 11
        )
        config.baseForegroundColor = primaryInkForeground
        config.titleLineBreakMode = .byClipping
        var titleAttr = AttributeContainer()
        titleAttr.font = .systemFont(ofSize: 13, weight: .semibold)
        config.attributedTitle = AttributedString(VoketL10n.tr("keyboard.action.retry"), attributes: titleAttr)
        retryPillButton.configuration = config
    }

    func configureRecoveryButtons(compact: Bool) {
        let horizontalInset: CGFloat = compact ? 8 : 10
        var insertConfig = UIButton.Configuration.plain()
        insertConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: horizontalInset, bottom: 0, trailing: horizontalInset)
        insertConfig.baseForegroundColor = primaryInkForeground
        insertConfig.titleLineBreakMode = .byClipping
        var insertAttr = AttributeContainer()
        insertAttr.font = .systemFont(ofSize: 12.5, weight: .semibold)
        insertConfig.attributedTitle = AttributedString(VoketL10n.tr("keyboard.action.insert"), attributes: insertAttr)
        recoveryInsertButton.configuration = insertConfig

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: horizontalInset, bottom: 0, trailing: horizontalInset)
        copyConfig.baseForegroundColor = .label
        copyConfig.titleLineBreakMode = .byClipping
        var copyAttr = AttributeContainer()
        copyAttr.font = .systemFont(ofSize: 12.5, weight: .semibold)
        copyConfig.attributedTitle = AttributedString(VoketL10n.tr("keyboard.action.copy"), attributes: copyAttr)
        recoveryCopyButton.configuration = copyConfig
    }

    func updateLiveMicBadge(visible: Bool? = nil) {
        let shouldShow = visible ?? ((coordinator.phase == .startingMic || coordinator.phase == .recording) && !isTrackpadMode)
        guard shouldShow, let display = activeExternalMicDisplay else {
            liveMicBadgeStack.isHidden = true
            return
        }
        liveMicBadgeIcon.image = UIImage(
            systemName: display.symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        )
        liveMicBadgeLabel.text = display.shortName
        liveMicBadgeLabel.isHidden = (isCompactWidthLayout == true)
        liveMicBadgeStack.isHidden = false
    }

    func applyCompactWidthMetricsIfNeeded() {
        let width = view.bounds.width
        guard width > 0 else { return }
        let compact = width <= 350
        guard isCompactWidthLayout != compact else { return }
        isCompactWidthLayout = compact
        processingStack.spacing = compact ? 4 : 6
        processingCancelLabel.font = .systemFont(ofSize: compact ? 13 : 14, weight: .medium)
        configureRetryPillButton(compact: compact)
        configureRecoveryButtons(compact: compact)
        updateLiveMicBadge()
    }

    func refreshLayerBorders() {
        livePreviewCard.layer.borderColor = subtleBorderColor.cgColor
        recordButton.layer.borderColor = heroSpecularRimColor.cgColor
        retryPillButton.layer.borderColor = heroSpecularRimColor.cgColor
        retryPillButton.setNeedsUpdateConfiguration()
        recoveryInsertButton.layer.borderColor = heroSpecularRimColor.cgColor
        recoveryInsertButton.setNeedsUpdateConfiguration()
        recoveryCopyButton.layer.borderColor = subtleBorderColor.cgColor
        recoveryCopyButton.setNeedsUpdateConfiguration()
        modePill.layer.borderColor = subtleBorderColor.cgColor
        for key in [dismissButton, undoButton, spaceButton, cancelButton, backspaceButton] {
            key.layer.borderColor = subtleBorderColor.cgColor
        }
        if activeDragZone != .autoSend {
            applyReturnKeyRestStyle()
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
        isPrimaryCommitReturnKey = isPrimaryCommit
        returnButton.setImage(
            UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: isPrimaryCommit ? .semibold : .medium)),
            for: .normal
        )
        if activeDragZone != .autoSend {
            applyReturnKeyRestStyle()
        }
    }

    func applyReturnKeyRestStyle() {
        if isPrimaryCommitReturnKey {
            returnButton.backgroundColor = primaryInkBackground
            returnButton.tintColor = primaryInkForeground
            returnButton.layer.borderColor = heroSpecularRimColor.cgColor
        } else {
            returnButton.backgroundColor = frostedKeyFill
            returnButton.tintColor = .label
            returnButton.layer.borderColor = subtleBorderColor.cgColor
        }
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

    private func makeUIStateInput(
        captionText: String,
        isCaptionError: Bool,
        includeSelectionCheck: Bool = false
    ) -> KeyboardUIStateInput {
        let settings = coordinator.activeSettings
        let isIdleVisible = (coordinator.phase == .idle && !isTrackpadMode)
        let fullAccess = hasFullAccess
        let micGranted = isIdleVisible ? (AVAudioApplication.shared.recordPermission == .granted) : true
        let validEndpoint = settings.hasValidASREndpoint
        // Avoid unnecessary Keychain/disk IPC when active voice/trackpad hides top chrome or earlier gates fail.
        let hasAPIKey = (isIdleVisible && fullAccess && micGranted && validEndpoint)
            ? !coordinator.configStore.resolvedAPIKeys(for: settings).asrKey.isEmpty
            : false
        let savedSeconds = isIdleVisible
            ? coordinator.failedVault.peekValidMeta().map { max(1, Int($0.audioSeconds.rounded())) }
            : nil
        return KeyboardUIStateInput(
            phase: coordinator.phase,
            isTrackpadMode: isTrackpadMode,
            hasFullAccess: fullAccess,
            hasMicPermission: micGranted,
            hasValidEndpoint: validEndpoint,
            hasAPIKey: hasAPIKey,
            vendorShortName: settings.asrShortVendorName,
            savedRecordingSeconds: savedSeconds,
            hasSelectedText: includeSelectionCheck ? (currentSelectedText() != nil) : false,
            isSecureTextEntry: textDocumentProxy.isSecureTextEntry == true,
            hasPendingRecovery: coordinator.pendingBlockedRecoveryText != nil,
            hasPendingRawRestore: coordinator.pendingRawRestore != nil,
            captionText: captionText,
            isCaptionError: isCaptionError
        )
    }

    func updateIdleHint() {
        guard coordinator.phase == .idle else { return }
        coordinator.clearPendingRawRestore()
        let snapshot = makeUIStateInput(
            captionText: "",
            isCaptionError: false,
            includeSelectionCheck: true
        )
        let idle = KeyboardUIStateEvaluator.idleCaption(for: snapshot)
        updateUI(
            statusMessage: idle.text,
            isError: idle.isError,
            animated: false,
            precomputedInput: snapshot.withCaption(text: idle.text, isError: idle.isError)
        )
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
        autoDismissAfter: TimeInterval? = nil,
        precomputedInput: KeyboardUIStateInput? = nil
    ) {
        if let statusMessage {
            transientCaptionTimer?.invalidate()
            transientCaptionTimer = nil
            topCaptionLabel.text = statusMessage
            isShowingErrorCaption = isError && !statusMessage.isEmpty

            if let delay = autoDismissAfter, !statusMessage.isEmpty, !isError {
                transientCaptionTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.coordinator.phase == .idle else { return }
                        self.updateIdleHint()
                    }
                }
            }
        }

        let currentCaption = topCaptionLabel.text ?? ""
        let stateInput = precomputedInput ?? makeUIStateInput(
            captionText: currentCaption,
            isCaptionError: isShowingErrorCaption
        )
        let decision = KeyboardUIStateEvaluator.evaluate(stateInput)
        let phase = stateInput.phase
        let isFocusedVoiceMode = decision.isFocusedVoiceMode
        let isCapturingVoice = decision.isCapturingVoice
        let showTopPreviewCard = decision.showTopPreviewCard
        if showTopPreviewCard {
            transientCaptionTimer?.invalidate()
            transientCaptionTimer = nil
        }

        switch decision.captionTone {
        case .error:
            topCaptionLabel.textColor = .systemRed
        case .primary:
            topCaptionLabel.textColor = .label
        case .muted:
            topCaptionLabel.textColor = mutedCaptionColor
        }

        let showAutoSendCue = isCapturingVoice && isTrackingHeroHold && canAutoSendForActiveHold && !isHandsFreeLocked
        let reduceMotion = UIAccessibility.isReduceMotionEnabled

        topCaptionLabel.isUserInteractionEnabled = decision.isCaptionInteractive
        retryPillButton.isUserInteractionEnabled = decision.showRetryPill
        recoveryPillStack.isUserInteractionEnabled = decision.showRecoveryPills
        recoveryInsertButton.isHidden = !decision.showRecoveryInsertButton
        modePill.isUserInteractionEnabled = decision.showModePill

        captionTrailingToModePill?.isActive = false
        captionTrailingToRetryPill?.isActive = false
        captionTrailingToRecoveryPill?.isActive = false
        captionTrailingToDismiss?.isActive = false
        switch decision.topBarTrailing {
        case .recoveryPills:
            captionTrailingToRecoveryPill?.isActive = true
        case .retryPill:
            captionTrailingToRetryPill?.isActive = true
        case .dismissOnly:
            captionTrailingToDismiss?.isActive = true
        case .modePill, .hidden:
            captionTrailingToModePill?.isActive = true
        }
        updateLiveMicBadge(visible: decision.showLiveMicBadge)

        let applyVisuals = {
            self.recordButton.backgroundColor = phase == .loading ? UIColor.systemGray3 : self.primaryInkBackground
            self.recordButton.isEnabled = (phase != .loading)
            self.recordButton.alpha = self.isTrackpadMode ? 0.35 : 1.0
            self.recordButton.accessibilityLabel = decision.showProcessingCancel ? VoketL10n.tr("keyboard.action.cancel") : nil

            self.micIconView.alpha = isFocusedVoiceMode ? 0 : 1
            self.insideWaveformView.alpha = isCapturingVoice ? 1 : 0
            self.processingStack.alpha = decision.showProcessingCancel ? 1 : 0
            if decision.showProcessingCancel {
                self.recordSpinner.startAnimating()
            } else {
                self.recordSpinner.stopAnimating()
            }

            let dockChromeAlpha: CGFloat = (isFocusedVoiceMode || self.isTrackpadMode) ? 0 : 1
            self.brandStack.alpha = decision.showBrandStack ? 1 : 0
            self.topCaptionLabel.alpha = decision.showCaption ? 1 : 0
            self.retryPillButton.alpha = decision.showRetryPill ? 1 : 0
            self.recoveryPillStack.alpha = decision.showRecoveryPills ? 1 : 0
            self.modePill.alpha = decision.showModePill ? 1 : 0
            self.dismissButton.alpha = decision.showDismissButton ? 1 : 0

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
            self.spaceButton.alpha = isFocusedVoiceMode ? 0 : 1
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
            self.returnButton.isUserInteractionEnabled = decision.isReturnKeyInteractive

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
                currentDocumentIdentifier: safeDocumentIdentifier()
            )
            undoButton.isEnabled = canUndo
            if isIdle && !isTrackpadMode {
                undoButton.alpha = canUndo ? 1.0 : 0.38
            }
        }

        if isTrackpadMode {
            spaceButton.setImage(
                UIImage(systemName: "space", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
                for: .normal
            )
            spaceButton.backgroundColor = primaryInkBackground
            spaceButton.tintColor = primaryInkForeground
        } else {
            spaceButton.setImage(
                UIImage(systemName: "space", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                for: .normal
            )
            spaceButton.backgroundColor = frostedKeyFill
            spaceButton.tintColor = .label
        }
    }
}
