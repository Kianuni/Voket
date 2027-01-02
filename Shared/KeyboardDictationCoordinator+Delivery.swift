import Foundation

/// Read the host once at delivery time. Restoring the raw transcript must use
/// exactly the same spacing and punctuation rules as the polished insertion.
private struct InsertionContext {
    let target: DictationTarget
    let textBeforeCursor: String?
    let returnKey: Int?
    let hasSelection: Bool
    let hasWindow: Bool
    let allowed: Bool

    func format(_ text: String, settings: VoketSettings) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let suffix = target.intent.trailingTarget {
            return LastUtteranceRevisionPolicy.formatReplacement(expectedSuffix: suffix, rewritten: trimmed)
        }
        return TextContextFormatter.formatForInsertion(
            trimmed,
            wasEdit: target.intent != .dictate,
            appendTrailingSpaceForLatin: settings.appendTrailingSpaceForLatin,
            documentContextBeforeInput: textBeforeCursor,
            keyboardTypeRawValue: target.keyboardType,
            returnKeyTypeRawValue: returnKey
        )
    }
}

extension KeyboardDictationCoordinator {
    private func insertionContext(for target: DictationTarget) -> InsertionContext {
        let field = insertionContextProvider?()
        let identity = targetIdentityProvider?()
        let text = textContextProvider?()
        let hasWindow = field?.hasWindow ?? true
        let allowed = InsertionSafetyPolicy.canInsert(
            hasWindow: hasWindow,
            activeToken: activeDictationToken,
            expectedToken: target.token,
            isSecureTextEntry: field?.isSecureTextEntry ?? false,
            expectedKeyboardTypeRawValue: target.keyboardType,
            currentKeyboardTypeRawValue: field?.currentKeyboardTypeRawValue,
            expectedDocumentIdentifier: target.documentID,
            currentDocumentIdentifier: identity?.documentIdentifier,
            expectedSelectedText: target.intent.expectedSelection,
            currentSelectedText: identity?.selectedText,
            enforceSelectionMatch: targetIdentityProvider != nil
        )
        return InsertionContext(
            target: target,
            textBeforeCursor: text?.documentContextBeforeInput,
            returnKey: text?.returnKeyTypeRawValue,
            hasSelection: !(identity?.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
            hasWindow: hasWindow,
            allowed: allowed
        )
    }

    /// Stream, upload and fallback share one formatting, verification and undo path.
    func deliver(
        _ outcome: DictationOutcome,
        for request: DictationRequest,
        settings: VoketSettings,
        recordHistory: (String) -> Void = { _ in }
    ) {
        failedVault.clear()
        clearPendingRawRestore()
        pendingBlockedRecoveryText = nil
        let context = insertionContext(for: request.target)
        revokeInsertion(for: request.target)
        let isSnippet = outcome.expandedSnippetTrigger != nil
        let finalText = isSnippet ? outcome.finalText : context.format(outcome.finalText, settings: settings)
        recordHistory(finalText)

        guard context.allowed else {
            let showNotice = context.hasWindow && !finalText.isEmpty
            pendingBlockedRecoveryText = showNotice ? finalText : nil
            onCompletion?(.blockedByTargetSwitch(showNoticeIfVisible: showNotice))
            return
        }
        let intent = request.target.intent
        guard !finalText.isEmpty else {
            let key = intent == .dictate ? "coordinator.status.no_text" : "coordinator.status.edit_unchanged"
            onCompletion?(.statusNotice(message: VoketL10n.tr(key), isError: false, autoDismissAfter: 2.2))
            return
        }

        let waitSec = Double(request.stoppedAt.elapsedMilliseconds) / 1_000
        if let suffix = intent.trailingTarget {
            edits.lastDocument = request.target.documentID
            let message = DictationStatusFormatter.completionMessage(
                waitSec: waitSec, totalTokens: outcome.usage?.totalTokens, wasEdit: true,
                isLastUtteranceRevision: true, autoSubmitted: false, includeHoldUndoOnboardingHint: false
            )
            onCompletion?(.replaceTrailingText(
                expectedSuffix: suffix, replacement: finalText, statusMessage: message, autoDismissAfter: 2.6
            ))
            return
        }

        let autoSubmit = request.autoSubmit && intent == .dictate && !isSnippet
            && AutoSendPolicy.isEligible(returnKeyTypeRawValue: context.returnKey, hasSelection: context.hasSelection)
        if autoSubmit {
            edits.clear()
        } else {
            edits.recordInsertion(finalText, replacing: intent.expectedSelection, in: request.target.documentID)
            if intent == .dictate && !isSnippet && settings.pipelineMode == .twoStage && outcome.didRunCleanup {
                let raw = context.format(outcome.rawTranscript, settings: settings)
                if !raw.isEmpty && raw != finalText {
                    edits.rawRestore = RawTranscriptRestoreState(
                        insertedText: finalText, rawText: raw, documentIdentifier: request.target.documentID
                    )
                }
            }
        }
        let caption = insertionCaption(
            outcome, waitSec: waitSec, isEdit: intent != .dictate, autoSubmit: autoSubmit
        )
        onCompletion?(.insertedText(
            text: finalText, autoSubmitReturn: autoSubmit,
            statusMessage: caption.message, autoDismissAfter: caption.delay
        ))
    }

    private func insertionCaption(
        _ outcome: DictationOutcome,
        waitSec: Double,
        isEdit: Bool,
        autoSubmit: Bool
    ) -> (message: String, delay: TimeInterval) {
        if outcome.expandedSnippetTrigger != nil {
            return (DictationStatusFormatter.snippetCompletionMessage(waitSec: waitSec), 2.6)
        }
        if pendingRawRestore != nil {
            return (DictationStatusFormatter.useRawHintMessage(waitSec: waitSec), 4)
        }
        let showHint = !isEdit && !autoSubmit && configStore.consumeHoldUndoHintIfEligible()
        let message = DictationStatusFormatter.completionMessage(
            waitSec: waitSec, totalTokens: outcome.usage?.totalTokens, wasEdit: isEdit,
            isLastUtteranceRevision: false, autoSubmitted: autoSubmit, includeHoldUndoOnboardingHint: showHint
        )
        return (message, showHint ? 3.6 : 2.4)
    }
}
