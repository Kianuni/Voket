import Foundation
import XCTest

final class KeyboardInteractionTests: XCTestCase {
    func testKeyboardSessionLogicUndoReconstructionGuardAndPrewarm() {
        // 1. Undo action decrementing & cleared-text reconstruction in reading order
        let inserted = KeyboardUndoAction.deleteInserted(count: 3)
        XCTAssertEqual(inserted.decrementingAfterSingleBackspace(), .deleteInserted(count: 2))
        XCTAssertNil(KeyboardUndoAction.deleteInserted(count: 1).decrementingAfterSingleBackspace())
        XCTAssertNil(KeyboardUndoAction.restoreCleared(text: "abc").decrementingAfterSingleBackspace())

        // User had "明天下午两点见", held backspace (deleted "见", then "点"), then 1.0s clear-all deleted "下午两" then "明天"
        let reconstructed = KeyboardUndoAction.reconstructClearedText(
            remainingChunks: ["下午两", "明天"],
            deletedPieces: ["见", "点"]
        )
        XCTAssertEqual(reconstructed, "明天下午两点见")

        // 2. Anti-misinsertion target safety policy
        let token = UUID()
        let otherToken = UUID()
        XCTAssertTrue(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: false,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: otherToken,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: true,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 0
            )
        )
        XCTAssertFalse(
            InsertionSafetyPolicy.canInsert(
                hasWindow: true,
                activeToken: token,
                expectedToken: token,
                isSecureTextEntry: false,
                expectedKeyboardTypeRawValue: 0,
                currentKeyboardTypeRawValue: 7 // e.g. switched from default text to email/URL field
            )
        )

        // 3. Standby WebSocket prewarm fingerprinting & provider-specific reuse rules
        var geminiSettings = VoketSettings.defaultSettings()
        geminiSettings.applyPreset(.geminiLiveStream)
        geminiSettings.customVocabularyText = "Voket, SwiftPM"
        let fp1 = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        let fp2 = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        XCTAssertEqual(fp1, fp2)

        geminiSettings.customVocabularyText = "Voket, XcodeGen"
        let fpChanged = StandbyPrewarmPolicy.fingerprint(for: geminiSettings, apiKey: "AIzaSy-test-123456")
        XCTAssertNotEqual(fp1, fpChanged)

        // Gemini rejects standby reuse when Speak-to-Edit has selected text (setup binds `sourceText`)
        XCTAssertFalse(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .gemini,
                selectedSourceText: "明天十点",
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 10,
                maxAgeSeconds: 75
            )
        )
        // DashScope reuses warm standby socket even during Speak-to-Edit
        XCTAssertTrue(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .dashscope,
                selectedSourceText: "明天十点",
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 10,
                maxAgeSeconds: 75
            )
        )
        // Expired standby sockets are rejected
        XCTAssertFalse(
            StandbyPrewarmPolicy.canReuseStandby(
                provider: .dashscope,
                selectedSourceText: nil,
                standbyFingerprint: fp1,
                currentFingerprint: fp1,
                isSessionUsable: true,
                ageSeconds: 75.1,
                maxAgeSeconds: 75
            )
        )
    }

    func testKeyboardInteractionPoliciesTrackpadAndContextFormatting() {
        // 1. Invisible search/URL period stripping & ASCII continuity spacing
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "明天天气。",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "",
                keyboardTypeRawValue: TextContextFormatter.keyboardTypeWebSearchRawValue,
                returnKeyTypeRawValue: TextContextFormatter.returnKeySearchRawValue
            ),
            "明天天气"
        )
        // Preserve question marks, exclamation marks, ellipsis, and version strings in search bars
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("明天会下雨吗？"), "明天会下雨吗？")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("wait..."), "wait...")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("Voket v1.1.2"), "Voket v1.1.2")
        XCTAssertEqual(TextContextFormatter.stripSearchTrailingPeriod("swift async await."), "swift async await")

        // Normal chat box keeps sentence-final period untouched
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "明天下午见。",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "明天下午见。"
        )

        // Continuing English word after ASCII alphanumeric inserts exactly one leading space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "release",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "Voket",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            " release"
        )
        // Existing trailing space does not double-space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "release",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "Voket ",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "release"
        )
        // Chinese before English does not inject unwanted space
        XCTAssertEqual(
            TextContextFormatter.formatForInsertion(
                "Voket",
                wasEdit: false,
                appendTrailingSpaceForLatin: false,
                documentContextBeforeInput: "试试",
                keyboardTypeRawValue: 0,
                returnKeyTypeRawValue: 0
            ),
            "Voket"
        )

        // 2. Three-way hero drag evaluation with hysteresis + Hold-Undo cancel drag
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -55, dy: 8, canAutoSend: true, currentZone: .none), .cancel)
        // Stays latched inside hysteresis band (-38) until dragging back past -34
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -38, dy: 0, canAutoSend: true, currentZone: .cancel), .cancel)
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: -20, dy: 0, canAutoSend: true, currentZone: .cancel), .none)
        // Slide up locks hands-free mode
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 5, dy: -46, canAutoSend: true, currentZone: .none), .lock)
        // Slide right only activates auto-send when return key is eligible
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 60, dy: 4, canAutoSend: true, currentZone: .none), .autoSend)
        XCTAssertEqual(RecordDragEvaluator.evaluateHeroDrag(dx: 60, dy: 4, canAutoSend: false, currentZone: .none), .none)
        XCTAssertTrue(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySendRawValue, hasSelection: false))
        XCTAssertTrue(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySearchRawValue, hasSelection: false))
        XCTAssertFalse(AutoSendPolicy.isEligible(returnKeyTypeRawValue: 0, hasSelection: false))
        XCTAssertFalse(AutoSendPolicy.isEligible(returnKeyTypeRawValue: TextContextFormatter.returnKeySendRawValue, hasSelection: true))

        // Hold-Undo slides right onto adjacent `×` cancel slot
        XCTAssertTrue(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 42, dy: 4, isCurrentlyCancelling: false))
        XCTAssertTrue(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 28, dy: 0, isCurrentlyCancelling: true))
        XCTAssertFalse(RecordDragEvaluator.evaluateHoldUndoCancel(dx: 16, dy: 0, isCurrentlyCancelling: true))

        // Wide-area background pan activates trackpad only on intentional horizontal drag
        XCTAssertTrue(TrackpadPanTrigger.shouldActivate(dx: -16, dy: 5))
        XCTAssertTrue(TrackpadPanTrigger.shouldActivate(dx: 12, dy: 6))
        XCTAssertFalse(TrackpadPanTrigger.shouldActivate(dx: 6, dy: 2))
        XCTAssertFalse(TrackpadPanTrigger.shouldActivate(dx: 8, dy: 16))

        // Rubber-band hero drag physics & continuous proximity approach feedback
        let midLeft = RecordDragEvaluator.computeDragFeedback(dx: -29, dy: 0, canAutoSend: true, currentZone: .none)
        XCTAssertEqual(midLeft.zone, .none)
        XCTAssertLessThan(midLeft.heroOffsetX, 0)
        XCTAssertGreaterThan(midLeft.heroOffsetX, -10)
        XCTAssertEqual(midLeft.cancelProximity, 0.5, accuracy: 0.02)

        let midUp = RecordDragEvaluator.computeDragFeedback(dx: 0, dy: -26, canAutoSend: true, currentZone: .none)
        XCTAssertEqual(midUp.zone, .none)
        XCTAssertLessThan(midUp.heroOffsetY, 0)
        XCTAssertEqual(midUp.lockProximity, 0.5, accuracy: 0.02)

        let noAutoRight = RecordDragEvaluator.computeDragFeedback(dx: 80, dy: 0, canAutoSend: false, currentZone: .none)
        XCTAssertEqual(noAutoRight.zone, .none)
        XCTAssertLessThanOrEqual(noAutoRight.heroOffsetX, 3.5)
        XCTAssertEqual(noAutoRight.autoSendProximity, 0.0)

        // Concise completion status formatting & provider-aware mode cycling
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.20,
                totalTokens: nil,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: false,
                includeHoldUndoOnboardingHint: false
            ),
            "0.20s"
        )
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.20,
                totalTokens: 141,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: false,
                includeHoldUndoOnboardingHint: true
            ),
            VoketL10n.tr("keyboard.complete.hold_undo_hint", "0.20s")
        )
        XCTAssertEqual(
            DictationStatusFormatter.completionMessage(
                waitSec: 0.19,
                totalTokens: nil,
                wasEdit: false,
                isLastUtteranceRevision: false,
                autoSubmitted: true,
                includeHoldUndoOnboardingHint: false
            ),
            VoketL10n.tr("keyboard.complete.submitted", "0.19s", "")
        )
        var dashSettings = VoketSettings.defaultSettings()
        dashSettings.applyPreset(.dashscopeLiveStream)
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .twoStage)
        dashSettings.pipelineMode = .twoStage
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .directMultimodal)
        dashSettings.pipelineMode = .directMultimodal
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: dashSettings), .realtimeStreaming)

        var sfSettings = VoketSettings.defaultSettings()
        sfSettings.applyPreset(.siliconFlowSenseVoice)
        XCTAssertEqual(ProviderCatalog.nextKeyboardMode(for: sfSettings), .twoStage)

        // 3. Selection-free last-utterance verification & leading-space preservation
        XCTAssertEqual(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午两点见。",
                hasSelection: false
            ),
            "明天下午两点见。"
        )
        // Rejects if user moved cursor away or manually selected text
        XCTAssertNil(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午",
                hasSelection: false
            )
        )
        XCTAssertNil(
            LastUtteranceRevisionPolicy.resolvableTarget(
                lastInsertedUtterance: "明天下午两点见。",
                documentContextBeforeInput: "好的，明天下午两点见。",
                hasSelection: true
            )
        )
        XCTAssertEqual(
            LastUtteranceRevisionPolicy.formatReplacement(expectedSuffix: " release", rewritten: "launch"),
            " launch"
        )

        // 4. Grapheme-aware UTF-16 trackpad stepping across Chinese, ASCII, surrogate pairs & ZWJ emoji
        let familyEmoji = "👨‍👩‍👧‍👦"
        XCTAssertEqual(familyEmoji.utf16.count, 11)
        var trackpad = CursorTrackpadState(before: "你好\(familyEmoji)A", after: "B\n测试")
        // Step left across 'A' (1 UTF-16), family emoji (11 UTF-16), '好' (1 UTF-16)
        XCTAssertEqual(trackpad.step(right: false), -1)
        XCTAssertEqual(trackpad.step(right: false), -11)
        XCTAssertEqual(trackpad.beforeText, "你好")
        XCTAssertEqual(trackpad.afterText, "\(familyEmoji)AB\n测试")
        // Step right back over family emoji (11 UTF-16)
        XCTAssertEqual(trackpad.step(right: true), 11)
        let preview = trackpad.preview(maxSideChars: 6)
        XCTAssertEqual(preview.prefix, "你好\(familyEmoji)")
        XCTAssertEqual(preview.suffix, "AB↵测试")
        XCTAssertFalse(preview.hasMoreBefore)
        XCTAssertFalse(preview.hasMoreAfter)
    }

    func testVocabularyAliasReplacerBoundariesProtectedSpansAndSelfProtection() {
        let mappings = [
            VocabularyMapping(wrong: "压某", right: "YAML"),
            VocabularyMapping(wrong: "压某配置", right: "YAML 配置"),
            VocabularyMapping(wrong: "sequel lite", right: "SQLite"),
            VocabularyMapping(wrong: "ai", right: "AI"),
            VocabularyMapping(wrong: "mini", right: "Mini"),
            VocabularyMapping(wrong: "vo kit", right: "Voket"),
        ]

        // Longest-first CJK match + ASCII case-insensitive word-boundary (does not corrupt "mail")
        let replaced = VocabularyAliasReplacer.apply(
            "用压某配置写 Sequel Lite 和 ai，别改 mail，也别改 `压某` 或 https://example.com/sequel lite",
            mappings: mappings
        )
        XCTAssertEqual(
            replaced,
            "用YAML 配置写 SQLite 和 AI，别改 mail，也别改 `压某` 或 https://example.com/sequel lite"
        )

        // Already-correct target term containing another alias is preserved untouched
        let selfProtected = VocabularyAliasReplacer.apply(
            "Voket 和 SQLite 不该被二次替换",
            mappings: [
                VocabularyMapping(wrong: "SQL", right: "Other"),
                VocabularyMapping(wrong: "sequel lite", right: "SQLite"),
            ]
        )
        XCTAssertEqual(selfProtected, "Voket 和 SQLite 不该被二次替换")
    }

    func testSafeDocumentIdentifierAndExternalMicDisplay() {
        final class NilDocProxy: NSObject {
            @objc var documentIdentifier: NSUUID? { nil }
        }
        final class ValidDocProxy: NSObject {
            let expected = UUID()
            @objc var documentIdentifier: NSUUID { expected as NSUUID }
        }
        XCTAssertNil(SafeDocumentIdentifier.read(from: NilDocProxy()))
        XCTAssertNil(SafeDocumentIdentifier.read(from: NSObject()))
        let valid = ValidDocProxy()
        XCTAssertEqual(SafeDocumentIdentifier.read(from: valid), valid.expected)

        XCTAssertNil(AudioInputDisplay.externalDisplay(for: nil))
        XCTAssertNil(AudioInputDisplay.externalDisplay(for: "iPhone Microphone"))
        XCTAssertNil(AudioInputDisplay.externalDisplay(for: "内置麦克风"))

        let airpods = AudioInputDisplay.externalDisplay(for: "An’s AirPods Pro")
        XCTAssertEqual(airpods, ExternalMicDisplay(symbolName: "airpodspro", shortName: "AirPods Pro"))

        let zhAirpods = AudioInputDisplay.externalDisplay(for: "小明的AirPods Max")
        XCTAssertEqual(zhAirpods, ExternalMicDisplay(symbolName: "airpodsmax", shortName: "AirPods Max"))

        let bt = AudioInputDisplay.externalDisplay(for: "Beats Studio")
        XCTAssertEqual(bt, ExternalMicDisplay(symbolName: "headphones", shortName: "Beats Studio"))
    }

    func testUnifiedKeyboardUIStateDecisionPriorities() {
        func makeInput(
            phase: KeyboardPhase = .idle,
            isTrackpadMode: Bool = false,
            hasFullAccess: Bool = true,
            hasMicPermission: Bool = true,
            hasValidEndpoint: Bool = true,
            hasAPIKey: Bool = true,
            savedRecordingSeconds: Int? = nil,
            hasSelectedText: Bool = false,
            isSecureTextEntry: Bool = false,
            hasPendingRecovery: Bool = false,
            hasPendingRawRestore: Bool = false,
            captionText: String = "",
            isCaptionError: Bool = false
        ) -> KeyboardUIStateInput {
            KeyboardUIStateInput(
                phase: phase,
                isTrackpadMode: isTrackpadMode,
                hasFullAccess: hasFullAccess,
                hasMicPermission: hasMicPermission,
                hasValidEndpoint: hasValidEndpoint,
                hasAPIKey: hasAPIKey,
                vendorShortName: "Gemini",
                savedRecordingSeconds: savedRecordingSeconds,
                hasSelectedText: hasSelectedText,
                isSecureTextEntry: isSecureTextEntry,
                hasPendingRecovery: hasPendingRecovery,
                hasPendingRawRestore: hasPendingRawRestore,
                captionText: captionText,
                isCaptionError: isCaptionError
            )
        }

        // 1. Idle caption readiness precedence: Full Access > Mic > Endpoint > API Key > Retry > Selection > Empty
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(hasFullAccess: false, hasMicPermission: false, savedRecordingSeconds: 12)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.error.full_access"), isError: true)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(hasMicPermission: false, hasAPIKey: false, savedRecordingSeconds: 12)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.error.mic_permission"), isError: true)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(hasValidEndpoint: false, hasAPIKey: false)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.error.missing_endpoint"), isError: true)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(hasAPIKey: false, savedRecordingSeconds: 12)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.error.missing_key", "Gemini"), isError: true)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(savedRecordingSeconds: 12, hasSelectedText: true)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.status.retry_saved", 12), isError: false)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput(hasSelectedText: true)),
            KeyboardIdleCaption(text: VoketL10n.tr("keyboard.status.selected_to_edit"), isError: false)
        )
        XCTAssertEqual(
            KeyboardUIStateEvaluator.idleCaption(for: makeInput()),
            KeyboardIdleCaption(text: "", isError: false)
        )

        // 2. Recording & processing & trackpad hide top chrome completely
        let recording = KeyboardUIStateEvaluator.evaluate(
            makeInput(phase: .recording, savedRecordingSeconds: 12, hasPendingRecovery: true, captionText: "X", isCaptionError: true)
        )
        XCTAssertTrue(recording.showTopPreviewCard)
        XCTAssertEqual(recording.topBarTrailing, .hidden)
        XCTAssertTrue(recording.showLiveMicBadge)
        XCTAssertFalse(recording.showProcessingCancel)
        XCTAssertFalse(recording.isReturnKeyInteractive)

        let processing = KeyboardUIStateEvaluator.evaluate(makeInput(phase: .processing, savedRecordingSeconds: 12))
        XCTAssertTrue(processing.showTopPreviewCard)
        XCTAssertEqual(processing.topBarTrailing, .hidden)
        XCTAssertTrue(processing.showProcessingCancel)
        XCTAssertFalse(processing.showLiveMicBadge)

        let trackpad = KeyboardUIStateEvaluator.evaluate(
            makeInput(phase: .idle, isTrackpadMode: true, savedRecordingSeconds: 12, hasPendingRecovery: true)
        )
        XCTAssertTrue(trackpad.showTopPreviewCard)
        XCTAssertEqual(trackpad.topBarTrailing, .hidden)
        XCTAssertFalse(trackpad.showLiveMicBadge)
        XCTAssertFalse(trackpad.isReturnKeyInteractive)

        // 3. Permission / config error banner overrides retry and stale recovery pills
        let permError = KeyboardUIStateEvaluator.evaluate(
            makeInput(
                hasFullAccess: false,
                savedRecordingSeconds: 12,
                hasPendingRecovery: true,
                captionText: VoketL10n.tr("keyboard.error.full_access"),
                isCaptionError: true
            )
        )
        XCTAssertEqual(permError.topBarTrailing, .dismissOnly)
        XCTAssertEqual(permError.captionTone, .error)
        XCTAssertFalse(permError.isCaptionInteractive)

        // 4. Cross-field recovery beats saved retry; password field hides Insert while keeping Copy
        let recoveryNormal = KeyboardUIStateEvaluator.evaluate(
            makeInput(savedRecordingSeconds: 12, hasPendingRecovery: true, captionText: VoketL10n.tr("keyboard.notice.field_switched"))
        )
        XCTAssertEqual(recoveryNormal.topBarTrailing, .recoveryPills(showInsert: true))
        XCTAssertEqual(recoveryNormal.captionTone, .primary)
        XCTAssertFalse(recoveryNormal.showModePill)
        XCTAssertFalse(recoveryNormal.showRetryPill)

        let recoverySecure = KeyboardUIStateEvaluator.evaluate(
            makeInput(savedRecordingSeconds: 12, isSecureTextEntry: true, hasPendingRecovery: true, captionText: VoketL10n.tr("keyboard.notice.field_switched"))
        )
        XCTAssertEqual(recoverySecure.topBarTrailing, .recoveryPills(showInsert: false))

        // 5. Saved retry pill beats mode pill (both calm idle notice and red failure notice)
        let retryCalm = KeyboardUIStateEvaluator.evaluate(
            makeInput(savedRecordingSeconds: 9, captionText: VoketL10n.tr("keyboard.status.retry_saved", 9), isCaptionError: false)
        )
        XCTAssertEqual(retryCalm.topBarTrailing, .retryPill)
        XCTAssertEqual(retryCalm.captionTone, .primary)
        XCTAssertTrue(retryCalm.isCaptionInteractive)

        let retryAfterFailure = KeyboardUIStateEvaluator.evaluate(
            makeInput(savedRecordingSeconds: 9, captionText: "9 秒已保留 · 请求超时", isCaptionError: true)
        )
        XCTAssertEqual(retryAfterFailure.topBarTrailing, .retryPill)
        XCTAssertEqual(retryAfterFailure.captionTone, .error)
        XCTAssertTrue(retryAfterFailure.isCaptionInteractive)

        // 6. Pending Two-Stage raw restore keeps mode pill, primary ink, and interactive caption
        let rawRestore = KeyboardUIStateEvaluator.evaluate(
            makeInput(hasPendingRawRestore: true, captionText: "0.30s · 用原话")
        )
        XCTAssertEqual(rawRestore.topBarTrailing, .modePill)
        XCTAssertEqual(rawRestore.captionTone, .primary)
        XCTAssertTrue(rawRestore.isCaptionInteractive)

        // 7. Clean idle shows brand stack + mode pill + interactive return key
        let cleanIdle = KeyboardUIStateEvaluator.evaluate(makeInput())
        XCTAssertTrue(cleanIdle.showBrandStack)
        XCTAssertFalse(cleanIdle.showCaption)
        XCTAssertEqual(cleanIdle.topBarTrailing, .modePill)
        XCTAssertTrue(cleanIdle.showDismissButton)
        XCTAssertTrue(cleanIdle.isReturnKeyInteractive)
    }
}
